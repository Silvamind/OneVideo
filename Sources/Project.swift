import CoreGraphics
import CoreMedia
import Foundation

struct MediaError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

struct Clip: Identifiable {
    let id = UUID()
    let url: URL
    let size: CGSize
    let transform: CGAffineTransform
    let sourceDuration: Double?
    let hasAudio: Bool
    let color: String
    let hdr: Bool
    var note: String?
    var start = 0.0
    var end: Double = 2
    var muted = false
    var fill = false
    var zoom = 1.0
    var x = 0.0
    var y = 0.0
    var photo: Bool { sourceDuration == nil }
    var duration: Double { end - start }
    var audible: Bool { hasAudio && !muted }
    var title: String { url.lastPathComponent }
    var framing: Framing { Framing(fill: fill, zoom: zoom, x: x, y: y) }
}

struct Framing: Equatable {
    let fill: Bool
    let zoom, x, y: Double
    func frame(_ size: CGSize, in canvas: CGSize) -> CGRect {
        let sx = canvas.width / size.width
        let sy = canvas.height / size.height
        let scale = (fill ? max(sx, sy) : min(sx, sy)) * zoom
        let w = size.width * scale
        let h = size.height * scale
        let dx = max(0, w - canvas.width)
        let dy = max(0, h - canvas.height)
        return CGRect(x: (canvas.width - w + x * dx) / 2, y: (canvas.height - h + y * dy) / 2, width: w, height: h)
    }
}

enum Aspect: String, CaseIterable {
    case portrait = "3:4"
    case story = "9:16"
    case square = "1:1"
    case landscape = "16:9"
    case original = "跟隨首項"
    func dimensions(short: Int, original: CGSize?) -> CGSize {
        let ratio: Double
        switch self {
        case .portrait: ratio = 0.75
        case .story: ratio = 9.0 / 16
        case .square: ratio = 1
        case .landscape: ratio = 16.0 / 9
        case .original: ratio = (original?.width ?? 3) / (original?.height ?? 4)
        }
        let maxSide = Double(short) * 16 / 9
        let w = min(maxSide, Double(short) * max(1, ratio))
        let h = min(maxSide, Double(short) * max(1, 1 / ratio))
        func even(_ n: Double) -> Double { max(64, (n / 2).rounded() * 2) }
        return ratio >= 1
            ? CGSize(width: even(w), height: even(w / ratio)) : CGSize(width: even(h * ratio), height: even(h))
    }
}

enum OutputMode: String, CaseIterable {
    case auto = "自動"
    case hlg = "HDR · HLG"
    case dolby = "Dolby Vision 8.4"
    case sdr = "SDR · HEVC"
    case compatible = "SDR · H.264"
}
enum Quality: String, CaseIterable {
    case compact = "小檔"
    case balanced = "平衡"
    case high = "高畫質"
}
enum Transition: String, CaseIterable {
    case glide = "平滑左滑"
    case push = "左滑 · 原速"
    case cut = "直接切換"
    case fade = "淡化"

    // Count output frames, never display ticks or source video frames. The
    // incoming clip keeps at least one settled frame even after a tight trim.
    func frames(clipFrames: Int, fps: Int) -> Int {
        guard clipFrames > 1 else { return 0 }
        switch self {
        case .cut: return 0
        case .push: return min(Int((0.30 * Double(fps)).rounded()), (clipFrames + 1) / 2)
        case .fade: return min(Int((0.28 * Double(fps)).rounded()), (clipFrames + 1) / 2)
        case .glide:
            return min((fps + 1) / 2, Int((Double(clipFrames) * 0.6).rounded()), clipFrames - 1)
        }
    }
}

struct Soundtrack: Equatable {
    let url: URL
    let range: CMTimeRange
    var duration: Double { range.duration.seconds }
    var name: String { url.lastPathComponent }
}
struct Options {
    static let frameRates = [24, 25, 30, 50, 60, 120, 240]
    var aspect = Aspect.portrait
    var resolution = 1080
    var fps = 30
    var output = OutputMode.auto
    var quality = Quality.balanced
    var transition = Transition.glide
    var music: Soundtrack?
    var musicTargetLUFS = -20.0
    var exportMusic = true
    var originalLevel = 1.0
    var loopMusic = true
    var activeMusic: Soundtrack? { exportMusic ? music : nil }
    var fastPhotos = false
    var customMbps = 0.0
}

// Round cumulative boundaries once so hundreds of short clips don't accumulate a frame of drift per cut.
struct Timeline {
    struct Part {
        let clip: Clip
        let first: Int
        let limit: Int
        var count: Int { limit - first }
    }
    let parts: [Part]
    let options: Options
    let size: CGSize
    let hdr, audio, sparse: Bool
    let frames: Int
    var fps: Int { options.fps }
    var duration: Double { Double(frames) / Double(fps) }
    var dolby: Bool { options.output == .dolby }
    var h264: Bool { options.output == .compatible }
    var ext: String { dolby ? "mov" : "mp4" }
    var label: String { dolby ? "Dolby Vision 8.4" : (hdr ? "HDR · HLG" : (h264 ? "SDR · H.264" : "SDR · HEVC")) }
    var bitrate: Int {
        if options.customMbps > 0 { return Int(options.customMbps * 1_000_000) }
        let base: Double = hdr ? 7 : (h264 ? 6 : 4)
        let quality: Double = options.quality == .compact ? 0.6 : (options.quality == .high ? 1.75 : 1)
        let scale = pow(Double(options.resolution) / 1080, 1.95) * pow(Double(fps) / 30, 0.65)
        return Int(min(140, max(1.2, base * quality * scale * (sparse ? 4 : 1))) * 1_000_000)
    }
    var audioBitrate: Int {
        guard audio else { return 0 }
        guard options.activeMusic != nil && options.quality != .compact else { return 128_000 }
        return options.quality == .high ? 256_000 : 192_000
    }
    var megabytes: Double { duration * Double(bitrate + audioBitrate) / 8_000_000 }
    func time(_ frame: Int) -> CMTime { CMTime(value: Int64(frame), timescale: Int32(fps)) }
    func transitionFrames(_ part: Part) -> Int {
        guard part.first > 0 else { return 0 }
        return options.transition.frames(clipFrames: part.count, fps: fps)
    }
    func transitionLength(_ part: Part) -> Double {
        Double(transitionFrames(part)) / Double(fps)
    }
    init(_ clips: [Clip], _ opts: Options) {
        options = opts
        size = opts.aspect.dimensions(short: opts.resolution, original: clips.first?.size)
        hdr = opts.output == .hlg || opts.output == .dolby || (opts.output == .auto && clips.contains(where: \.hdr))
        audio = opts.activeMusic != nil || (opts.originalLevel > 0 && clips.contains(where: \.audible))
        sparse =
            opts.fps <= 60 && !audio && opts.fastPhotos && opts.transition == .cut && clips.allSatisfy(\.photo)
            && opts.output != .dolby
        var total = CMTime.zero
        var cursor = 0
        var result = [Part]()
        for clip in clips {
            total = CMTimeAdd(total, CMTime(seconds: clip.duration, preferredTimescale: 600000))
            let next = max(cursor + 1, Int(total.convertScale(Int32(opts.fps), method: .roundHalfAwayFromZero).value))
            result.append(Part(clip: clip, first: cursor, limit: next))
            cursor = next
        }
        parts = result
        frames = cursor
    }
}

func clockText(_ seconds: Double) -> String {
    let ticks = Int((max(0, seconds) * 100).rounded())
    let n = ticks / 100
    let label =
        n >= 3600
        ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) : String(format: "%02d:%02d", n / 60, n % 60)
    return label + String(format: ".%02d", ticks % 100)
}
extension Double {
    func clamped(_ low: Double, _ high: Double) -> Double { min(high, max(low, self)) }
}
extension CGSize { var pixels: String { "\(Int(width.rounded())) × \(Int(height.rounded()))" } }
