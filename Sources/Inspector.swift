import SwiftUI

// Use the property wrapper on SDKs whose command-line tools omit SwiftUI macros.
typealias ViewState<Value> = SwiftUI.State<Value>

extension Color {
    static let accentQA = Color(red: 0.60, green: 0.56, blue: 1.0)
    static let mintQA = Color(red: 0.43, green: 0.9, blue: 0.76)
    static let panelQA = Color(red: 0.127, green: 0.132, blue: 0.153)
    static let baseQA = Color(red: 0.085, green: 0.089, blue: 0.106)
    static let lineQA = Color.white.opacity(0.095)
}
struct ToolButton: ButtonStyle {
    var prominent = false
    var small = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: small ? 11 : 13, weight: .medium))
            .padding(.horizontal, small ? 9 : 14).frame(height: small ? 24 : 32)
            .background(
                prominent ? Color.accentQA : Color.white.opacity(0.085),
                in: RoundedRectangle(cornerRadius: small ? 6 : 9)
            )
            .foregroundStyle(prominent ? Color.black.opacity(0.9) : Color.white.opacity(0.95))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

struct Numeric: View {
    var value: Double
    var range: ClosedRange<Double>
    var suffix = "秒"
    var action: (Double) -> Void
    @ViewState private var text = ""
    @FocusState private var editing: Bool
    private var rendered: String { String(format: "%.2f", value) }
    private func commit() {
        if text != rendered, let n = Double(text.replacingOccurrences(of: ",", with: ".")), n.isFinite {
            action(n.clamped(range.lowerBound, range.upperBound))
        }
        text = rendered
    }
    var body: some View {
        HStack(spacing: 4) {
            TextField("", text: $text).multilineTextAlignment(.trailing).textFieldStyle(.plain).focused($editing)
                .onSubmit { editing = false }
                .onChange(of: editing) { _, active in if !active { commit() } }
                .onAppear { text = rendered }
                .onChange(of: value) { _, _ in if !editing { text = rendered } }
            Text(suffix).foregroundStyle(.secondary)
        }.font(.system(size: 11, design: .rounded).monospacedDigit())
            .padding(.horizontal, 6).frame(width: suffix == "Mbps" ? 90 : 76, height: 24)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
    }
}

struct SectionHeader: View {
    let title: String
    let symbol: String
    init(_ title: String, _ symbol: String) {
        self.title = title
        self.symbol = symbol
    }
    var body: some View {
        Label(title, systemImage: symbol).font(.system(size: 13, weight: .semibold))
            .labelStyle(.titleAndIcon).foregroundStyle(Color.white.opacity(0.95))
    }
}

struct Inspector: View {
    @ObservedObject var model: Editor
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader("輸出設定", "slider.horizontal.3")
                option("畫面比例") {
                    Picker("", selection: $model.settings.aspect) {
                        ForEach(Aspect.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                HStack(spacing: 8) {
                    Picker("解像度", selection: $model.settings.resolution) {
                        Text("720p").tag(720)
                        Text("1080p").tag(1080)
                        Text("4K").tag(2160)
                    }
                    Picker("幀率", selection: $model.settings.fps) {
                        ForEach(Options.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                    }.help("左滑會按輸出幀率逐幀運算。預覽受螢幕更新率限制，影片原速播放。")
                }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
                option("動態範圍") {
                    Picker("", selection: $model.settings.output) {
                        ForEach(OutputMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                Picker("壓縮品質", selection: $model.settings.quality) {
                    ForEach(Quality.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().disabled(model.settings.customMbps > 0)
                HStack {
                    Text(model.timeline.size.pixels + "  ·  " + model.timeline.label)
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(
                            model.timeline.hdr ? Color.mintQA : .secondary
                        )
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Spacer()
                    Button {
                        model.showSettings.toggle()
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.system(size: 15))
                    }
                    .buttonStyle(.plain).help("進階設定")
                    .popover(isPresented: $model.showSettings) { advanced }
                }
                Divider()
                SectionHeader("播放設定", "rectangle.stack")
                option("轉場") {
                    Picker("", selection: $model.settings.transition) {
                        ForEach(Transition.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.help("平滑左滑約 0.5 秒，依移動速度加入動態模糊。原速左滑約 0.3 秒。短素材會自動縮短轉場。")
                }
                if model.settings.fps > 60
                    && (model.settings.transition == .glide || model.settings.transition == .push)
                {
                    let fps = model.settings.fps
                    let steps = model.settings.transition.frames(clipFrames: fps, fps: fps)
                    Text(String(format: "每次左滑最長 %.2f 秒 · %d 幀", Double(steps) / Double(fps), steps))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack {
                    Text("相片時長")
                    Spacer()
                    Numeric(value: model.photoSeconds, range: 0.1...86400) { model.setAll($0) }
                    Button("套用全部") { model.setAll(model.photoSeconds) }.buttonStyle(ToolButton(small: true))
                }.help("更新預設秒數並套用至所有相片")
                musicControls
                if let item = model.active {
                    Divider()
                    clipOptions(item).id(item.id)
                }
                Spacer(minLength: 0)
            }.font(.system(size: 12)).controlSize(.regular).padding(15).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Color.panelQA)
    }

    private func level(_ title: String, _ binding: Binding<Double>) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Slider(value: binding, in: 0...1, step: 0.01)
                .controlSize(.small).accessibilityLabel(title)
            Text("\(Int((binding.wrappedValue * 100).rounded()))%")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 36, alignment: .trailing)
        }
    }
    @ViewBuilder private var musicControls: some View {
        HStack {
            Label("背景音樂", systemImage: "music.note")
            Spacer()
            Button {
                model.chooseMusic()
            } label: {
                if model.settings.music == nil {
                    Label("加入音檔", systemImage: "plus")
                } else {
                    Text("更換")
                }
            }.buttonStyle(ToolButton(small: true)).help("選擇本機音檔，例如 MP3、M4A 或 WAV")
            if model.settings.music != nil {
                Button(action: model.removeMusic) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).font(.system(size: 15))
                }.buttonStyle(.plain).help("移除背景音樂").accessibilityLabel("移除背景音樂")
            }
        }
        if let music = model.settings.music {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(music.name).lineLimit(1).truncationMode(.middle).foregroundStyle(Color.mintQA)
                    Spacer(minLength: 4)
                    Text(clockText(music.duration)).foregroundStyle(.secondary).monospacedDigit()
                }.font(.caption).help(music.url.path)
                HStack {
                    Toggle("匯出 BGM", isOn: $model.settings.exportMusic)
                    Spacer()
                    Toggle("循環至片尾", isOn: $model.settings.loopMusic)
                }.controlSize(.small)
                if model.settings.exportMusic {
                    HStack(spacing: 6) {
                        Text("匯出響度")
                        Slider(value: $model.settings.musicTargetLUFS, in: -40 ... -10, step: 1)
                            .controlSize(.small).accessibilityLabel("BGM 匯出目標響度（LUFS）")
                        Text("\(Int(model.settings.musicTargetLUFS)) LUFS")
                            .font(.caption.monospacedDigit()).foregroundStyle(Color.mintQA)
                            .frame(width: 54, alignment: .trailing)
                    }.help("依時間軸上的背景音樂計算整體響度，調整後再混入影片原音。")
                }
                if model.items.contains(where: \.hasAudio) {
                    level("影片原音", $model.settings.originalLevel)
                }
                if model.result != nil && model.settings.exportMusic {
                    HStack {
                        Text(model.timeline.duration < 0.4 ? "成片響度估算" : "成片實測響度")
                        Spacer()
                        Text(model.measuredLUFS.map { String(format: "%.1f LUFS", $0) } ?? "低於量測門檻")
                            .monospacedDigit()
                    }.font(.caption).foregroundStyle(Color.mintQA).help("回讀成片音軌，包含背景音樂和影片原音。")
                }
                Divider()
                HStack(spacing: 5) {
                    Image(systemName: model.previewMusicLevel == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(Color.accentQA).frame(width: 16)
                    level("預覽音量", $model.previewMusicLevel)
                }.help("只調整本機播放的背景音樂，不改動 Mac 系統音量。")
                Text("只影響 BGM 試聽，不影響匯出").font(.caption).foregroundStyle(.secondary)
            }.padding(10).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func option<V: View>(_ title: String, @ViewBuilder picker: () -> V) -> some View {
        HStack {
            Text(title)
            Spacer()
            picker().labelsHidden().frame(width: 154, alignment: .trailing)
        }
    }
    private var advanced: some View {
        VStack(alignment: .leading, spacing: 15) {
            SectionHeader("進階設定", "gearshape")
            Toggle(
                "自訂影片位元率",
                isOn: Binding(
                    get: { model.settings.customMbps > 0 },
                    set: {
                        model.settings.customMbps = $0 ? Double(model.timeline.bitrate) / 1e6 : 0
                    }))
            if model.settings.customMbps > 0 {
                Numeric(value: model.settings.customMbps, range: 0.5...150, suffix: "Mbps") {
                    model.settings.customMbps = $0
                }
            } else {
                Text(String(format: "自動  %.1f Mbps", Double(model.timeline.bitrate) / 1e6)).foregroundStyle(.secondary)
            }
            Divider()
            Toggle("純相片快速輸出", isOn: $model.settings.fastPhotos).disabled(model.settings.fps > 60)
            Text("僅適用於 60 fps 以下（含）、無聲純相片、直接切換和非 Dolby Vision 輸出。每張只寫一幀，部分平台可能無法正確播放。")
                .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
            Button("完成") { model.showSettings = false }.buttonStyle(ToolButton(small: true))
        }.padding(18).frame(width: 265).preferredColorScheme(.dark)
    }
    private func field<V>(_ key: WritableKeyPath<Clip, V>, _ item: Clip) -> Binding<V> {
        Binding(get: { item[keyPath: key] }, set: { value in model.change { $0[keyPath: key] = value } })
    }

    @ViewBuilder private func clipOptions(_ item: Clip) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                SectionHeader("所選素材", item.photo ? "photo" : "film")
                Spacer()
                Button("重設") {
                    model.change { i in
                        i.fill = false
                        i.zoom = 1
                        i.x = 0
                        i.y = 0
                        i.start = 0
                        i.end = i.sourceDuration ?? model.photoSeconds
                        i.muted = false
                    }
                }.buttonStyle(.plain).foregroundStyle(Color.accentQA)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).lineLimit(1).truncationMode(.middle)
                Text(item.size.pixels + "  ·  " + item.color).foregroundStyle(item.hdr ? Color.mintQA : .secondary)
                    .font(.caption)
            }
            if item.photo {
                HStack {
                    Text("此張停留")
                    Spacer()
                    Numeric(value: item.end, range: 0.1...86400) { n in model.change { $0.end = n } }
                }
                Slider(
                    value: Binding(get: { min(item.end, 60) }, set: { n in model.change { $0.end = n } }), in: 0.1...60,
                    step: 0.1)
            } else if let length = item.sourceDuration {
                let gap = min(length, 1 / Double(model.settings.fps))
                HStack {
                    Text("裁剪時長")
                    Spacer()
                    if item.hasAudio {
                        Button {
                            model.change { $0.muted.toggle() }
                        } label: {
                            Label(
                                item.muted ? "靜音" : "原音",
                                systemImage: item.muted ? "speaker.slash.fill" : "speaker.wave.2")
                        }.buttonStyle(ToolButton(small: true))
                    }
                }
                TrimBar(model: model, clip: item, length: length, gap: gap)
                HStack(spacing: 5) {
                    Text("入")
                    Numeric(value: item.start, range: 0...max(0, item.end - gap)) { n in model.change { $0.start = n } }
                    Spacer()
                    Text("出")
                    Numeric(value: item.end, range: min(length, item.start + gap)...length) { n in
                        model.change { $0.end = n }
                    }
                }
            }
            Picker("構圖", selection: field(\.fill, item)) {
                Text("完整顯示").tag(false)
                Text("填滿裁切").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Image(systemName: "minus.magnifyingglass")
                Slider(value: field(\.zoom, item), in: 1...5, step: 0.01)
                Text(String(format: "%.2f×", item.zoom)).monospacedDigit().frame(width: 40)
            }
            Text("在預覽畫面拖動，可調整裁切位置").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct TrimBar: View {
    @ObservedObject var model: Editor
    let clip: Clip
    let length: Double
    let gap: Double
    @ViewState private var left: Bool?
    var body: some View {
        GeometryReader { g in
            let width = max(1, g.size.width - 10)
            let a = width * clip.start / length
            let b = width * clip.end / length
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.14)).frame(height: 5)
                Capsule().fill(Color.accentQA).frame(width: max(1, b - a), height: 5).offset(x: a + 5)
                ForEach([a, b].indices, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 3).fill(.white).frame(width: 10, height: 18).offset(
                        x: i == 0 ? a : b)
                }
            }.frame(height: 20).contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0).onChanged { value in
                        let x = value.startLocation.x - 5
                        let isLeft = left ?? (abs(x - a) < abs(x - b))
                        left = isLeft
                        let seconds = (value.location.x - 5) / width * length
                        model.change { c in
                            if isLeft {
                                c.start = seconds.clamped(0, max(0, c.end - gap))
                            } else {
                                c.end = seconds.clamped(min(length, c.start + gap), length)
                            }
                        }
                    }.onEnded { _ in left = nil })
        }.frame(height: 20)
    }
}
