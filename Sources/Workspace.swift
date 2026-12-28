import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct Workspace: View {
    @ObservedObject var model: Editor
    @ViewState private var hover = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if model.items.isEmpty {
                        landing
                    } else {
                        CanvasArea(model: model, player: model.preview)
                        Transport(model: model, player: model.preview)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                Inspector(model: model).frame(width: 284)
            }
            Divider()
            Filmstrip(model: model)
        }
        .frame(minWidth: 890, minHeight: 660)
        .background(Color.baseQA)
        .disabled(model.busy)
        .overlay {
            if hover {
                RoundedRectangle(cornerRadius: 16).strokeBorder(Color.accentQA, lineWidth: 3).allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $hover, perform: model.drop)
        .overlay { if model.busy { busyView } }
        .onChange(of: model.librarySelection) { _, list in model.addLibrary(list) }
        .alert("OneVideo", isPresented: Binding(get: { model.message != nil }, set: { _ in model.message = nil })) {
            Button("知道了") { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
        .confirmationDialog("清空時間軸？原始檔案會保留。", isPresented: $model.showClear, titleVisibility: .visible) {
            Button("清空時間軸", role: .destructive) { model.clear() }
        }
        .preferredColorScheme(.dark)
        .tint(Color.accentQA)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Brand().frame(width: 25, height: 25)
            Text("OneVideo").font(.system(size: 17, weight: .bold, design: .rounded))
            Spacer()
            if let url = model.result {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Label("已匯出，顯示檔案", systemImage: "checkmark.circle.fill").lineLimit(1)
                }.buttonStyle(.plain).foregroundStyle(Color.mintQA).padding(.trailing, 6)
            }
            Button {
                model.choose()
            } label: {
                Label("加入檔案", systemImage: "plus")
            }
            .buttonStyle(ToolButton()).keyboardShortcut("o")
            library
            Divider().frame(height: 18).padding(.horizontal, 4)
            Button {
                model.save()
            } label: {
                Label("匯出影片", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(ToolButton(prominent: true)).disabled(model.items.isEmpty).opacity(
                model.items.isEmpty ? 0.45 : 1
            )
            .keyboardShortcut("e")
        }.padding(.horizontal, 20).frame(height: 62).background(Color.panelQA)
    }
    private var library: some View {
        PhotosPicker(
            selection: $model.librarySelection, maxSelectionCount: nil, selectionBehavior: .ordered,
            matching: .any(of: [.images, .videos]), preferredItemEncoding: .current
        ) {
            Label("照片圖庫", systemImage: "photo.on.rectangle.angled")
        }.buttonStyle(ToolButton()).simultaneousGesture(TapGesture().onEnded { model.preview.pause() })
    }
    private var landing: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(
                    RadialGradient(
                        colors: [Color.accentQA.opacity(hover ? 0.19 : 0.08), Color.clear], center: .center,
                        startRadius: 0, endRadius: 350))
            RoundedRectangle(cornerRadius: 16).strokeBorder(
                hover ? Color.accentQA : Color.white.opacity(0.18),
                style: StrokeStyle(lineWidth: 1.3, dash: [6, 6]))
            VStack(spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(Color.mintQA.opacity(0.21))
                        .overlay(
                            Image(systemName: "mountain.2.fill").font(.system(size: 32)).foregroundStyle(Color.mintQA)
                        )
                        .frame(width: 78, height: 64).rotationEffect(.degrees(-15)).offset(x: -21, y: -8)
                    RoundedRectangle(cornerRadius: 12).fill(
                        LinearGradient(
                            colors: [Color(red: 0.69, green: 0.64, blue: 1), Color(red: 0.4, green: 0.31, blue: 0.93)],
                            startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .overlay(Image(systemName: "play.fill").font(.system(size: 26)).foregroundStyle(.white))
                    .frame(width: 76, height: 58).rotationEffect(.degrees(9)).offset(x: 19, y: 7)
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 6)
                }.frame(height: 88).padding(.bottom, 20)
                Text("拖入相片和影片").font(.system(size: 23, weight: .semibold))
                Text("可混合加入多個檔案，搭配一首背景音樂").font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 8)
                Button {
                    model.choose()
                } label: {
                    Label("選擇檔案", systemImage: "folder").padding(.horizontal, 6)
                }
                .buttonStyle(ToolButton(prominent: true)).padding(.top, 24)
                Text("HEIC   ·   JPEG + Gain Map   ·   MOV   ·   MP4").foregroundStyle(.tertiary).font(.caption)
                    .padding(.top, 20)
            }
        }.padding(24)
    }

    private var progressTitle: String {
        if model.loading { return "正在讀取素材" }
        if model.settings.activeMusic != nil {
            if model.progress < 0.08 { return "正在分析 BGM 響度" }
            if model.progress >= 0.94 { return "正在量測成片響度" }
        }
        return model.progress >= 1 ? "正在驗證影片" : "正在匯出影片"
    }
    private var busyView: some View {
        ZStack {
            Color.black.opacity(0.46).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(progressTitle).font(.headline)
                    Spacer()
                    Text(model.loading ? model.loadCount : "\(Int(model.progress*100))%").monospacedDigit()
                }
                if model.loading {
                    ProgressView().progressViewStyle(.linear)
                } else {
                    ProgressView(value: model.progress).progressViewStyle(.linear)
                    Text(
                        "\(model.timeline.label)  ·  \(model.timeline.size.pixels)  ·  \(model.timeline.fps) fps  ·  \(clockText(model.timeline.duration))"
                    )
                    .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("取消") { if model.loading { model.cancelLoad() } else { model.cancelExport() } }
                        .keyboardShortcut(.cancelAction)
                }
            }.padding(24).frame(width: 350).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        }
    }
}

struct Brand: View {
    var body: some View {
        GeometryReader { g in
            ZStack {
                RoundedRectangle(cornerRadius: g.size.width * 0.28)
                    .fill(
                        LinearGradient(
                            colors: [Color.mintQA, Color.accentQA, Color(red: 0.46, green: 0.33, blue: 0.95)],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "play.fill").font(.system(size: g.size.width * 0.49, weight: .bold))
                    .foregroundStyle(.white).offset(x: g.size.width * 0.04)
            }
        }
    }
}

struct CanvasArea: View {
    @ObservedObject var model: Editor
    @ObservedObject var player: PreviewPlayer
    @ViewState private var pan: CGPoint?
    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Text("預覽").font(.headline)
                if let item = model.active {
                    Text(item.title).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer()
                if model.timeline.hdr && !player.supportsEDR {
                    Text("SDR 螢幕預覽").font(.caption).foregroundStyle(.secondary).help("目前的螢幕亮度僅支援 SDR 預覽，匯出保留 HDR")
                } else if model.timeline.hdr {
                    Button {
                        model.compareSDR.toggle()
                    } label: {
                        Text(model.compareSDR ? "SDR 預覽" : "HDR 預覽")
                            .font(.system(size: 11, weight: .semibold)).padding(.horizontal, 9).padding(.vertical, 5)
                            .foregroundStyle(model.compareSDR ? .white : Color.mintQA)
                            .background(.white.opacity(0.07), in: Capsule())
                    }.buttonStyle(.plain).help("切換 HDR / SDR 預覽，不影響輸出")
                }
            }.frame(height: 25)
            GeometryReader { g in
                let size = model.timeline.size
                let scale = min(g.size.width / size.width, g.size.height / size.height)
                let canvas = CGSize(width: size.width * scale, height: size.height * scale)
                if let clip = model.active {
                    ZStack {
                        Color.black
                        if player.frame != nil || player.previous != nil {
                            Monitor(
                                clip: clip, hdr: model.timeline.hdr && !model.compareSDR,
                                transition: model.settings.transition, preview: player)
                        } else if let fault = player.fault {
                            Text(fault).foregroundStyle(.secondary).padding()
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }.frame(width: canvas.width, height: canvas.height)
                        .clipped().overlay(Rectangle().strokeBorder(.white.opacity(0.09)))
                        .shadow(color: .black.opacity(0.28), radius: 12, y: 3)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture().onChanged { v in
                                if pan == nil { pan = CGPoint(x: clip.x, y: clip.y) }
                                let area = clip.framing.frame(clip.size, in: canvas)
                                let dx = area.width - canvas.width
                                let dy = area.height - canvas.height
                                model.change { item in
                                    if dx > 0.1 {
                                        item.x = ((pan?.x ?? 0) + v.translation.width * 2 / dx).clamped(-1, 1)
                                    }
                                    if dy > 0.1 {
                                        item.y = ((pan?.y ?? 0) + v.translation.height * 2 / dy).clamped(-1, 1)
                                    }
                                }
                            }.onEnded { _ in pan = nil }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }.padding(.horizontal, 20).padding(.top, 14)
    }
}

struct Transport: View {
    @ObservedObject var model: Editor
    @ObservedObject var player: PreviewPlayer
    var body: some View {
        let index = model.index ?? 0
        let plan = model.timeline
        let elapsed =
            Double(plan.parts.indices.contains(index) ? plan.parts[index].first : 0) / Double(plan.fps) + player.elapsed
        HStack(spacing: 12) {
            Button {
                model.go(-1)
            } label: {
                Image(systemName: "backward.end.fill")
            }.disabled(index == 0)
            Button {
                model.togglePlay()
            } label: {
                Image(systemName: player.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(Color.baseQA)
                    .frame(width: 34, height: 34).background(.white, in: Circle())
            }.keyboardShortcut(.space, modifiers: [])
            Button {
                model.go(1)
            } label: {
                Image(systemName: "forward.end.fill")
            }.disabled(index >= model.items.count - 1)
            Text(clockText(min(elapsed, plan.duration))).foregroundStyle(.primary)
            Slider(
                value: Binding(
                    get: { min(elapsed, plan.duration) },
                    set: { time in
                        player.pause()
                        model.seekProject(time)
                    }),
                in: 0...max(plan.duration, 0.01)
            ).controlSize(.small)
            Text(clockText(plan.duration)).foregroundStyle(.secondary)
        }.buttonStyle(.plain).font(.system(size: 12, design: .rounded).monospacedDigit()).padding(.horizontal, 20)
            .frame(height: 62)
    }
}
