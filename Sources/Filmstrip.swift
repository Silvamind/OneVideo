import SwiftUI
import UniformTypeIdentifiers

private actor ThumbnailLoader {
    static let shared = ThumbnailLoader()
    private let cache = NSCache<NSString, NSImage>()
    init() { cache.totalCostLimit = 48 * 1024 * 1024 }
    func load(_ clip: Clip) -> NSImage? {
        if Task.isCancelled { return nil }
        let id = "\(clip.id)-\(clip.start)" as NSString
        if let image = cache.object(forKey: id) { return image }
        guard let cg = autoreleasepool(invoking: { Media.thumbnail(clip) }) else { return nil }
        let result = NSImage(cgImage: cg, size: .zero)
        cache.setObject(result, forKey: id, cost: cg.bytesPerRow * cg.height)
        return result
    }
}

struct Filmstrip: View {
    @ObservedObject var model: Editor
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SectionHeader("時間軸", "rectangle.stack.badge.play")
                Text("\(model.items.count) 項").foregroundStyle(.secondary)
                if !model.items.isEmpty {
                    Text("拖動排序").foregroundStyle(.tertiary)
                    Spacer()
                    Text(clockText(model.timeline.duration)).fontWeight(.medium).monospacedDigit()
                    if !model.timeline.sparse {
                        Text(
                            "約 "
                                + ByteCountFormatter.string(
                                    fromByteCount: Int64(model.timeline.megabytes * 1e6), countStyle: .decimal)
                        ).foregroundStyle(.secondary)
                    } else {
                        Text("快速模式").foregroundStyle(Color.mintQA)
                    }
                    Divider().frame(height: 13)
                    Button("清空") { model.showClear = true }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }.font(.system(size: 12)).frame(height: 18)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: 10) {
                        ForEach(model.items) { clip in
                            Thumb(model: model, item: clip).id(clip.id)
                        }
                        Button {
                            model.choose()
                        } label: {
                            RoundedRectangle(cornerRadius: 9).strokeBorder(
                                .white.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                            )
                            .frame(width: 74, height: 72).overlay(
                                Image(systemName: "plus").font(.title2).foregroundStyle(.secondary)
                            )
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).help("加入素材")
                        if model.items.isEmpty {
                            Text("加入的相片和影片會依序顯示在這裡").foregroundStyle(.tertiary).font(.system(size: 12)).padding(
                                .leading, 6)
                        }
                    }.padding(.horizontal, 3).padding(.bottom, 6)
                }.frame(height: 86)
                    .onChange(of: model.selected) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }.padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 9).background(Color.panelQA)
    }
}

private struct Thumb: View {
    @ObservedObject var model: Editor
    let item: Clip
    @ViewState private var thumbnail: NSImage?
    @ViewState private var hovered = false
    @GestureState private var offset: CGFloat = 0
    var body: some View {
        let i = model.items.firstIndex(where: { $0.id == item.id }) ?? 0
        ZStack {
            Color.black.opacity(0.6)
            if let thumbnail {
                Image(nsImage: thumbnail).resizable().scaledToFill().frame(width: 106, height: 72).clipped()
            }
            LinearGradient(
                colors: [.black.opacity(0.36), .clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
            VStack {
                HStack(spacing: 4) {
                    Text("\(i+1)").padding(.horizontal, 5).padding(.vertical, 2).background(
                        .black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                    Spacer()
                    if hovered {
                        Button {
                            model.remove(item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 15))
                        }
                        .buttonStyle(.plain).help("移除")
                    } else if item.hdr {
                        Text("HDR").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                    }
                }
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: item.photo ? "photo" : (item.muted ? "speaker.slash.fill" : "film"))
                    Spacer()
                    Text(String(format: "%.1fs", item.duration)).monospacedDigit()
                }
            }.font(.system(size: 11, weight: .semibold)).foregroundStyle(.white).padding(6)
        }.frame(width: 106, height: 72).clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 10).stroke(
                    offset != 0
                        ? Color.mintQA : (model.selected == item.id ? Color.accentQA : Color.white.opacity(0.12)),
                    lineWidth: offset != 0 || model.selected == item.id ? 2.5 : 1)
            )
            .onHover { hovered = $0 }.help(item.title + " · " + item.color)
            .onTapGesture { model.select(item.id) }
            .zIndex(offset == 0 ? 0 : 1)
            .offset(x: offset)
            .highPriorityGesture(
                DragGesture(minimumDistance: 5, coordinateSpace: .global)
                    .updating($offset) { drag, offset, _ in offset = drag.translation.width }
                    .onEnded { drag in
                        let target = max(
                            0, min(model.items.count - 1, i + Int((drag.translation.width / 116).rounded())))
                        withAnimation(.easeOut(duration: 0.15)) { model.move(item.id, to: target) }
                    }
            )
            .contextMenu {
                Button("向前移動") { model.move(item.id, to: i - 1) }.disabled(i == 0)
                Button("向後移動") { model.move(item.id, to: i + 1) }.disabled(i == model.items.count - 1)
                if item.photo { Button("將此時長套用至所有相片") { model.setAll(item.end) } }
                Divider()
                Button("移除", role: .destructive) { model.remove(item.id) }
            }
            .task(id: item.start) {
                let loaded = await ThumbnailLoader.shared.load(item)
                if !Task.isCancelled { thumbnail = loaded }
            }.onDisappear { thumbnail = nil }
    }
}
