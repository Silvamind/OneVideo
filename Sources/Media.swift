import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Metal
import UniformTypeIdentifiers

enum Media {
    struct ImageInput {
        let image: CIImage
        let hdr: Bool
        let label: String
        var note: String? = nil
    }

    static func openPhoto(_ url: URL) throws -> ImageInput {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let base = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .expandToHDR: false])
        else {
            throw MediaError("無法讀取相片")
        }
        let i = CGImageSourceGetPrimaryImageIndex(source)
        let profile = base.colorSpace?.name as String? ?? ""
        let gamut =
            profile.contains("P3") ? "P3" : (profile.contains("709") ? "709" : (profile.contains("sRGB") ? "sRGB" : ""))
        let iso = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, i, kCGImageAuxiliaryDataTypeISOGainMap) != nil
        let apple =
            !iso && CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, i, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
        let expanded = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .expandToHDR: true])
        if let image = expanded, image.contentHeadroom > 1 || image.colorSpace?.isHDR() == true {
            let kind = iso ? "ISO Gain Map" : (apple ? "Apple Gain Map" : "HDR")
            return ImageInput(
                image: image, hdr: true, label: [gamut, kind].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        if iso || apple {
            // Older Apple maps may not carry contentHeadroom. Request the actual map before giving up.
            if let raw = CIImage(contentsOf: url, options: [.expandToHDR: false]),
                let map = CIImage(contentsOf: url, options: [.auxiliaryHDRGainMap: true])
            {
                let orientation = (raw.properties[kCGImagePropertyOrientation as String] as? NSNumber)?.int32Value ?? 1
                let restored = raw.applyingGainMap(map).oriented(forExifOrientation: orientation)
                return ImageInput(image: restored, hdr: true, label: iso ? "ISO Gain Map" : "Apple Gain Map")
            }
            return ImageInput(image: base, hdr: false, label: "SDR", note: "未能還原 Gain Map，將使用 SDR 底圖")
        }
        if CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
            let data = try? Data(contentsOf: url, options: .mappedIfSafe), JPEGGainMap.present(in: data)
        {
            if let restored = JPEGGainMap.restore(data) {
                return ImageInput(image: restored, hdr: true, label: "Ultra HDR")
            }
            return ImageInput(image: base, hdr: false, label: "SDR", note: "無法解讀這個 JPEG 的增益圖，將使用 SDR 底圖")
        }
        return ImageInput(image: base, hdr: false, label: gamut.isEmpty ? "SDR" : "\(gamut) · SDR")
    }

    static func inspect(_ url: URL, photoSeconds: Double = 2) throws -> Clip {
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else { throw MediaError("無法存取檔案") }
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetType(src) != nil,
            CGImageSourceGetCount(src) > 0
        {
            let photo = try openPhoto(url)
            let size = photo.image.extent.size
            guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else {
                throw MediaError("相片尺寸無效")
            }
            return Clip(
                url: url, size: size, transform: .identity, sourceDuration: nil, hasAudio: false,
                color: photo.label, hdr: photo.hdr, note: photo.note, end: photoSeconds)
        }
        let asset = AVURLAsset(url: url)
        guard let video = asset.tracks(withMediaType: .video).first, asset.isReadable, !asset.hasProtectedContent else {
            throw MediaError("macOS 無法讀取這個媒體格式")
        }
        let length = asset.duration.seconds
        let size = CGRect(origin: .zero, size: video.naturalSize).applying(video.preferredTransform).standardized.size
        guard length.isFinite, length > 0, min(size.width, size.height) > 0 else { throw MediaError("找不到正確的影片尺寸或時長") }
        let info = extensions(video)
        let tf = info[kCMFormatDescriptionExtension_TransferFunction] as? String ?? ""
        let isHDR = video.hasMediaCharacteristic(.containsHDRVideo) || tf.contains("HLG") || tf.contains("2084")
        let dv = dolby84(info)
        let label =
            dv
            ? "Dolby Vision 8.4"
            : (tf.contains("HLG") ? "HDR · HLG" : (tf.contains("2084") ? "HDR · PQ" : (isHDR ? "HDR" : "SDR")))
        return Clip(
            url: url, size: size, transform: video.preferredTransform, sourceDuration: length,
            hasAudio: !asset.tracks(withMediaType: .audio).isEmpty, color: label, hdr: isHDR || dv, end: length)
    }

    static func extensions(_ video: AVAssetTrack) -> NSDictionary {
        guard let first = video.formatDescriptions.first,
            let values = CMFormatDescriptionGetExtensions(first as! CMFormatDescription)
        else { return [:] }
        return values as NSDictionary
    }
    static func dolby84(_ info: NSDictionary) -> Bool {
        guard let atoms = info[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [String: Any],
            let d = (atoms["dvvC"] ?? atoms["dvcC"]) as? Data, d.count >= 5
        else { return false }
        return d[2] >> 1 == 8 && d[4] >> 4 == 4
    }

    static func thumbnail(_ clip: Clip) -> CGImage? {
        if clip.photo, let src = CGImageSourceCreateWithURL(clip.url as CFURL, nil) {
            let settings: [String: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways as String: true,
                kCGImageSourceCreateThumbnailWithTransform as String: true,
                kCGImageSourceThumbnailMaxPixelSize as String: 280,
            ]
            return CGImageSourceCreateThumbnailAtIndex(
                src, CGImageSourceGetPrimaryImageIndex(src), settings as CFDictionary)
        }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: clip.url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 280, height: 280)
        return try? gen.copyCGImage(at: CMTime(seconds: clip.start, preferredTimescale: 60000), actualTime: nil)
    }
}

// XMP-only Ultra HDR v1 JPEGs with a scalar gain map. ISO and Apple maps take the native path.
private enum JPEGGainMap {
    static let marker = Data("http://ns.adobe.com/hdr-gain-map/1.0/".utf8)
    static func present(in data: Data) -> Bool { data.range(of: marker) != nil }
    static let apply = CIColorKernel(
        source: """
            kernel vec4 gain(__sample s, __sample m, vec4 param, float off) {
                float g = mix(param.x, param.y, pow(clamp(m.r, 0.0, 1.0), param.z));
                return vec4((s.rgb + vec3(param.w)) * exp2(g) - vec3(off), s.a);
            }
            """)
    static func restore(_ data: Data) -> CIImage? {
        guard let tag = data.range(of: marker, options: .backwards),
            let start = data.range(of: Data([255, 216, 255]), options: .backwards, in: 0..<tag.lowerBound)?.lowerBound,
            start > 0,
            let base = CIImage(data: data, options: [.expandToHDR: false]),
            let map = CIImage(data: data.subdata(in: start..<data.count), options: [.colorSpace: NSNull()]),
            min(map.extent.width, map.extent.height) > 0
        else { return nil }
        let xmp = String(decoding: data[tag.lowerBound..<min(data.count, tag.upperBound + 16384)], as: UTF8.self)
        guard !xmp.contains("BaseRenditionIsHDR=\"True\"") else { return nil }
        func value(_ name: String, _ fallback: Double) -> Double {
            guard let r = xmp.range(of: name + "=\""), let end = xmp[r.upperBound...].firstIndex(of: "\""),
                let n = Double(xmp[r.upperBound..<end]), n.isFinite
            else { return fallback }
            return n
        }
        let high = value("GainMapMax", 0)
        let low = value("GainMapMin", 0)
        let gamma = value("Gamma", 1)
        guard high > 0, high <= 16, low >= -16, low <= high, gamma > 0 else { return nil }
        let full = map.transformed(
            by: CGAffineTransform(
                scaleX: base.extent.width / map.extent.width, y: base.extent.height / map.extent.height))
        let settings = CIVector(x: low, y: high, z: 1 / gamma, w: value("OffsetSDR", 1 / 64))
        let orient = (base.properties[kCGImagePropertyOrientation as String] as? NSNumber)?.int32Value ?? 1
        return apply?.apply(extent: base.extent, arguments: [base, full, settings, value("OffsetHDR", 1 / 64)])?
            .oriented(forExifOrientation: orient)
    }
}

enum Pixels {
    static let device = MTLCreateSystemDefaultDevice()
    static let working = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
    static let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG)!
    static let rec709 = CGColorSpace(name: CGColorSpace.itur_709)!
    static let context: CIContext = {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: working, .workingFormat: CIFormat.RGBAh.rawValue,
            .cacheIntermediates: false,
        ]
        if let device { return CIContext(mtlDevice: device, options: options) }
        return CIContext(options: options)
    }()
    static func oriented(_ image: CIImage, transform: CGAffineTransform) -> CIImage {
        guard !transform.isIdentity else { return image }
        let flip = CGAffineTransform(scaleX: 1, y: -1)
        let out = image.transformed(by: flip.concatenating(transform).concatenating(flip))
        return out.transformed(by: CGAffineTransform(translationX: -out.extent.minX, y: -out.extent.minY))
    }
    static func compose(_ image: CIImage, clip: Clip, size: CGSize, hdr: Bool) -> CIImage {
        let rect = CGRect(origin: .zero, size: size)
        let area = clip.framing.frame(image.extent.size, in: size)
        let factor = area.width / image.extent.width
        let matrix = CGAffineTransform(
            a: factor, b: 0, c: 0, d: factor, tx: area.minX - image.extent.minX * factor,
            ty: size.height - area.maxY - image.extent.minY * factor)
        var result = image.transformed(by: matrix)
        if clip.hdr {
            let known = image.contentHeadroom
            let source: Float = known > 1 ? known : (clip.color.contains("PQ") ? 10 : 4.93)
            let target: Float = hdr ? 4.93 : 1
            if source > target {
                let filter = CIFilter.toneMapHeadroom()
                filter.inputImage = result
                filter.sourceHeadroom = source
                filter.targetHeadroom = target
                result = filter.outputImage ?? result
            }
        }
        return result.composited(over: CIImage(color: .black).cropped(to: rect)).cropped(to: rect)
    }
    static func transition(_ image: CIImage, from: CIImage?, style: Transition, progress: Double, frameStep: Double)
        -> CIImage
    {
        guard let from, style != .cut, progress < 1 else { return image }
        if style == .glide {
            return SlideMotion.compose(outgoing: from, incoming: image, progress: progress, step: frameStep)
        }
        let t = progress * progress * (3 - 2 * progress)
        if style == .push {
            let w = image.extent.width
            // Round a single shared edge to a physical pixel to avoid a dark seam.
            let dx = (w * t).rounded()
            let outgoing = from.cropped(to: image.extent).transformed(by: .init(translationX: -dx, y: 0))
            let incoming = image.transformed(by: .init(translationX: w - dx, y: 0))
            return incoming.composited(over: outgoing).cropped(to: image.extent)
        }
        return from.applyingFilter(
            "CIDissolveTransition", parameters: [kCIInputTargetImageKey: image, kCIInputTimeKey: t]
        ).cropped(to: image.extent)
    }
}
