import AVFoundation
import CoreImage

// Keep one current and one look-ahead frame. Selection is by presentation time,
// not nominal frame rate, so variable-rate and high-frame-rate clips play at 1×.
final class VideoReader {
    let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let clip: Clip
    private var current: CMSampleBuffer?
    private var next: CMSampleBuffer?

    init(_ clip: Clip) throws {
        self.clip = clip
        let asset = AVURLAsset(url: clip.url)
        guard let track = asset.tracks(withMediaType: .video).first else { throw MediaError("找不到影片軌") }
        reader = try AVAssetReader(asset: asset)
        let format =
            clip.hdr
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaError("不支援影片解碼") }
        reader.add(output)
        reader.timeRange = clip.range
        guard reader.startReading() else { throw reader.error ?? MediaError("影片讀取失敗") }
        next = output.copyNextSampleBuffer()
    }
    func frame(at local: Double) throws -> CIImage {
        while let sample = next, current == nil || sample.presentationTimeStamp.seconds <= clip.start + local + 0.00001
        {
            current = sample
            next = output.copyNextSampleBuffer()
        }
        if let error = reader.error { throw error }
        guard let buffer = current?.imageBuffer else { throw MediaError("所選時間範圍沒有可讀取的影格") }
        return Pixels.oriented(CIImage(cvPixelBuffer: buffer), transform: clip.transform)
    }
    deinit { reader.cancelReading() }
}

extension Clip {
    var range: CMTimeRange {
        CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600000),
            end: CMTime(seconds: end, preferredTimescale: 600000))
    }
}

final class PictureStream {
    let plan: Timeline
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var index = 0, cursor = 0
    private var cached: CVPixelBuffer?
    private var movie: VideoReader?
    private var previous: CIImage?
    private let tags: CFDictionary
    private let bounds: CGRect
    private let space: CGColorSpace
    private let report: (Double) -> Void

    init(plan: Timeline, adaptor: AVAssetWriterInputPixelBufferAdaptor, report: @escaping (Double) -> Void) {
        self.plan = plan
        self.adaptor = adaptor
        self.report = report
        bounds = CGRect(origin: .zero, size: plan.size)
        space = plan.hdr ? Pixels.hlg : Pixels.rec709
        tags =
            [
                kCVImageBufferColorPrimariesKey: plan.hdr
                    ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2,
                kCVImageBufferTransferFunctionKey: plan.hdr
                    ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_ITU_R_709_2,
                kCVImageBufferYCbCrMatrixKey: plan.hdr
                    ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            ] as CFDictionary
    }
    private func render(_ image: CIImage) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool,
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let dest = buffer
        else {
            throw MediaError("無法配置影像緩衝區，請降低輸出尺寸")
        }
        CVBufferSetAttachments(dest, tags, .shouldPropagate)
        Pixels.context.render(image, to: dest, bounds: bounds, colorSpace: space)
        return dest
    }

    // Resolve gain maps, crop and scale a still once. Reusing a lazy CIImage
    // here would repeat the full-resolution work on every sliding frame.
    private func photo(_ clip: Clip) throws -> CVPixelBuffer {
        let input = try Media.openPhoto(clip.url)
        if clip.hdr && !input.hdr { throw MediaError("相片的 HDR 資訊無法還原") }
        return try render(Pixels.compose(input.image, clip: clip, size: plan.size, hdr: plan.hdr))
    }

    private func canvas(_ buffer: CVPixelBuffer) -> CIImage {
        // Reinterpret in the exact same transfer space used for the render.
        CIImage(cvPixelBuffer: buffer, options: [.colorSpace: space])
    }

    func push() throws -> Bool {
        guard index < plan.parts.count else { return false }
        let part = plan.parts[index]
        let clip = part.clip
        let localFrame = cursor - part.first
        let local = Double(localFrame) / Double(plan.fps)
        do {
            if clip.photo && cached == nil { cached = try photo(clip) }
            let steps = previous == nil ? 0 : plan.transitionFrames(part)
            if localFrame >= steps { previous = nil }
            let px: CVPixelBuffer
            if let cached, previous == nil {
                px = cached
            } else {
                var frame: CIImage
                if let cached {
                    frame = canvas(cached)
                } else {
                    if movie == nil { movie = try VideoReader(clip) }
                    guard let movie else { throw MediaError("無法開啟影片") }
                    frame = Pixels.compose(try movie.frame(at: local), clip: clip, size: plan.size, hdr: plan.hdr)
                }
                if let previous {
                    frame = Pixels.transition(
                        frame, from: previous, style: plan.options.transition,
                        progress: Double(localFrame) / Double(steps),
                        frameStep: 1 / Double(steps))
                }
                px = try render(frame)
            }
            guard adaptor.append(px, withPresentationTime: plan.time(cursor)) else {
                throw MediaError("無法寫入第 \(cursor+1) 幀")
            }
            cursor = plan.sparse ? part.limit : cursor + 1
            if cursor == part.limit {
                previous = plan.options.transition == .cut ? nil : canvas(px)
                movie = nil
                cached = nil
                index += 1
            }
            if cursor % 6 == 0 || cursor == part.limit { report(Double(cursor) / Double(plan.frames)) }
            return cursor < plan.frames
        } catch { throw MediaError("\(clip.title) · \(error.localizedDescription)") }
    }
}
