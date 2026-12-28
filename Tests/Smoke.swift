import AVFoundation
import CoreImage
import Foundation
import ImageIO
import VideoToolbox

@main struct Smoke {
    static let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "OneVideo-smoke-" + UUID().uuidString)
    static let size = CGSize(width: 640, height: 480)
    static func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
    static func check(_ ok: Bool, _ description: String) throws {
        if !ok { throw MediaError(description) }
    }

    static func chart(_ high: Bool) -> CIImage {
        let levels: [Float] = high ? [0.18, 1, 2, 4] : [0.18, 0.80, 0.90, 1]
        let pixels: [Float] = levels.flatMap { v in Array(repeating: [v, v, v, 1], count: 160).flatMap { $0 } }
        let data = pixels.withUnsafeBytes { Data($0) }
        let strip = CIImage(
            bitmapData: data, bytesPerRow: 640 * 16, size: CGSize(width: 640, height: 1), format: .RGBAf,
            colorSpace: Pixels.working)
        return strip.clampedToExtent().cropped(to: CGRect(origin: .zero, size: size))
    }

    static func photo(_ name: String, _ profile: CFString, hdr: Bool = true, large: Bool = false) throws -> Clip {
        let scale: CGFloat = large ? 12.6 : 1
        let cs = CGColorSpace(name: profile)!
        let base = chart(false).transformed(by: .init(scaleX: scale, y: scale))
        let options: [CIImageRepresentationOption: Any] =
            hdr ? [.hdrImage: chart(true).transformed(by: .init(scaleX: scale, y: scale))] : [:]
        let data =
            name.hasSuffix(".heic")
            ? Pixels.context.heifRepresentation(of: base, format: .RGBA8, colorSpace: cs, options: options)
            : Pixels.context.jpegRepresentation(of: base, colorSpace: cs, options: options)
        guard let data else { throw MediaError("Test photo creation failed") }
        try data.write(to: file(name))
        let clip = try Media.inspect(file(name), photoSeconds: 0.4)
        print("Photo", name, clip.size, clip.color, clip.hdr)
        try check(clip.hdr == hdr && clip.photo, "Wrong HDR detection: \(name)")
        return clip
    }

    // A JPEG with an XMP-only, full-strength scalar gain map following the primary JPEG.
    static func xmpFallback() throws {
        let white = CIImage(color: .white).cropped(to: CGRect(origin: .zero, size: size))
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        guard var bytes = Pixels.context.jpegRepresentation(of: chart(false), colorSpace: cs),
            let map = Pixels.context.jpegRepresentation(of: white, colorSpace: cs)
        else { throw MediaError("JPEG creation") }
        let packet = Data(
            ("http://ns.adobe.com/xap/1.0/\0" + """
                <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0" hdrgm:GainMapMax="2" hdrgm:HDRCapacityMax="2"/>
                </rdf:RDF></x:xmpmeta>
                """).utf8)
        let length = packet.count + 2
        bytes.append(contentsOf: [255, 216, 255, 225, UInt8(length >> 8), UInt8(length & 255)])
        bytes.append(packet)
        bytes.append(map.dropFirst(2))
        let url = file("XMP.jpg")
        try bytes.write(to: url)
        let parsed = try Media.openPhoto(url)
        let peak = brightness(parsed.image, x: 0.9)
        print(parsed.label, "XMP highlight", peak)
        try check(parsed.hdr && peak > 3.8, "XMP recovery")
    }

    static func testAudio(_ frame: Int) throws -> CMSampleBuffer {
        let audio = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!
        var block: CMBlockBuffer?
        let n = 2000
        let samples = (0..<(n * 2)).map { Int16(($0 * 713 % 2351) - 1175) }
        _ = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: n * 4, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: n * 4, flags: 0, blockBufferOut: &block)
        guard let block else { throw MediaError("Audio allocation") }
        _ = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n * 4)
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48000),
            presentationTimeStamp: CMTime(value: Int64(frame), timescale: 24), decodeTimeStamp: .invalid)
        var stride = 4
        var sample: CMSampleBuffer?
        _ = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: audio.formatDescription, sampleCount: n,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &stride,
            sampleBufferOut: &sample)
        guard let sample else { throw MediaError("PCM creation") }
        return sample
    }

    static func movie() throws -> Clip {
        let url = file("phone.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let compression: [String: Any] = [
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel, AVVideoAverageBitRateKey: 3_000_000,
            kVTCompressionPropertyKey_HDRMetadataInsertionMode as String: kVTHDRMetadataInsertionMode_Auto,
        ]
        let colors = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
        ]
        let video = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 640,
                AVVideoHeightKey: 480, AVVideoCompressionPropertiesKey: compression, AVVideoColorPropertiesKey: colors,
            ])
        video.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 480, ty: 0)
        let audio = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128000,
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: video,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 480,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? MediaError("Writer") }
        writer.startSession(atSourceTime: .zero)
        for i in 0..<24 {
            let deadline = Date().addingTimeInterval(5)
            while !video.isReadyForMoreMediaData || !audio.isReadyForMoreMediaData {
                guard Date() < deadline else { throw MediaError("Fixture writer stalled") }
                usleep(1000)
            }
            var px: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &px) == 0, let px
            else { throw MediaError("Pool") }
            Pixels.context.render(
                chart(i >= 6), to: px, bounds: CGRect(origin: .zero, size: size), colorSpace: Pixels.hlg)
            guard adaptor.append(px, withPresentationTime: CMTime(value: Int64(i), timescale: 24)),
                audio.append(try testAudio(i))
            else { throw MediaError("Fixture append") }
        }
        video.markAsFinished()
        audio.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else { throw writer.error ?? MediaError("Fixture finish") }
        let clip = try Media.inspect(url)
        print("Movie", clip.size, clip.color, clip.hasAudio)
        try check(!clip.photo && clip.hasAudio && clip.hdr && clip.size.width == 480, "HDR video detection or rotation")
        return clip
    }

    static func brightness(_ image: CIImage, x: Double = 0.5, y: Double = 0.5) -> Float {
        var vals = [Float](repeating: 0, count: 4)
        Pixels.context.render(
            image, toBitmap: &vals, rowBytes: 16,
            bounds: CGRect(
                x: (image.extent.width * x).rounded(), y: (image.extent.height * y).rounded(), width: 1, height: 1),
            format: .RGBAf, colorSpace: Pixels.working)
        return vals[0]
    }

    static func verify(_ url: URL, _ plan: Timeline, signal: ClosedRange<Double>? = nil) throws {
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset)
        let fmt =
            plan.hdr
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let out = AVAssetReaderTrackOutput(
            track: asset.tracks(withMediaType: .video)[0],
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: fmt])
        reader.add(out)
        try check(reader.startReading(), "No decoded video")
        var n = 0
        var levels: [Float] = []
        while let buf = out.copyNextSampleBuffer() {
            let pos = plan.sparse ? plan.parts[n].first : n
            try check(
                CMTimeCompare(buf.presentationTimeStamp, plan.time(pos)) == 0,
                "Timestamp \(n) at \(buf.presentationTimeStamp.seconds), expected \(plan.time(pos).seconds)")
            if plan.parts.contains(where: { $0.first == pos }), let px = buf.imageBuffer {
                let img = CIImage(cvPixelBuffer: px)
                let rotated = plan.parts.first(where: { $0.first == pos })?.clip.photo == false
                let v = rotated ? brightness(img, y: 0.12) : brightness(img, x: 0.88)
                levels.append(v)
            }
            n += 1
        }
        print("Readback", url.lastPathComponent, n, "frames", asset.duration.seconds, "s", levels.prefix(5))
        try check(n == (plan.sparse ? plan.parts.count : plan.frames), "Wrong frame count")
        if signal != nil {
            try check(
                levels.count == 5 && levels[0] > 3 && levels[1] > 3 && levels[2] > 3 && levels[3] > 3
                    && levels[4] < 1.1, "HDR/SDR level or orientation")
        }
        if let signal {
            let r = try AVAssetReader(asset: asset)
            let audio = AVAssetReaderTrackOutput(
                track: asset.tracks(withMediaType: .audio)[0],
                outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ])
            r.add(audio)
            try check(r.startReading(), "No audio")
            var active = 0
            var quiet = 0
            var count = 0
            while let buf = audio.copyNextSampleBuffer(), let b = buf.dataBuffer {
                count += buf.numSamples
                let t = buf.presentationTimeStamp.seconds
                var pcm = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(b) / 2)
                _ = pcm.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(b, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
                }
                for off in stride(from: 0, to: pcm.count, by: 192) {
                    let pos = t + Double(off) / 96000
                    if signal.contains(pos) && abs(Int(pcm[off])) > 100 { active += 1 }
                    if pos < 0.3 && abs(Int(pcm[off])) < 10 { quiet += 1 }
                }
            }
            print("Audio", active, quiet, count, plan.duration)
            try check(
                active > 80 && quiet > 100 && abs(Double(count) / 48000 - plan.duration) < 0.03,
                "Audio samples or alignment incorrect")
        }
    }

    // Three 250 ms regions of non-musical test noise (low, high, off).
    // The length intentionally doesn't line up with the picture changes or AAC blocks.
    static func makeNoise(_ name: String) throws -> Soundtrack {
        let url = file(name)
        let settings: [String: Any] = [
            AVFormatIDKey: name.hasSuffix("wav") ? kAudioFormatLinearPCM : kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
        ]
        do {
            let stream = try AVAudioFile(forWriting: url, settings: settings)
            let count: AVAudioFrameCount = 33075
            let buffer = AVAudioPCMBuffer(pcmFormat: stream.processingFormat, frameCapacity: count)!
            buffer.frameLength = count
            var state: UInt32 = 77
            for i in 0..<Int(count) {
                state = state &* 1_664_525 &+ 1_013_904_223
                let noise = Float(Int32(bitPattern: state)) / Float(Int32.max)
                buffer.floatChannelData![0][i] = noise * [Float(0.10), 0.45, 0][i / 11025]
            }
            try stream.write(from: buffer)
        }
        return try Soundtrack.inspect(url)
    }
    static func rms(_ url: URL, at times: [Double]) throws -> [Double] {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else { throw MediaError("Missing AAC track") }
        let read = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
        read.add(out)
        try check(read.startReading(), "Cannot read mix")
        var sums = times.map { _ in 0.0 }
        var counts = times.map { _ in 0 }
        while let s = out.copyNextSampleBuffer(), let b = s.dataBuffer {
            var data = [Int16](repeating: 0, count: s.numSamples * 2)
            let status = data.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(b, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }
            try check(status == noErr, "Invalid AAC samples")
            for i in 0..<s.numSamples {
                let time = s.presentationTimeStamp.seconds + Double(i) / 48000
                for j in times.indices where abs(time - times[j]) < 0.035 {
                    let amp = Double(data[i * 2])
                    sums[j] += amp * amp
                    counts[j] += 1
                }
            }
        }
        try check(counts.allSatisfy { $0 > 3000 }, "Mix has missing samples")
        let levels = times.indices.map { sqrt(sums[$0] / Double(counts[$0])) }
        print("Decoded RMS", url.lastPathComponent, levels.map { Int($0) })
        return levels
    }

    static func calibration() throws {
        // Identical channels, 1 kHz sine at -23 dBFS peak, ~-23 LUFS in stereo.
        func feed(_ meter: inout LoudnessMeter, _ peak: Double, _ frames: Int) {
            let data = (0..<frames).flatMap { i -> [Int16] in
                let v = Int16((peak * 32768 * sin(2 * Double.pi * Double(i) / 48)).rounded())
                return [v, v]
            }
            data.withUnsafeBufferPointer { meter.consume($0) }
        }
        var meter = LoudnessMeter()
        let peak = pow(10.0, -23.0 / 20)
        feed(&meter, peak, 4800)
        try check(abs((meter.loudness ?? 0) + 23) < 0.06, "Short estimate")
        feed(&meter, peak, 43200)
        let calibration = meter.loudness ?? 0
        try check(abs(calibration + 23) < 0.05, "Stereo BS.1770 calibration")
        feed(&meter, peak * 0.01, 192000)
        try check(abs((meter.loudness ?? 0) + 23) < 1, "Relative loudness gate")
        var silence = LoudnessMeter()
        feed(&silence, 0, 48000)
        try check(silence.loudness == nil, "Silence must have no normalization gain")
        print("1 kHz stereo calibration", calibration, "LUFS")
    }

    static func truncatedMusic(_ clip: Clip) throws {
        let url = file("Levels.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!
        do {
            let stream = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: stream.processingFormat, frameCapacity: 48000)!
            buffer.frameLength = 48000
            for i in 0..<48000 {
                let peak = i < 28800 ? pow(10.0, -30.0 / 20) : 0.65
                let sample = Float(peak * sin(2 * Double.pi * Double(i) / 48))
                buffer.floatChannelData![0][i] = sample
                buffer.floatChannelData![1][i] = sample
            }
            try stream.write(from: buffer)
        }
        var opts = Options()
        opts.resolution = 720
        opts.music = try Soundtrack.inspect(url)
        opts.musicTargetLUFS = -16
        var short = clip
        short.end = 0.6
        let dest = file("Truncated.mp4")
        let output = try ExportJob().run(plan: Timeline([short], opts), to: dest)
        let rmsValue = try rms(dest, at: [0.31])[0]
        let fromAmplitude = 20 * log10(sqrt(2) * rmsValue / 32768)
        print("Trimmed AAC target -16, meter", output ?? 0, "independent sine amplitude", fromAmplitude)
        try check(abs((output ?? 0) + 16) < 0.25 && abs(fromAmplitude + 16) < 0.25, "Trimmed LUFS or boost")
        opts.exportMusic = false
        let silent = file("PreviewOnly.mp4")
        try ExportJob().run(plan: Timeline([short], opts), to: silent)
        try check(AVURLAsset(url: silent).tracks(withMediaType: .audio).isEmpty, "Preview-only audio in export")
    }

    static func motionCadence(_ dark: Clip, _ light: Clip) throws {
        try check(SlideMotion.exposureKernel != nil, "Slide kernel failed to compile")
        try check(
            Options.frameRates.contains(120) && Options.frameRates.contains(240), "Missing high frame rate selection")
        for fps in Options.frameRates {
            let u = (0...100).map { SlideMotion.position(Double($0) / 100) }
            try check(
                u.first == 0 && u.last == 1 && zip(u, u.dropFirst()).allSatisfy { $0 < $1 }, "Non-monotonic easing")
            try check(SlideMotion.taps * fps >= 240, "Insufficient temporal sampling")
            for length in 1...fps {
                let count = Transition.glide.frames(clipFrames: length, fps: fps)
                try check(count <= length - 1, "No settled frame")
            }
        }
        var a = dark
        var b = light
        a.end = 1
        b.end = 1
        for fps in [30, 60, 120, 240] {
            var options = Options()
            options.fps = fps
            options.aspect = .square
            let plan = Timeline([a, b, a], options)
            try check(
                options.transition == .glide && plan.transitionLength(plan.parts[1]) == 0.5, "Smooth slide default")
            try check(plan.transitionFrames(plan.parts[1]) == fps / 2, "Slide frame count")
            try check(Transition.push.frames(clipFrames: fps, fps: fps) == fps * 3 / 10, "Original slide time")
            let url = file("Glide-\(fps).mp4")
            try ExportJob().run(plan: plan, to: url)
            try verify(url, plan)
            let reader = try VideoReader(Media.inspect(url))
            var maxStep = 0
            var widest = 0
            for part in plan.parts.dropFirst() {
                let intoLight = part.first == fps
                var last = 0
                let steps = fps / 2
                for k in 0...steps {
                    let frame = try reader.frame(at: Double(part.first + k) / Double(fps))
                    var rgba = [Float](repeating: 0, count: 1080 * 4)
                    Pixels.context.render(
                        frame, toBitmap: &rgba, rowBytes: 1080 * 16,
                        bounds: CGRect(x: 0, y: 540, width: 1080, height: 1), format: .RGBAf, colorSpace: Pixels.working
                    )
                    let row = (0..<1080).map { rgba[4 * $0] }
                    let position = row.filter { ($0 > 0.475) == intoLight }.count
                    let band = row.filter { $0 > 0.13 && $0 < 0.8 }.count
                    widest = max(widest, band)
                    let expected = SlideMotion.position((Double(k) + 0.5) / Double(steps)) * 1080
                    try check(
                        abs(Double(position) - expected) <= 4 && row.min()! > 0.01,
                        "Slide position or seam at \(fps)/\(k): \(position), expected \(expected)")
                    let lastExpected = SlideMotion.position((Double(k) - 0.5) / Double(steps)) * 1080
                    // At 240 fps the easing curve starts and ends with sub-pixel motion.
                    try check(
                        position >= last && (position != last || expected - lastExpected < 1.5),
                        "Reversed or repeated slide frame at \(fps) / \(k): \(last) to \(position)")
                    maxStep = max(maxStep, position - last)
                    if k == steps { try check(position == 1080 && band == 0, "Residual blur after slide") }
                    last = position
                }
            }
            print("Glide", fps, "fps, maximum step", maxStep, "px, blurred band", widest, "px")
            try check(
                (maxStep - 3) * fps <= 2700 && widest * fps > 800 && widest * fps < 1800, "Slide velocity or exposure")
            if fps > 60 {
                options.fastPhotos = true
                options.transition = .cut
                try check(!Timeline([a, b], options).sparse, "High frame rate must remain constant")
            }
        }
    }

    static func transitionsAndMusic(_ photo: Clip, _ video: Clip) throws {
        func solid(_ name: String, _ value: CGFloat) throws -> Clip {
            let color = CIColor(red: value, green: value, blue: value)
            let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 320))
            let data = Pixels.context.jpegRepresentation(of: image, colorSpace: Pixels.rec709)!
            try data.write(to: file(name))
            return try Media.inspect(file(name), photoSeconds: 0.6)
        }
        let dark = try solid("Dark.jpg", 0.19)
        let light = try solid("Light.jpg", 0.93)
        try motionCadence(dark, light)
        var opts = Options()
        opts.transition = .push
        opts.aspect = .square
        opts.resolution = 720
        opts.fastPhotos = true
        opts.music = try makeNoise("Probe.wav")
        let plan = Timeline([dark, light, dark], opts)
        try check(plan.audio && !plan.sparse && plan.frames == 54, "Original slide plan")
        let url = file("Slides.mp4")
        let measured = try ExportJob().run(plan: plan, to: url)
        print("Looped AAC", opts.musicTargetLUFS, "->", measured ?? 0, "LUFS")
        try check(abs((measured ?? 0) - opts.musicTargetLUFS) < 1.0, "Loop normalization")
        try verify(url, plan)
        let reader = try VideoReader(Media.inspect(url))
        for part in plan.parts.dropFirst() {
            let intoWhite = part.first == 18
            for i in 0...9 {
                let t = Double(i) / 9
                let expected = t * t * (3 - 2 * t)
                let frame = try reader.frame(at: Double(part.first + i) / 30)
                var rgba = [Float](repeating: 0, count: 720 * 4)
                Pixels.context.render(
                    frame, toBitmap: &rgba, rowBytes: 720 * 16, bounds: CGRect(x: 0, y: 360, width: 720, height: 1),
                    format: .RGBAf, colorSpace: Pixels.working)
                let row = (0..<720).map { rgba[4 * $0] }
                let newPixels = row.map { ($0 > 0.35) == intoWhite }
                let fraction = Double(newPixels.filter { $0 }.count) / 720
                try check(
                    abs(fraction - expected) < 0.012 && row.min()! > 0.005,
                    "Slide seam or timing \(part.first+i) \(fraction) vs \(expected)")
                if i > 0 && i < 9 {
                    try check(!newPixels[4] && newPixels[715], "Incoming pixels should enter from right")
                }
            }
        }
        let bed = try rms(url, at: [0.12, 0.37, 0.65, 0.87, 1.12, 1.37, 1.62])
        try check(
            bed[0] > 100 && bed[1] > 3 * bed[0] && bed[2] < 10 && bed[5] < 10 && bed[4] > 3 * bed[3] && bed[6] > 100,
            "Music loop or cross-clip position")
        opts.transition = .cut
        opts.loopMusic = false
        opts.musicTargetLUFS = -14
        opts.music = try makeNoise("Probe.m4a")
        let once = Timeline([dark, light], opts)
        try check(!once.sparse && once.audio, "Music should disable sparse encoding")
        let onceURL = file("Once.mp4")
        let single = try ExportJob().run(plan: once, to: onceURL)
        print("Once AAC", opts.musicTargetLUFS, "->", single ?? 0, "LUFS")
        try check(abs((single ?? 0) - opts.musicTargetLUFS) < 1.0, "No-loop normalization")
        let played = try rms(onceURL, at: [0.12, 0.37, 0.90, 1.12])
        try check(
            played[0] > 1.4 * bed[0] && played[1] > 1.4 * bed[1] && played[2] < 10 && played[3] < 10,
            "Gain or no-repeat")
        opts.transition = .glide
        opts.loopMusic = true
        opts.musicTargetLUFS = -20
        opts.originalLevel = 0.65
        var muted = video
        muted.muted = true
        let mix = Timeline([photo, video, photo, muted], opts)
        let mixedURL = file("HDR-Mix.mp4")
        let finalMix = try ExportJob().run(plan: mix, to: mixedURL)
        print("With video sound", finalMix ?? 0, "LUFS")
        try check(finalMix != nil, "Mixed readback")
        try verify(mixedURL, mix)
        let mixed = try rms(mixedURL, at: [0.12, 0.61, 0.84, 1.09, 1.40, 1.68])
        try check(
            mix.hdr && mixed[0] > 100 && mixed[1] > 80 && mixed[2] > 100 && mixed[3] > 500 && mixed[4] < 10
                && mixed[5] > 100, "HDR mixing or clip mute")
        opts.exportMusic = false
        try check(!Timeline([photo, muted], opts).audio, "Muted project has audio")
        do {
            try ExportJob().run(plan: mix, to: opts.music!.url)
            throw MediaError("Music overwrite")
        } catch let e as MediaError where e.localizedDescription.contains("覆寫") {}
    }

    @MainActor static func testPreview() throws {
        let editor = Editor()
        let p = editor.preview
        func wait(_ name: String, _ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(4)
            while !condition() {
                if let fault = p.fault { throw MediaError(fault) }
                if Date() > deadline {
                    throw MediaError(
                        "Preview timeout \(name), \(p.item?.title ?? "-") at \(p.elapsed), \(p.transitionProgress)")
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }
        func sliding() -> Bool {
            p.frame != nil && p.previous != nil && p.transitionProgress > 0.05 && p.transitionProgress < 0.96
        }
        editor.photoSeconds = 0.65
        editor.add(["Dark.jpg", "Probe.m4a", "phone.mov", "Light.jpg"].map(file))
        try wait("import") { !editor.loading && p.frame != nil }
        try check(
            editor.items.count == 3 && editor.settings.music?.name == "Probe.m4a" && editor.message == nil,
            "Mixed audio drop")
        editor.items[1].muted = true
        editor.go(1)
        try wait("manual movie") { sliding() && !p.playing }
        try wait("manual movie complete") { p.previous == nil }
        editor.go(1)
        try wait("manual photo") { sliding() && p.elapsed == 0 }
        try wait("manual photo complete") { p.previous == nil }
        let third = editor.timeline.parts[2]
        editor.seekProject(editor.timeline.time(third.first).seconds + editor.timeline.transitionLength(third) / 2)
        try wait("scrub movie to photo") { sliding() }
        try check(abs(p.transitionProgress - 0.5) < 0.01, "Scrub timing")
        for fps in [120, 240, 30] {
            editor.settings.fps = fps
            let count = editor.timeline.transitionFrames(editor.timeline.parts[2])
            try check(abs(p.transitionFrameStep * Double(count) - 1) < 0.0001, "Preview frame step after changing fps")
        }
        editor.seekProject(0)
        try wait("first frame") { p.frame != nil }
        // Keep the local device silent. Decoded levels are tested separately.
        let music = try AVAudioPlayer(contentsOf: file("Probe.m4a"))
        p.setMusic(music)
        p.setLevels(editor.settings)
        editor.previewMusicLevel = 0.72
        editor.settings.musicTargetLUFS = -26
        try check(abs(music.volume - 0.72) < 0.001, "Output target changed monitor")
        editor.settings.exportMusic = false
        try check(!editor.timeline.audio && abs(music.volume - 0.72) < 0.001, "Preview-only music")
        editor.settings.exportMusic = true
        editor.previewMusicLevel = 0
        let mutedPreviewPlan = editor.timeline
        try check(mutedPreviewPlan.audio && mutedPreviewPlan.options.musicTargetLUFS == -26, "Monitor changed export")
        let output = file("MonitorMuted.mp4")
        let result = try ExportJob().run(plan: mutedPreviewPlan, to: output)
        print("Muted monitor export", result ?? 0, "LUFS")
        try check(abs((result ?? 0) + 26) < 1.0, "Monitor mute leaked into export")
        editor.result = output
        editor.previewMusicLevel = 0.5
        try check(editor.result == output && abs(music.volume - 0.5) < 0.001, "Monitor invalidated export")
        editor.previewMusicLevel = 0
        editor.togglePlay()
        try wait("photo to movie") { editor.index == 1 && sliding() }
        try check(music.isPlaying && music.volume == 0, "Preview music playback")
        editor.togglePlay()
        let progress = p.transitionProgress
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        try check(!music.isPlaying && p.transitionProgress == progress && sliding(), "Pause during slide")
        editor.togglePlay()
        try wait("movie to photo") { editor.index == 2 && sliding() }
        try check(music.isPlaying, "BGM across video")
        try wait("end") { p.ended && !music.isPlaying }
        editor.removeMusic()
        try check(editor.settings.music == nil && !editor.timeline.audio, "Remove BGM")
        editor.clear()
        print("Preview: mixed import, manual and automatic slides, seek, pause, music and end passed")
    }

    @MainActor static func run() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard Pixels.device != nil else { throw MediaError("Metal unavailable") }
        try calibration()
        let a = try photo("709.jpg", CGColorSpace.itur_709)
        let b = try photo("p3.jpg", CGColorSpace.displayP3)
        let c = try photo("p3.heic", CGColorSpace.displayP3, large: true)
        let d = try photo("sdr.jpg", CGColorSpace.displayP3, hdr: false)
        try xmpFallback()
        var v = try movie()
        v.start = 0.3
        v.end = 0.8
        try transitionsAndMusic(a, v)
        try truncatedMusic(a)
        try testPreview()
        var opts = Options()
        opts.resolution = 720
        opts.transition = .cut
        func export(_ items: [Clip], _ name: String, signal: ClosedRange<Double>? = nil) throws {
            let p = Timeline(items, opts)
            let url = file(name + "." + p.ext)
            try ExportJob().run(plan: p, to: url)
            try verify(url, p, signal: signal)
        }
        try export([a, v, b, c, d], "Mixed", signal: 0.46...0.82)
        opts.output = .dolby
        opts.transition = .glide
        try export([b, v], "Dolby")
        opts.output = .compatible
        opts.transition = .fade
        v.muted = true
        v.fill = true
        v.zoom = 1.4
        v.x = -1
        try export([d, b, v], "SDR")
        opts = Options()
        opts.transition = .cut
        opts.fastPhotos = true
        try export([a, b], "Sparse")
        opts = Options()
        opts.resolution = 2160
        opts.fps = 60
        opts.aspect = .story
        var short = b
        short.end = 0.1
        try export([short], "4K60")
        opts.fps = 30
        var large = c
        large.end = 1
        let hdrPlan = Timeline([b, large], opts)
        let hdrURL = file("4K-glide.mp4")
        let t = ProcessInfo.processInfo.systemUptime
        try ExportJob().run(plan: hdrPlan, to: hdrURL)
        print("4K slide, 48 MP incoming HEIC", ProcessInfo.processInfo.systemUptime - t, "seconds")
        try verify(hdrURL, hdrPlan)
        let hdrReader = try VideoReader(Media.inspect(hdrURL))
        let mid = try hdrReader.frame(at: 19.0 / 30)
        let settled = try hdrReader.frame(at: 30.0 / 30)
        let highlights = [brightness(mid, x: 0.38), brightness(settled, x: 0.88)]
        print("4K HDR highlights during and after slide", highlights)
        try check(highlights.allSatisfy { $0 > 3 }, "Slide clipped HDR")
        for fps in [120, 240] {
            opts = Options()
            opts.fps = fps
            opts.music = try Soundtrack.inspect(file("Probe.wav"))
            var movieInput = v
            movieInput.muted = false
            try export([a, movieInput, b], "Mix-\(fps)")
            let levels = try rms(file("Mix-\(fps).mp4"), at: [0.12, 0.37, 0.61, 0.84, 1.09])
            try check(
                levels[0] > 100 && levels[1] > 3 * levels[0] && levels[2] > 80 && levels[3] > 100 && levels[4] > 500,
                "High-rate audio alignment")
            opts.music = nil
            opts.output = .dolby
            opts.transition = .push
            try export([short, large], "Dolby-\(fps)")
            opts.output = .hlg
            opts.transition = .glide
            opts.aspect = .story
            opts.resolution = 2160
            try export([short, large], "4K-\(fps)")
        }
        opts = Options()
        let unchanged = try Data(contentsOf: a.url)
        do {
            try ExportJob().run(plan: Timeline([a], opts), to: a.url)
            throw MediaError("Unsafe overwrite")
        } catch let e as MediaError where e.localizedDescription.contains("覆寫") {}
        let after = try Data(contentsOf: a.url)
        try check(after == unchanged, "Original changed")
        let target = file("stop.mp4")
        var job: ExportJob!
        job = ExportJob { fraction in if fraction > 0.1 { job.cancel() } }
        do {
            try job.run(plan: Timeline([v], opts), to: target)
            throw MediaError("Cancel failed")
        } catch is CancellationError {}
        job = nil
        try check(!FileManager.default.fileExists(atPath: target.path), "Cancelled file left over")
        if CommandLine.arguments.contains("--stress") {
            var many = [Clip]()
            for i in 0..<3600 {
                let url = file("photo-\(i).jpg")
                try FileManager.default.linkItem(at: i % 2 == 0 ? a.url : b.url, to: url)
                many.append(try autoreleasepool { try Media.inspect(url) })
            }
            opts = Options()
            opts.transition = .cut
            opts.fastPhotos = true
            var start = ProcessInfo.processInfo.systemUptime
            try export(many, "TwoHours")
            print("3,600 photos including verification", ProcessInfo.processInfo.systemUptime - start)
            opts.fastPhotos = false
            var mixed = [Clip]()
            for i in 0..<500 {
                let url = file("movie-\(i).mov")
                try FileManager.default.linkItem(at: v.url, to: url)
                var item = try autoreleasepool { try Media.inspect(url) }
                item.start = 0.3
                item.end = 0.8
                var photo = many[i]
                photo.end = 0.5
                mixed.append(contentsOf: [photo, item])
            }
            start = ProcessInfo.processInfo.systemUptime
            try export(mixed, "ThousandItems")
            print("1,000 inputs including verification", ProcessInfo.processInfo.systemUptime - start)
        }
        for path in CommandLine.arguments.dropFirst() where path != "--stress" {
            var input = try Media.inspect(URL(fileURLWithPath: path))
            if !input.photo { input.end = min(input.end, 3.65) }
            try export([a, input, d], "External")
        }
    }
    static func main() {
        do {
            try run()
            print("All checks passed")
        } catch {
            print("FAILED:", error.localizedDescription, error)
            exit(1)
        }
    }
}
