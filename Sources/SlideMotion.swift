import CoreImage
import Foundation

enum SlideMotion {
    // Integrate a raised-cosine velocity ramp. Travel at a constant, capped
    // velocity through the centre with zero acceleration at both joins.
    static func position(_ phase: Double) -> Double {
        let t = phase.clamped(0, 1)
        let u = min(t, 1 - t)
        let ramp = 0.20
        let distance =
            u < ramp
            ? 0.5 * (u - ramp / .pi * sin(.pi * u / ramp))
            : u - ramp * 0.5
        let x = distance / (1 - ramp)
        return t <= 0.5 ? x : 1 - x
    }

    // Integrate the translation during a single exposure, in the linear HDR
    // working space. Only the slide is sampled at sub-frame times. We never
    // decode a movie, scale a photo or submit to the encoder once per tap.
    static let taps = 16
    static let exposureKernel: CIKernel? = {
        let terms = (0..<taps).map { i in
            let offset = "p\(i/4)." + ["x", "y", "z", "w"][i % 4]
            return "sample(strip, samplerTransform(strip, xy + vec2(\(offset), 0.0)))"
        }
        return CIKernel(
            source: """
                kernel vec4 integrateSlide(sampler strip, vec4 p0, vec4 p1, vec4 p2, vec4 p3) {
                    vec2 xy = destCoord();
                    return (\(terms.joined(separator:" + "))) * 0.0625;
                }
                """)
    }()

    static func compose(outgoing: CIImage, incoming: CIImage, progress: Double, step: Double) -> CIImage {
        let bounds = incoming.extent
        let w = bounds.width
        // One contiguous strip allows even the seam to move during exposure.
        let next = incoming.transformed(by: .init(translationX: w, y: 0))
        let strip = next.composited(over: outgoing.cropped(to: bounds))
        let phase = (progress + 0.5 * step).clamped(0, 1)
        let centre = position(phase) * w
        // Bound the streak on exceptionally short clips.
        let shutter = min(0.64 * step, 0.058)
        let offsets = (0..<taps).map { i -> CGFloat in
            let time = phase + ((Double(i) + 0.5) / Double(taps) - 0.5) * shutter
            return position(time) * w
        }
        let lo = offsets[0]
        let hi = offsets[taps - 1]
        func translated(_ src: CIImage) -> CIImage {
            src.transformed(by: .init(translationX: -centre, y: 0)).cropped(to: bounds)
        }
        guard hi - lo > 1 else { return translated(strip) }
        let radius = (hi - lo) / (2 * Double(taps - 1))
        func horizontalFilter(_ radius: Double) -> CIImage {
            strip.clampedToExtent().applyingFilter(
                "CIMotionBlur",
                parameters: [
                    kCIInputRadiusKey: radius, kCIInputAngleKey: 0.0,
                ])
        }
        // Fill sub-sample gaps on high resolution exports to avoid repeated
        // high-contrast edges. No vertical blur or channel clipping.
        let input = radius > 0.65 ? horizontalFilter(radius) : strip.clampedToExtent()
        var arguments: [Any] = [input]
        for i in stride(from: 0, to: taps, by: 4) {
            arguments.append(CIVector(x: offsets[i], y: offsets[i + 1], z: offsets[i + 2], w: offsets[i + 3]))
        }
        return exposureKernel?.apply(
            extent: bounds,
            roiCallback: { _, rect in
                CGRect(x: rect.minX + lo, y: rect.minY, width: rect.width + hi - lo, height: rect.height).insetBy(
                    dx: -2, dy: -1)
            }, arguments: arguments) ?? translated(horizontalFilter((hi - lo) / 2))
    }
}
