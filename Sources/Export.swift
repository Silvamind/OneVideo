import AVFoundation
import VideoToolbox

final class ExportJob: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var failure: Error?
    private var lastProgress = ProcessInfo.processInfo.systemUptime
    private let report: (Double) -> Void

    init(progress: @escaping (Double) -> Void = { _ in }) { report = progress }
    func cancel() { lock.withLock { cancelled = true } }
    private var stopped: Bool { lock.withLock { cancelled || failure != nil } }
    private func stop(_ error: Error) { lock.withLock { if failure == nil { failure = error } } }
    private func check() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            if let failure { throw failure }
        }
    }

    // One callback queue per input. A blocked video encoder must never prevent audio from advancing.
    private final class Channel {
        let input: AVAssetWriterInput
        let queue: DispatchQueue
        let pump: () throws -> Bool
        private var complete = false

        init(_ input: AVAssetWriterInput, pump: @escaping () throws -> Bool) {
            self.input = input
            queue = DispatchQueue(label: "app.onevideo.writer." + input.mediaType.rawValue, qos: .userInitiated)
            self.pump = pump
        }
        func start(_ group: DispatchGroup, _ job: ExportJob) {
            group.enter()
            input.requestMediaDataWhenReady(on: queue) { [weak self, weak job] in
                guard let self, let job, !self.complete else { return }
                do {
                    while self.input.isReadyForMoreMediaData && !job.stopped {
                        let more = try autoreleasepool { try self.pump() }
                        job.lock.withLock { job.lastProgress = ProcessInfo.processInfo.systemUptime }
                        if !more {
                            self.complete = true
                            self.input.markAsFinished()
                            group.leave()
                            return
                        }
                    }
                } catch { job.stop(error) }
            }
        }
        func stop(_ group: DispatchGroup) {
            queue.async {
                guard !self.complete else { return }
                self.complete = true
                group.leave()
            }
        }
    }

    private func measure(_ sound: Soundtrack, samples: Int, loop: Bool, portion: ClosedRange<Double>) throws -> Double?
    {
        var lastReport = -1.0
        return try sound.measure(samples: samples, loop: loop) { fraction in
            try check()
            if fraction - lastReport >= 0.01 || fraction == 1 {
                report(portion.lowerBound + (portion.upperBound - portion.lowerBound) * fraction)
                lastReport = fraction
            }
        }
    }

    @discardableResult
    func run(plan: Timeline, to url: URL) throws -> Double? {
        try check()
        guard !plan.parts.isEmpty else { throw MediaError("請先加入素材") }
        let fm = FileManager.default
        let dest = url.resolvingSymlinksInPath().standardizedFileURL
        guard plan.options.music?.url.resolvingSymlinksInPath().standardizedFileURL != dest,
            !plan.parts.contains(where: { $0.clip.url.resolvingSymlinksInPath().standardizedFileURL == dest })
        else {
            throw MediaError("不能覆寫輸入素材，請選擇其他檔名")
        }
        let folder = url.deletingLastPathComponent()
        let temp = folder.appendingPathComponent(".onevideo-\(UUID().uuidString).\(plan.ext)")
        defer { try? fm.removeItem(at: temp) }
        guard Pixels.device != nil else { throw MediaError("找不到 Metal 裝置") }
        let samples = (plan.frames * 48000 + plan.fps / 2) / plan.fps
        let music = plan.options.activeMusic
        var gain = 1.0
        if let music,
            let measured = try measure(music, samples: samples, loop: plan.options.loopMusic, portion: 0...0.08)
        {
            gain = pow(10, (plan.options.musicTargetLUFS - measured) / 20)
        }
        try check()
        let writer = try AVAssetWriter(outputURL: temp, fileType: plan.dolby ? .mov : .mp4)
        // 48 kHz is evenly divisible by every selectable rate, including
        // 240 fps. A 600 Hz time base would alternate two and three ticks.
        writer.movieTimeScale = 48_000
        let settings = Self.settings(plan)
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw MediaError("此裝置不支援這組輸出設定") }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.mediaTimeScale = writer.movieTimeScale
        video.expectsMediaDataInRealTime = false
        let pixel =
            plan.hdr
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixel,
            kCVPixelBufferWidthKey as String: Int(plan.size.width),
            kCVPixelBufferHeightKey as String: Int(plan.size.height),
            kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: attrs)
        writer.add(video)
        let frames = PictureStream(plan: plan, adaptor: adaptor) { [report] progress in
            report(music == nil ? progress : 0.08 + 0.86 * progress)
        }
        var channels = [Channel(video, pump: frames.push)]
        if plan.audio {
            let sound = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: plan.audioBitrate,
                ])
            writer.add(sound)
            let stream = AudioStream(plan: plan, input: sound, musicGain: gain)
            channels.append(Channel(sound, pump: stream.push))
        }
        guard writer.startWriting() else { throw writer.error ?? MediaError("無法啟動硬體編碼，請檢查解析度或可用空間") }
        writer.startSession(atSourceTime: .zero)
        let group = DispatchGroup()
        lock.withLock { lastProgress = ProcessInfo.processInfo.systemUptime }
        channels.forEach { $0.start(group, self) }
        while group.wait(timeout: .now() + 0.1) == .timedOut {
            if writer.status == .failed { stop(writer.error ?? MediaError("無法寫檔")) }
            let idle = lock.withLock { ProcessInfo.processInfo.systemUptime - lastProgress }
            if idle > 90 { stop(MediaError("寫入逾時，請檢查素材或可用磁碟空間")) }
            if stopped {
                channels.forEach { $0.stop(group) }
                group.wait()
                break
            }
        }
        if stopped {
            writer.cancelWriting()
            try check()
        }
        writer.endSession(atSourceTime: plan.time(plan.frames))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        try check()
        guard writer.status == .completed else { throw writer.error ?? MediaError("無法完成影片封裝") }
        try Self.validate(temp, plan: plan)
        try check()
        // The finished AAC may contain original video sound in addition to the normalized music.
        var finalLUFS: Double?
        if music != nil {
            let mix = Soundtrack(url: temp, range: CMTimeRange(start: .zero, duration: plan.time(plan.frames)))
            finalLUFS = try measure(mix, samples: samples, loop: false, portion: 0.94...1)
            try check()
        }
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: url)
        }
        return finalLUFS
    }

    private static func settings(_ plan: Timeline) -> [String: Any] {
        let color = [
            AVVideoColorPrimariesKey: plan.hdr ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: plan.hdr
                ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: plan.hdr ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: plan.bitrate, AVVideoExpectedSourceFrameRateKey: plan.fps,
            AVVideoMaxKeyFrameIntervalKey: plan.fps * 2,
        ]
        if plan.hdr {
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel
            compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] =
                plan.dolby ? kVTHDRMetadataInsertionMode_Auto : kVTHDRMetadataInsertionMode_None
            compression[kVTCompressionPropertyKey_PreserveDynamicHDRMetadata as String] = false
        }
        return [
            AVVideoCodecKey: plan.h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
            AVVideoColorPropertiesKey: color, AVVideoCompressionPropertiesKey: compression,
            AVVideoWidthKey: Int(plan.size.width), AVVideoHeightKey: Int(plan.size.height),
            AVVideoEncoderSpecificationKey: [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
            ],
        ]
    }

    static func validate(_ url: URL, plan: Timeline) throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let video = asset.tracks(withMediaType: .video).first, video.naturalSize == plan.size,
            abs(asset.duration.seconds - plan.duration) < 1.0 / Double(plan.fps) + 0.001
        else {
            throw MediaError("成片長度或尺寸驗證失敗")
        }
        if plan.fps > 60 {
            guard abs(Double(video.nominalFrameRate) - Double(plan.fps)) < 0.1,
                CMTimeCompare(video.minFrameDuration, plan.time(1)) == 0,
                CMTimeCompare(video.timeRange.duration, plan.time(plan.frames)) == 0
            else {
                throw MediaError("未能以 \(plan.fps) fps 等間距輸出，請降低解像度或改用 HEVC。")
            }
        }
        if plan.audio {
            guard let track = asset.tracks(withMediaType: .audio).first,
                abs(track.timeRange.duration.seconds - plan.duration) < 0.05
            else { throw MediaError("音軌長度驗證失敗") }
        }
        let info = Media.extensions(video)
        if plan.hdr {
            guard video.hasMediaCharacteristic(.containsHDRVideo),
                info[kCMFormatDescriptionExtension_TransferFunction] as? String
                    == AVVideoTransferFunction_ITU_R_2100_HLG,
                info[kCMFormatDescriptionExtension_ColorPrimaries] as? String == AVVideoColorPrimaries_ITU_R_2020,
                info[kCMFormatDescriptionExtension_YCbCrMatrix] as? String == AVVideoYCbCrMatrix_ITU_R_2020,
                let atoms = info[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [String: Any],
                let hv = atoms["hvcC"] as? Data, hv.count > 18, hv[1] & 31 == 2, hv[17] & 7 == 2, hv[18] & 7 == 2
            else {
                throw MediaError("影片未通過 10-bit HLG 驗證")
            }
            if plan.dolby && !Media.dolby84(info) { throw MediaError("此編碼器未產生 Dolby Vision 8.4 資訊，請改用 HDR · HLG") }
        } else if video.hasMediaCharacteristic(.containsHDRVideo) {
            throw MediaError("SDR 驗證失敗")
        }
    }
}
