//
//  ExternalAudioSource.swift
//  KSPlayer (RMDB fork)
//
//  Audio from a second input — a dubbed track of the same episode, often
//  an audio-only MKA — played instead of the main input's own audio
//  (KSOptions.externalAudioURL). Picture keeps coming from the main input.
//
//  Own AVFormatContext and read thread. Packets go into the same audio
//  track as the main input's audio would, with timestamps moved onto the
//  main input's timeline (offset + main start time), so the audio renderer
//  sets the audio clock and video follows it exactly as with built-in audio.
//
//  Seeking: the main read thread calls `hold()` before it flushes the
//  tracks (nothing read before the seek may arrive after the flush), then
//  `start(at:)` with the time of the first video packet after the seek —
//  where the picture really starts (the key frame before the target), as
//  interleaved audio would. Packets that end before that time are dropped:
//  a Matroska seek lands on a cluster, up to seconds early, and that audio
//  would play over a frozen first frame.
//
//  A file still being written (progressive playback, RMDB phase 19-09):
//  a read past what is written waits on the network. Every `hold()` (a
//  seek) aborts such a wait (URLSessionAVIOContext.shouldAbort), so the
//  seek does not queue behind it; the app keeps seeks inside the written
//  part anyway.
//
//  Back-pressure: reads only while it is less than `maxBufferDuration`
//  ahead of the playback position (by packet timestamps — the track's
//  loadedTime counts packets at a nominal 48/s, off by 2x for HE-AAC);
//  otherwise an audio-only file (tiny next to the video) would be read to
//  its end within seconds.
//

import AVFoundation
import FFmpegKit
import Libavcodec
import Libavformat

final class ExternalAudioSource {
    let url: URL
    let offset: TimeInterval
    private let options: KSOptions
    /// Seconds added to every packet: `offset` + the main input's start time.
    private let shift: TimeInterval
    private var formatCtx: UnsafeMutablePointer<AVFormatContext>?
    private var io: AbstractAVIOContext?
    private var ioContext: UnsafeMutablePointer<AVIOContext>?
    private(set) var track: FFmpegAssetTrack?
    private var streamIndex: Int32 = -1
    private var timeBase = AVRational(num: 1, den: 1000)

    private let condition = NSCondition()
    // Guarded by `condition`.
    private var closed = false
    private var holding = true
    private var pendingTarget: TimeInterval?
    private var generation = 0
    private var endOfFile = false
    /// Read thread only: drop packets that end before this (main timeline, absolute).
    private var dropBefore: TimeInterval?
    /// For the interrupt callback, which must not block.
    private var isClosed = false
    /// Read thread: main-timeline seconds (absolute) of the last packet handed over.
    private var lastDelivered: TimeInterval?
    /// Abort of a blocked network read: `hold()` bumps `abortRequests`; an
    /// operation started at an older count gives up. Own lock — asked from
    /// inside the AVIO context's lock, so never nested with `condition`.
    private let abortLock = NSLock()
    private var abortRequests = 0
    private var operationAbortMark = 0

    /// A packet of the current generation; called with the source's lock held.
    var deliver: ((Packet) -> Void)?
    /// Given the last delivered packet's time (main timeline, absolute):
    /// the audio track holds enough, reading waits.
    var isFull: ((TimeInterval) -> Bool)?
    /// End of the external input (or it failed for good). Audio goes
    /// silent, picture plays on.
    var didReachEnd: (() -> Void)?

    init(url: URL, offset: TimeInterval, mainStartTime: TimeInterval, options: KSOptions) {
        self.url = url
        self.offset = offset
        self.options = options
        shift = offset + mainStartTime
    }

    var description: String {
        guard let track else { return "none" }
        let channels = track.audioDescriptor.map { "\($0.audioFormat.channelCount)ch" } ?? ""
        return "\(track.codecName) \(channels) \(track.languageCode ?? "") offset \(String(format: "%.3f", offset)) s"
    }

    /// Opens the input and picks its audio stream. Blocks (network).
    func open(trackID: Int32) -> Bool {
        guard let ctx = avformat_alloc_context() else { return false }
        var interruptCB = AVIOInterruptCB()
        interruptCB.opaque = Unmanaged.passUnretained(self).toOpaque()
        interruptCB.callback = { opaque -> Int32 in
            guard let opaque else { return 0 }
            return Unmanaged<ExternalAudioSource>.fromOpaque(opaque).takeUnretainedValue().isClosed ? 1 : 0
        }
        ctx.pointee.interrupt_callback = interruptCB
        var avOptions = options.formatContextOptions.avOptions
        if let io = options.process(externalAudioURL: url) {
            if let urlSession = io as? URLSessionAVIOContext {
                urlSession.shouldAbort = { [weak self] in self?.isAbortRequested ?? true }
            }
            self.io = io
            ioContext = io.getContext()
            ctx.pointee.pb = ioContext
        }
        formatCtx = ctx
        let urlString = url.isFileURL ? url.path : url.absoluteString
        var result = avformat_open_input(&formatCtx, urlString, nil, &avOptions)
        av_dict_free(&avOptions)
        guard result == 0, let formatCtx else {
            KSLog("[extaudio] open failed: \(AVError(code: result).message)")
            closeInput()
            return false
        }
        result = avformat_find_stream_info(formatCtx, nil)
        guard result == 0 else {
            KSLog("[extaudio] find_stream_info failed: \(result)")
            closeInput()
            return false
        }
        formatCtx.pointee.pb?.pointee.eof_reached = 0
        var wanted: Int32 = -1
        if let number = options.externalAudioStreamIndex {
            let audios = (0 ..< Int32(formatCtx.pointee.nb_streams)).filter {
                formatCtx.pointee.streams[Int($0)]?.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
            }
            if number >= 0, number < audios.count {
                wanted = audios[number]
            } else {
                KSLog("[extaudio] audio stream \(number) not found (\(audios.count) audio streams), using the best one")
            }
        }
        let index = av_find_best_stream(formatCtx, AVMEDIA_TYPE_AUDIO, wanted, -1, nil, 0)
        guard index >= 0, let stream = formatCtx.pointee.streams[Int(index)],
              let track = FFmpegAssetTrack(stream: stream), track.codecID != AV_CODEC_ID_NONE
        else {
            KSLog("[extaudio] no playable audio stream")
            closeInput()
            return false
        }
        for i in 0 ..< Int(formatCtx.pointee.nb_streams) {
            formatCtx.pointee.streams[i]?.pointee.discard = i == Int(index) ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
        track.trackID = trackID
        track.isExternal = true
        streamIndex = index
        timeBase = stream.pointee.time_base
        if timeBase.num <= 0 || timeBase.den <= 0 {
            timeBase = AVRational(num: 1, den: 1000)
        }
        self.track = track
        return true
    }

    func startThread() {
        let thread = Thread { [self] in
            readLoop()
        }
        thread.name = "KSPlayer_extaudio"
        thread.stackSize = KSOptions.stackSize
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Stop delivering: a seek is about to flush the audio track.
    func hold() {
        abortLock.lock()
        abortRequests &+= 1
        abortLock.unlock()
        condition.lock()
        generation += 1
        holding = true
        pendingTarget = nil
        condition.broadcast()
        condition.unlock()
    }

    /// Seek to `mainTime` (seconds on the main input's timeline, without its
    /// start time) and deliver from there.
    func start(at mainTime: TimeInterval) {
        condition.lock()
        pendingTarget = mainTime
        holding = false
        condition.broadcast()
        condition.unlock()
    }

    func shutdown() {
        condition.lock()
        closed = true
        isClosed = true
        condition.broadcast()
        condition.unlock()
        // Unblocks a read waiting for the network; the thread closes the input.
        io?.close()
    }

    // MARK: - Read thread

    private var isAbortRequested: Bool {
        abortLock.lock()
        defer { abortLock.unlock() }
        return abortRequests != operationAbortMark
    }

    /// Before a read or seek: only a `hold()` from now on aborts it.
    private func beginOperation() {
        abortLock.lock()
        operationAbortMark = abortRequests
        abortLock.unlock()
    }

    private func readLoop() {
        var failures = 0
        while true {
            condition.lock()
            if closed {
                condition.unlock()
                break
            }
            if let target = pendingTarget {
                pendingTarget = nil
                endOfFile = false
                condition.unlock()
                seekInput(to: target)
                continue
            }
            if holding || endOfFile || track?.isEnabled != true || lastDelivered.map({ isFull?($0) ?? false }) == true {
                _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
                condition.unlock()
                continue
            }
            let readGeneration = generation
            condition.unlock()

            let packet = Packet()
            guard let corePacket = packet.corePacket else { break }
            beginOperation()
            let result = av_read_frame(formatCtx, corePacket)
            if result == 0 {
                failures = 0
                guard corePacket.pointee.stream_index == streamIndex, corePacket.pointee.size > 0 else {
                    continue
                }
                if !moveToMainTimeline(corePacket) {
                    continue
                }
                packet.assetTrack = track
                condition.lock()
                if readGeneration == generation, !holding, !closed {
                    deliver?(packet)
                    lastDelivered = packet.seconds
                }
                condition.unlock()
            } else if isClosed {
                break
            } else if result == AVError.eof.code || avio_feof(formatCtx?.pointee.pb) > 0 {
                reachedEnd(readGeneration: readGeneration, reason: "end of file")
            } else {
                failures += 1
                KSLog("[extaudio] read failed: \(AVError(code: result).message) (\(failures))")
                if failures >= 5 {
                    reachedEnd(readGeneration: readGeneration, reason: "gave up after \(failures) read errors")
                } else {
                    Thread.sleep(forTimeInterval: 0.5)
                }
            }
        }
        closeInput()
    }

    private func reachedEnd(readGeneration: Int, reason: String) {
        condition.lock()
        let current = readGeneration == generation && !holding
        if current {
            endOfFile = true
        }
        condition.unlock()
        if current {
            KSLog("[extaudio] \(reason)")
            didReachEnd?()
        }
    }

    /// External timestamps → main timeline; false = before the seek target.
    private func moveToMainTimeline(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        let tb = Double(timeBase.num) / Double(timeBase.den)
        let delta = Int64((shift / tb).rounded())
        if packet.pointee.pts != Int64.min {
            packet.pointee.pts += delta
        }
        if packet.pointee.dts != Int64.min {
            packet.pointee.dts += delta
        }
        packet.pointee.pos = -1
        if let dropBefore {
            let timestamp = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            if timestamp != Int64.min {
                let end = Double(timestamp + max(packet.pointee.duration, 0)) * tb
                if end <= dropBefore {
                    return false
                }
            }
            self.dropBefore = nil
        }
        return true
    }

    private func seekInput(to mainTime: TimeInterval) {
        guard let formatCtx else { return }
        // Seconds on the external input's own timeline.
        let externalTime = max(mainTime - offset, 0)
        let timestamp = Int64(externalTime * Double(AV_TIME_BASE))
        let started = CACurrentMediaTime()
        // A read aborted by `hold()` left the AVIO context in error / EOF.
        if let pb = formatCtx.pointee.pb {
            pb.pointee.eof_reached = 0
            pb.pointee.error = 0
        }
        beginOperation()
        var result = avformat_seek_file(formatCtx, -1, Int64.min, timestamp, timestamp, 0)
        if result < 0 {
            result = avformat_seek_file(formatCtx, -1, Int64.min, timestamp, Int64.max, 0)
        }
        // Drop what ends before the picture starts (absolute main timeline).
        dropBefore = mainTime + (shift - offset)
        lastDelivered = nil
        KSLog("[extaudio] seek to \(String(format: "%.3f", mainTime)) (external \(String(format: "%.3f", externalTime))) result \(result) in \(String(format: "%.0f", (CACurrentMediaTime() - started) * 1000)) ms")
    }

    private func closeInput() {
        if formatCtx != nil {
            formatCtx?.pointee.interrupt_callback.opaque = nil
            formatCtx?.pointee.interrupt_callback.callback = nil
            avformat_close_input(&formatCtx)
        }
        // A custom AVIOContext is ours to free (AVFMT_FLAG_CUSTOM_IO).
        if let ioContext {
            if let opaque = ioContext.pointee.opaque {
                Unmanaged<AbstractAVIOContext>.fromOpaque(opaque).release()
            }
            av_freep(&self.ioContext!.pointee.buffer)
            avio_context_free(&self.ioContext)
        }
        io?.close()
        io = nil
    }
}
