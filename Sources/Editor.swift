import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryFile: Transferable {
    let url: URL
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
        "OneVideo-\(UUID().uuidString)", isDirectory: true)
    private static func own(_ file: ReceivedTransferredFile) throws -> Self {
        let parent = folder.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let url = parent.appendingPathComponent(file.file.lastPathComponent)
        try FileManager.default.copyItem(at: file.file, to: url)
        return Self(url: url)
    }
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { try own($0) }
        FileRepresentation(importedContentType: .movie) { try own($0) }
    }
}

@MainActor final class Editor: ObservableObject {
    @Published var items: [Clip] = [] { didSet { rebuild() } }
    @Published var settings = Options() {
        didSet {
            rebuild()
            preview.setLevels(settings)
            if settings.fps != oldValue.fps || settings.transition != oldValue.transition, let i = index {
                preview.updateTiming(fps: timeline.fps, transitionFrames: slideFrames(at: i))
            }
        }
    }
    @Published var selected: UUID?
    // Monitor volume is local to the editor. It never enters a render plan.
    @Published var previewMusicLevel = 0.35 {
        didSet { preview.musicVolume = Float(previewMusicLevel) }
    }
    @Published private(set) var measuredLUFS: Double?
    @Published var photoSeconds = 2.0
    @Published var loading = false
    @Published var loadCount = ""
    @Published var exporting = false
    @Published var progress = 0.0
    @Published var result: URL?
    @Published var message: String?
    @Published var showSettings = false
    @Published var compareSDR = false
    @Published var showClear = false
    @Published var librarySelection: [PhotosPickerItem] = []
    private var job: ExportJob?
    var afterExport: (() -> Void)?
    private var queuedURLs: [URL] = []
    private var loadTask: Task<Void, Never>?
    private(set) var timeline = Timeline([], Options())
    let preview = PreviewPlayer()
    var index: Int? { items.firstIndex(where: { $0.id == selected }) }
    var active: Clip? { index.map { items[$0] } }
    var busy: Bool { loading || exporting }
    init() {
        preview.projectStart = { [weak self] in
            guard let self, let index = self.index else { return 0 }
            return Double(self.timeline.parts[index].first) / Double(self.timeline.fps)
        }
        preview.advance = { [weak self] in
            guard let self, let i = self.index, i + 1 < self.items.count else { return false }
            self.select(self.items[i + 1].id, play: true)
            return true
        }
    }
    private func rebuild() {
        timeline = Timeline(items, settings)
        if result != nil { result = nil }
        if measuredLUFS != nil { measuredLUFS = nil }
    }
    private func slideFrames(at i: Int) -> Int {
        settings.transition.frames(clipFrames: timeline.parts[i].count, fps: timeline.fps)
    }
    func select(_ id: UUID, play: Bool = false, start: Double = 0, animate: Bool = true) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let switching = animate && selected != nil && selected != id
        selected = id
        let steps = switching ? slideFrames(at: i) : 0
        preview.load(items[i], play: play, offset: start, transitionFrames: steps, fps: timeline.fps)
        preview.prefetch(items.indices.contains(i + 1) ? items[i + 1] : nil)
    }
    func go(_ step: Int) {
        guard let i = index, items.indices.contains(i + step) else { return }
        select(items[i + step].id)
    }
    func togglePlay() {
        guard !busy, let i = index else { return }
        if preview.playing {
            preview.pause()
        } else if preview.ended && i == items.count - 1 {
            select(items[0].id, play: true)
        } else {
            preview.play()
        }
    }
    func seekProject(_ seconds: Double) {
        guard
            let i = timeline.parts.firstIndex(where: { Double($0.limit) / Double(timeline.fps) > seconds })
                ?? timeline.parts.indices.last
        else { return }
        let part = timeline.parts[i]
        let local = max(0, seconds - Double(part.first) / Double(timeline.fps))
        let length = timeline.transitionLength(part)
        if selected == part.clip.id {
            preview.seek(local, keepTransition: local < length)
        } else {
            select(part.clip.id, start: local, animate: false)
        }
        if i > 0 && local < length {
            preview.scrubTransition(from: timeline.parts[i - 1].clip, length: length, fps: timeline.fps)
        }
    }
    func change(_ update: (inout Clip) -> Void) {
        guard let i = index, !busy else { return }
        var item = items[i]
        update(&item)
        items[i] = item
        preview.update(item)
    }
    func setAll(_ value: Double) {
        let value = value.clamped(0.1, 86400)
        photoSeconds = value
        items = items.map {
            var c = $0
            if c.photo { c.end = value }
            return c
        }
        if let active { preview.update(active) }
    }
    func remove(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), !busy else { return }
        let item = items.remove(at: i)
        if id == selected {
            if items.isEmpty {
                selected = nil
                preview.reset()
            } else {
                select(items[min(i, items.count - 1)].id)
            }
        }
        discard(item)
    }
    private func discard(_ clip: Clip) {
        let directory = clip.url.deletingLastPathComponent()
        if directory.deletingLastPathComponent().standardizedFileURL.path == LibraryFile.folder.path {
            try? FileManager.default.removeItem(at: directory)
        }
    }
    func clear() {
        preview.reset()
        removeMusic()
        items.forEach(discard)
        items = []
        selected = nil
        showSettings = false
    }
    func move(_ id: UUID, to target: Int) {
        guard let old = items.firstIndex(where: { $0.id == id }), items.indices.contains(target), target != old, !busy
        else { return }
        var all = items
        let moved = all.remove(at: old)
        all.insert(moved, at: target)
        items = all
    }
    func choose() {
        guard !busy else { return }
        preview.pause()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .movie, .video, .mpeg4Movie, .quickTimeMovie, .audio]
        panel.prompt = "加入"
        panel.begin { [weak self] response in if response == .OK { self?.add(panel.urls) } }
    }
    func chooseMusic() {
        guard !busy else { return }
        preview.pause()
        let panel = NSOpenPanel()
        panel.title = "選擇背景音樂"
        panel.allowedContentTypes = [.audio]
        panel.prompt = settings.music == nil ? "加入背景音樂" : "更換音樂"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.load(count: 1, audioOnly: true) { _ in url }
        }
    }
    func removeMusic() {
        preview.setMusic(nil)
        settings.music = nil
        settings.exportMusic = true
        settings.originalLevel = 1
    }
    func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if busy {
            queuedURLs.append(contentsOf: urls)
            return
        }
        load(count: urls.count) { i in urls[i] }
    }
    private func drainURLs() {
        let urls = queuedURLs
        queuedURLs = []
        add(urls)
    }
    func addLibrary(_ list: [PhotosPickerItem]) {
        guard !list.isEmpty, !busy else { return }
        librarySelection = []
        load(count: list.count) { i in
            guard let item = try await list[i].loadTransferable(type: LibraryFile.self) else {
                throw MediaError("無法從「照片」取得原檔")
            }
            return item.url
        }
    }
    func drop(_ providers: [NSItemProvider]) -> Bool {
        guard !busy, !providers.isEmpty else { return false }
        load(count: providers.count) { i in
            try await withCheckedThrowingContinuation { continuation in
                providers[i].loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    if let data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                        continuation.resume(returning: url)
                    } else {
                        continuation.resume(throwing: error ?? MediaError("拖入檔案無效"))
                    }
                }
            }
        }
        return true
    }
    func cancelLoad() {
        queuedURLs = []
        loadTask?.cancel()
    }
    private func load(count: Int, audioOnly: Bool = false, urlAt: @escaping (Int) async throws -> URL) {
        loading = true
        preview.pause()
        loadCount = "0 / \(count)"
        let duration = photoSeconds
        loadTask = Task {
            var clips = [Clip]()
            var track: Soundtrack?
            var issues = [String]()
            for i in 0..<count {
                if Task.isCancelled { break }
                loadCount = "\(i+1) / \(count)"
                var name = "第 \(i+1) 項"
                do {
                    let url = try await urlAt(i)
                    name = url.lastPathComponent
                    if audioOnly || UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true {
                        guard track == nil else { throw MediaError("每個專案可選一首背景音樂") }
                        track = try await Task.detached(priority: .userInitiated) { try Soundtrack.inspect(url) }.value
                        continue
                    }
                    let clip = try await Task.detached(priority: .userInitiated) {
                        try autoreleasepool { try Media.inspect(url, photoSeconds: duration) }
                    }.value
                    clips.append(clip)
                    if let note = clip.note { issues.append("\(name) · \(note)") }
                } catch { issues.append("\(name) · \(error.localizedDescription)") }
            }
            loading = false
            loadTask = nil
            defer { drainURLs() }
            if Task.isCancelled {
                clips.forEach(discard)
                return
            }
            let wasEmpty = items.isEmpty
            if let track {
                do {
                    let player = try AVAudioPlayer(contentsOf: track.url)
                    preview.setMusic(player)
                    settings.music = track
                } catch { issues.append("\(track.name) · 無法預覽這個音檔") }
            }
            items += clips
            if wasEmpty, let id = clips.first?.id { select(id) }
            if !issues.isEmpty {
                message = "\(issues.count) 個檔案需注意\n" + issues.prefix(6).joined(separator: "\n")
            }
        }
    }

    func save() {
        guard !busy, !items.isEmpty else { return }
        preview.pause()
        let plan = timeline
        let panel = NSSavePanel()
        panel.allowedContentTypes = plan.dolby ? [.quickTimeMovie] : [.mpeg4Movie]
        panel.canCreateDirectories = true
        let localDate = DateFormatter()
        localDate.locale = Locale(identifier: "en_US_POSIX")
        localDate.dateFormat = "yyyy-MM-dd-HHmmss"
        panel.nameFieldStringValue =
            "OneVideo-\(localDate.string(from: Date()))-\(plan.hdr ? "HDR":"SDR").\(plan.ext)"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.export(plan, to: url)
        }
    }
    func cancelExport() { job?.cancel() }
    private func export(_ plan: Timeline, to url: URL) {
        exporting = true
        progress = 0
        result = nil
        measuredLUFS = nil
        let execution = ExportJob { [weak self] value in
            DispatchQueue.main.async { self?.progress = value }
        }
        job = execution
        Task {
            do {
                measuredLUFS = try await Task.detached(priority: .userInitiated) {
                    try execution.run(plan: plan, to: url)
                }.value
                result = url
            } catch is CancellationError {} catch { message = error.localizedDescription }
            job = nil
            exporting = false
            if let afterExport {
                self.afterExport = nil
                afterExport()
                return
            }
            drainURLs()
        }
    }
}
