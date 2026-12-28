import AVFoundation
import CoreImage
import MetalKit
import SwiftUI

@MainActor final class PreviewPlayer: ObservableObject {
    @Published private(set) var frame: CIImage?
    @Published private(set) var previous: CIImage?
    @Published private(set) var playing = false
    @Published private(set) var elapsed = 0.0
    @Published private(set) var ended = false
    @Published private(set) var fault: String?
    @Published var supportsEDR = true
    private(set) var item: Clip?
    private(set) var priorClip: Clip?
    private var player: AVPlayer?
    private var output: AVPlayerItemVideoOutput?
    private var timer: Timer?
    weak var monitor: NSView?
    private var displayLink: CADisplayLink?
    private var outputFPS = 30
    private var epoch = 0.0
    private var loadID = UUID()
    private var seekID = 0
    private var seeking = false
    private var waiting = 0
    @Published private(set) var transitionProgress = 1.0
    private var transitionStart: Double?
    private var transitionLength = 0.0
    var transitionFrameStep: Double {
        guard transitionLength > 0 else { return 0 }
        let outputInterval = 1 / Double(outputFPS)
        if let link = displayLink, playing || manualTransition {
            let interval = link.targetTimestamp - link.timestamp
            if interval > 0 { return min(interval, outputInterval) / transitionLength }
        }
        return outputInterval / transitionLength
    }
    private var manualTransition = false
    private var originalLevel: Float = 1
    private var music: AVAudioPlayer?
    var musicVolume: Float = 0.35 {
        didSet { music?.volume = musicVolume }
    }
    private var prefetchedID: UUID?
    private var prefetched: Task<CIImage, Error>?
    private var decoding: Task<CIImage, Error>?
    private var outgoingTask: Task<CIImage, Error>?
    var projectStart: (() -> Double)?
    private var task: Task<Void, Never>?
    var advance: (() -> Bool)?

    func setMusic(_ sound: AVAudioPlayer?) {
        music?.stop()
        music = sound
        sound?.volume = musicVolume
        sound?.prepareToPlay()
    }

    func setLevels(_ options: Options) {
        originalLevel = Float(options.originalLevel)
        player?.volume = originalLevel
        let loops = options.loopMusic ? -1 : 0
        if let music, music.numberOfLoops != loops {
            music.numberOfLoops = loops
            if playing { syncMusic() }
        }
    }

    private func syncMusic() {
        guard let music, music.duration > 0 else { return }
        let position = (projectStart?() ?? 0) + elapsed
        if music.numberOfLoops == 0 && position >= music.duration {
            music.pause()
            return
        }
        let target = position.truncatingRemainder(dividingBy: music.duration)
        let delta = abs(music.currentTime - target)
        if !music.isPlaying || min(delta, music.duration - delta) > 0.09 { music.currentTime = target }
        if !music.isPlaying { music.play() }
    }

    private func finishTransition() {
        outgoingTask?.cancel()
        outgoingTask = nil
        previous = nil
        priorClip = nil
        transitionStart = nil
        transitionProgress = 1
    }

    func reset(continuous: Bool = false) {
        pause(keepMusic: continuous)
        finishTransition()
        decoding?.cancel()
        decoding = nil
        prefetched?.cancel()
        prefetched = nil
        prefetchedID = nil
        task?.cancel()
        loadID = UUID()
        player = nil
        output = nil
        item = nil
        frame = nil
        elapsed = 0
        ended = false
        seeking = false
        fault = nil
        waiting = 0
    }

    private nonisolated static func photoTask(_ clip: Clip) -> Task<CIImage, Error> {
        Task.detached(priority: .userInitiated) {
            try autoreleasepool { () throws -> CIImage in
                try Task.checkCancellation()
                let raw = try Media.openPhoto(clip.url).image
                try Task.checkCancellation()
                let scale = min(1, 1920 / max(raw.extent.width, raw.extent.height))
                let small = raw.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                guard
                    let cg = Pixels.context.createCGImage(
                        small, from: small.extent.integral, format: .RGBAh,
                        colorSpace: Pixels.working, deferred: false)
                else {
                    throw MediaError("無法產生預覽")
                }
                let options: [CIImageOption: Any] =
                    raw.contentHeadroom > 1 ? [.contentHeadroom: raw.contentHeadroom] : [:]
                return CIImage(cgImage: cg, options: options)
            }
        }
    }

    func prefetch(_ clip: Clip?) {
        prefetched?.cancel()
        prefetchedID = nil
        prefetched = nil
        guard let clip, clip.photo else { return }
        prefetchedID = clip.id
        prefetched = Self.photoTask(clip)
    }

    func updateTiming(fps: Int, transitionFrames: Int) {
        outputFPS = fps
        transitionLength = Double(transitionFrames) / Double(fps)
        guard priorClip != nil else { return }
        if transitionFrames == 0 {
            finishTransition()
        } else if !manualTransition {
            transitionProgress = min(1, elapsed / transitionLength)
            if transitionProgress == 1 { finishTransition() }
        }
    }
    func load(_ clip: Clip, play auto: Bool, offset: Double, transitionFrames: Int, fps: Int) {
        let oldFrame = frame ?? previous
        let oldItem = frame == nil ? priorClip : item
        let cached = prefetchedID == clip.id ? prefetched : nil
        if cached != nil { prefetched = nil }
        reset(continuous: playing && auto)
        updateTiming(fps: fps, transitionFrames: transitionFrames)
        manualTransition = !auto
        if transitionLength > 0, let oldFrame {
            previous = oldFrame
            priorClip = oldItem
            transitionProgress = 0
        }
        item = clip
        elapsed = offset.clamped(0, max(0, clip.duration - 0.001))
        let token = loadID
        if clip.photo {
            playing = auto
            let worker = cached ?? Self.photoTask(clip)
            decoding = worker
            task = Task {
                do {
                    let photo = try await worker.value
                    guard token == loadID else { return }
                    frame = photo
                    decoding = nil
                    if playing { play() } else if manualTransition && previous != nil { schedule() }
                } catch {
                    if token == loadID {
                        pause()
                        finishTransition()
                        fault = error.localizedDescription
                    }
                }
            }
        } else {
            let source = AVPlayerItem(url: clip.url)
            let fmt =
                clip.hdr
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let video = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: fmt,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            source.add(video)
            source.forwardPlaybackEndTime = clip.range.end
            output = video
            player = AVPlayer(playerItem: source)
            player?.volume = originalLevel
            player?.isMuted = clip.muted
            seek(elapsed, keepTransition: true)
            if auto { play() }
        }
    }
    func update(_ clip: Clip) {
        let old = item
        item = clip
        player?.isMuted = clip.muted
        if old?.start != clip.start || old?.end != clip.end {
            player?.currentItem?.forwardPlaybackEndTime = clip.range.end
            pause()
            seek(old?.start != clip.start || clip.photo ? 0 : max(0, clip.duration - 0.05))
        }
    }
    @objc private func refresh(_ sender: CADisplayLink) { tick() }
    private func unschedule() {
        displayLink?.invalidate()
        displayLink = nil
        timer?.invalidate()
        timer = nil
    }
    private func schedule() {
        guard timer == nil && displayLink == nil else { return }
        if let screen = monitor?.window?.screen {
            let link = screen.displayLink(target: self, selector: #selector(refresh(_:)))
            displayLink = link
            link.add(to: .main, forMode: .common)
            return
        }
        // CLI tests and initial video seeks can run before there is a window.
        let t = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }
    func play() {
        guard item != nil else { return }
        if ended { seek(0) }
        playing = true
        if item?.photo == true && frame == nil { return }
        epoch = CACurrentMediaTime() - elapsed
        if !seeking {
            player?.play()
            syncMusic()
        }
        schedule()
    }
    func pause(keepMusic: Bool = false) {
        if !keepMusic { music?.pause() }
        if manualTransition { finishTransition() }
        playing = false
        player?.pause()
        unschedule()
    }
    // While scrubbing, hold the outgoing frame and let the timeline control the slide.
    func scrubTransition(from clip: Clip, length: Double, fps: Int) {
        let reuse = !manualTransition && priorClip?.id == clip.id && priorClip?.end == clip.end
        if !reuse { finishTransition() }
        manualTransition = false
        transitionLength = length
        outputFPS = fps
        transitionProgress = min(1, elapsed / length)
        priorClip = clip
        if reuse { return }
        let worker: Task<CIImage, Error>
        if clip.photo {
            worker = Self.photoTask(clip)
        } else {
            worker = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                var tail = clip
                tail.start = max(clip.start, clip.end - 0.5)
                return try VideoReader(tail).frame(at: max(0, tail.duration - 1 / Double(fps)))
            }
        }
        outgoingTask = worker
        Task {
            let image = try? await worker.value
            guard !worker.isCancelled, priorClip?.id == clip.id else { return }
            previous = image
            outgoingTask = nil
            if image == nil { finishTransition() }
        }
    }
    func seek(_ time: Double, keepTransition: Bool = false) {
        guard let item else { return }
        ended = false
        if !keepTransition { finishTransition() }
        elapsed = time.clamped(0, max(0, item.duration - 0.001))
        epoch = CACurrentMediaTime() - elapsed
        guard let player else {
            if playing { syncMusic() }
            return
        }
        seeking = true
        seekID += 1
        let id = seekID
        let token = loadID
        player.seek(
            to: CMTime(seconds: item.start + elapsed, preferredTimescale: 60000), toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, self.loadID == token, self.seekID == id else { return }
                self.seeking = false
                self.waiting = 0
                self.schedule()
                if self.playing {
                    self.player?.play()
                    self.syncMusic()
                }
            }
        }
    }
    private func tick() {
        guard let item, !seeking else { return }
        if let player, let output {
            if let error = player.currentItem?.error {
                fault = error.localizedDescription
                pause()
                finishTransition()
                return
            }
            let time = player.currentTime()
            if time.isNumeric {
                if playing { elapsed = max(0, time.seconds - item.start) }
                if output.hasNewPixelBuffer(forItemTime: time),
                    let px = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
                {
                    frame = Pixels.oriented(CIImage(cvPixelBuffer: px), transform: item.transform)
                    fault = nil
                    waiting = 0
                } else if frame == nil || (!playing && previous == nil) {
                    waiting += 1
                    if waiting > 120 {
                        pause()
                        finishTransition()
                        if frame == nil { fault = "無法產生影片預覽" }
                        return
                    }
                    if !playing { return }
                }
            }
        } else if playing {
            elapsed = CACurrentMediaTime() - epoch
        }
        if previous != nil && frame != nil {
            let now = CACurrentMediaTime()
            if transitionStart == nil { transitionStart = now }
            let age = manualTransition ? now - (transitionStart ?? now) : elapsed
            transitionProgress = min(1, age / transitionLength)
            if transitionProgress >= 1 { finishTransition() }
        }
        if !playing && (!manualTransition || previous == nil) && frame != nil {
            unschedule()
        }
        if playing && elapsed >= item.duration - min(0.005, 0.5 / Double(outputFPS)) {
            if advance?() != true {
                pause()
                elapsed = item.duration
                ended = true
            }
        }
    }
}

// A display-only transform follows the current screen. Export always uses the original pixels.
final class MonitorView: MTKView {
    private let commands = Pixels.device?.makeCommandQueue()
    private let display = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    var image: CIImage?
    var clip: Clip?
    var hdr = false
    var prior: CIImage?
    var priorClip: Clip?
    var style = Transition.cut
    var mix = 1.0
    var frameStep = 0.0
    var onEDRChange: ((Bool) -> Void)?
    private var supportsEDR: Bool?

    init() {
        super.init(frame: .zero, device: Pixels.device)
        framebufferOnly = false
        colorPixelFormat = .rgba16Float
        colorspace = display
        (layer as? CAMetalLayer)?.wantsExtendedDynamicRangeContent = true
        isPaused = true
        enableSetNeedsDisplay = true
    }
    required init(coder: NSCoder) { fatalError() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        (layer as? CAMetalLayer)?.wantsExtendedDynamicRangeContent = true
        needsDisplay = true
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let clip, let image, let drawable = currentDrawable, let cmd = commands?.makeCommandBuffer() else {
            return
        }
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let screenEDR = (window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1) > 1
        if screenEDR != supportsEDR {
            supportsEDR = screenEDR
            onEDRChange?(screenEDR)
        }
        let useHDR = hdr && screenEDR
        var out = Pixels.compose(image, clip: clip, size: size, hdr: useHDR)
        if let prior, let priorClip, mix < 1 {
            let before = Pixels.compose(prior, clip: priorClip, size: size, hdr: useHDR)
            out = Pixels.transition(out, from: before, style: style, progress: mix, frameStep: frameStep)
        }
        Pixels.context.render(
            out, to: drawable.texture, commandBuffer: cmd, bounds: CGRect(origin: .zero, size: size),
            colorSpace: display)
        cmd.present(drawable)
        cmd.commit()
    }
}

struct Monitor: NSViewRepresentable {
    let clip: Clip
    let hdr: Bool
    let transition: Transition
    @ObservedObject var preview: PreviewPlayer
    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        preview.monitor = view
        view.onEDRChange = { [weak preview] enabled in
            DispatchQueue.main.async { preview?.supportsEDR = enabled }
        }
        return view
    }
    func updateNSView(_ view: MonitorView, context: Context) {
        let mix = preview.transitionProgress
        if view.image === preview.frame && view.clip?.id == clip.id && view.clip?.framing == clip.framing
            && view.hdr == hdr && view.prior === preview.previous && preview.previous == nil
        {
            return
        }
        view.image = preview.frame ?? preview.previous
        view.clip = preview.frame == nil ? preview.priorClip : clip
        view.hdr = hdr
        view.style = transition
        view.prior = preview.frame == nil ? nil : preview.previous
        view.priorClip = preview.priorClip
        view.mix = mix
        view.frameStep = preview.transitionFrameStep
        view.needsDisplay = true
    }
}
