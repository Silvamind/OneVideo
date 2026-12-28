import AVFoundation

extension Soundtrack {
    static func inspect(_ url: URL) throws -> Soundtrack {
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else {
            throw MediaError("無法讀取背景音樂檔案")
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard !asset.hasProtectedContent, asset.isReadable, let track = asset.tracks(withMediaType: .audio).first,
            track.timeRange.start.isNumeric, track.timeRange.duration.isNumeric,
            track.timeRange.duration.seconds >= 0.01
        else {
            throw MediaError("請選擇可播放的本機音檔，例如 MP3、M4A 或 WAV")
        }
        let source = try PCMSource(url: url, range: track.timeRange)
        var probe = [Int16](repeating: 0, count: 2048)
        try probe.withUnsafeMutableBytes { try source.fill($0.baseAddress!, start: 0, count: 1024) }
        guard source.receivedSamples else { throw MediaError("找不到可解碼的聲音") }
        return Soundtrack(url: url, range: track.timeRange)
    }

    // Match the renderer's resampling, loops and end point, including trailing silence.
    func measure(samples: Int, loop: Bool, progress: (Double) throws -> Void) throws -> Double? {
        let reader = MusicReader(track: self, loop: loop)
        // After the last non-looping sample only overlapping gates can still contribute.
        let limit = loop ? samples : min(samples, reader.length + 24000)
        var meter = LoudnessMeter()
        var buffer = [Int16](repeating: 0, count: 4096 * 2)
        var position = 0
        while position < limit {
            let count = min(4096, limit - position)
            try autoreleasepool {
                try buffer.withUnsafeMutableBufferPointer { pcm in
                    let ptr = pcm.baseAddress!
                    memset(ptr, 0, count * 4)
                    try reader.fill(ptr, start: position, count: count)
                    meter.consume(UnsafeBufferPointer(start: ptr, count: count * 2))
                }
            }
            position += count
            try progress(Double(position) / Double(limit))
        }
        return meter.loudness
    }
}

// Each source owns a separate decoder. A video change only replaces the foreground decoder.
private final class PCMSource {
    private let origin: Double
    private let reader: AVAssetReader
    private let output: AVAssetReaderAudioMixOutput
    private var pending: CMSampleBuffer?
    private(set) var receivedSamples = false
    init(url: URL, range: CMTimeRange) throws {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else { throw MediaError("找不到音軌") }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
            AVLinearPCMIsFloatKey: false, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let r = try AVAssetReader(asset: asset)
        let out = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
        guard r.canAdd(out) else { throw MediaError("無法讀取音軌") }
        r.add(out)
        r.timeRange = range
        self.origin = range.start.seconds
        guard r.startReading() else { throw r.error ?? MediaError("音軌讀取失敗") }
        reader = r
        output = out
    }

    deinit { reader.cancelReading() }

    func fill(_ bytes: UnsafeMutableRawPointer, start: Int, count: Int) throws {
        while true {
            if pending == nil { pending = output.copyNextSampleBuffer() }
            guard let audio = pending else {
                if let failure = reader.error { throw failure }
                return
            }
            guard let data = audio.dataBuffer, audio.presentationTimeStamp.isNumeric else {
                throw MediaError("無效的音訊資料")
            }
            receivedSamples = true
            let begin = Int(((audio.presentationTimeStamp.seconds - origin) * 48000).rounded())
            let end = begin + audio.numSamples
            if begin >= start + count { return }
            let lo = max(start, begin)
            let hi = min(start + count, end)
            if hi > lo {
                let status = CMBlockBufferCopyDataBytes(
                    data, atOffset: (lo - begin) * 4, dataLength: (hi - lo) * 4,
                    destination: bytes.advanced(by: (lo - start) * 4))
                guard status == noErr else { throw MediaError("音軌取樣失敗 \(status)") }
            }
            if end > start + count { return }
            pending = nil
        }
    }

}

// Input is in project samples. A repeat can occur anywhere, including inside a single AAC input block.
private final class MusicReader {
    let track: Soundtrack
    let loop: Bool
    let length: Int
    private var source: PCMSource?
    init(track: Soundtrack, loop: Bool) {
        self.track = track
        self.loop = loop
        length = max(1, Int((track.duration * 48000).rounded()))
    }
    func fill(_ bytes: UnsafeMutableRawPointer, start: Int, count: Int) throws {
        var written = 0
        do {
            while written < count {
                let global = start + written
                if !loop && global >= length { break }
                let offset = global % length
                if source == nil || offset == 0 { source = try PCMSource(url: track.url, range: track.range) }
                let n = min(length - offset, count - written)
                try source?.fill(bytes.advanced(by: written * 4), start: offset, count: n)
                guard source?.receivedSamples == true else { throw MediaError("無法讀取背景音樂") }
                written += n
            }
        } catch { throw MediaError("\(track.name) · \(error.localizedDescription)") }
    }
}

// Audio is always processed in small interleaved stereo PCM blocks.
// Place samples by timestamp, leaving zeros for silent clips, track offsets and gaps.
final class AudioStream {
    private static let rate = 48000
    private static let format = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!.formatDescription
    private let plan: Timeline
    private let input: AVAssetWriterInput
    private var cursor = 0, index = 0
    private var foreground: PCMSource?
    private let music: MusicReader?
    private let musicGain: Double
    private var scratch = [Int16](repeating: 0, count: 4096 * 2)

    private func sample(_ frame: Int) -> Int { (frame * Self.rate + plan.fps / 2) / plan.fps }
    init(plan: Timeline, input: AVAssetWriterInput, musicGain: Double) {
        self.plan = plan
        self.input = input
        self.musicGain = musicGain
        self.music = plan.options.activeMusic.map { MusicReader(track: $0, loop: plan.options.loopMusic) }
    }

    private func mix(_ bytes: UnsafeMutableRawPointer, part: Timeline.Part, count: Int) throws {
        let clip = part.clip
        let options = plan.options
        if clip.audible && options.originalLevel > 0 {
            if foreground == nil { foreground = try PCMSource(url: clip.url, range: clip.range) }
            try foreground?.fill(bytes, start: cursor - sample(part.first), count: count)
        }
        guard music != nil || options.originalLevel != 1 else { return }
        let out = bytes.assumingMemoryBound(to: Int16.self)
        try scratch.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            memset(base, 0, count * 4)
            try music?.fill(base, start: cursor, count: count)
            let bed = base.assumingMemoryBound(to: Int16.self)
            for i in stride(from: 0, to: count * 2, by: 2) {
                let left = Double(out[i]) * options.originalLevel + Double(bed[i]) * musicGain
                let right = Double(out[i + 1]) * options.originalLevel + Double(bed[i + 1]) * musicGain
                // Link stereo peaks so a hot mix does not hard-clip or shift the stereo image.
                let peak = max(abs(left), abs(right))
                var scale = 1.0
                if peak > 26214 && (bed[i] != 0 || bed[i + 1] != 0) {
                    let excess = peak - 26214
                    scale = (26214 + 3000 * excess / (3000 + excess)) / peak
                }
                out[i] = Int16(clamping: Int((left * scale).rounded()))
                out[i + 1] = Int16(clamping: Int((right * scale).rounded()))
            }
        }
    }

    func push() throws -> Bool {
        guard index < plan.parts.count else { return false }
        let part = plan.parts[index]
        let end = sample(part.limit)
        let count = min(4096, end - cursor)
        var optional: CMBlockBuffer?
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count * 4,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: count * 4,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &optional) == noErr, let block = optional
        else {
            throw MediaError("無法配置音訊緩衝區")
        }
        var ptr: UnsafeMutablePointer<Int8>?
        guard
            CMBlockBufferGetDataPointer(
                block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &ptr) == noErr,
            let ptr
        else { throw MediaError("無法寫入音訊緩衝區") }
        memset(ptr, 0, count * 4)
        do { try mix(ptr, part: part, count: count) } catch {
            throw MediaError("\(part.clip.title) · \(error.localizedDescription)")
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48000),
            presentationTimeStamp: CMTime(value: Int64(cursor), timescale: 48000), decodeTimeStamp: .invalid)
        var stride = 4
        var buffer: CMSampleBuffer?
        guard
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: Self.format,
                sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                sampleSizeArray: &stride, sampleBufferOut: &buffer) == noErr, let buffer, input.append(buffer)
        else {
            throw MediaError("無法寫入音訊")
        }
        cursor += count
        if cursor == end {
            foreground = nil
            index += 1
        }
        return index < plan.parts.count
    }
}
