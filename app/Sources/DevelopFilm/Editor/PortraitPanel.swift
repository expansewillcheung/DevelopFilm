import SwiftUI

struct PortraitPanel: View {
    @Bindable var session: EditSession

    private static let skin: [WritableKeyPath<Edit, Float>] = [\.beauty.smooth, \.beauty.pores, \.beauty.even, \.beauty.whiten]
    private static let shape: [WritableKeyPath<Edit, Float>] = [\.beauty.slim, \.beauty.jaw, \.beauty.chin, \.beauty.eyes, \.beauty.nose]
    private static let features: [WritableKeyPath<Edit, Float>] = [\.beauty.eyeBright, \.beauty.teeth, \.beauty.darkCircles, \.beauty.lips]

    @AppStorage(BeautyLevel.key) private var level = BeautyLevel.natural

    var body: some View {
        Button { session.autoBeauty() } label: {
            Label("自动美颜", systemImage: "face.smiling").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(session.busy != nil || !session.hasSource)
        .help("分析肤质与五官后给出自然的美颜参数 (⇧⌘B)")
        Picker("自动美颜程度", selection: $level) {
            ForEach(BeautyLevel.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(session.busy != nil || !session.hasSource)
        .help("轻: 只处理皮肤, 不动脸型")
        .onChange(of: level) { if !session.edit.beauty.isNeutral { session.autoBeauty() } }
        if session.isPeopleReady, !session.hasPeople {
            Label("没有检测到人脸, 美颜不会生效; 液化与祛瑕仍可使用。", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
        }

        if session.isPeopleReady, session.hasMoreFaces {
            Label("画面里的人脸较多, 美颜只处理最大的 \(EditSession.maxFaces) 张。", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
        }

        PanelSection("皮肤", open: true, isModified: session.isModified(Self.skin)) { session.reset(Self.skin) } content: {
            session.row("中性灰磨皮", \.beauty.smooth, 0...100)
            session.row("保留毛孔", \.beauty.pores, 0...100, neutral: 80)
            session.row("匀肤", \.beauty.even, 0...100)
            session.row("美白", \.beauty.whiten, 0...100)
        }
        PanelSection("脸型", open: true, isModified: session.isModified(Self.shape)) { session.reset(Self.shape) } content: {
            session.row("瘦脸", \.beauty.slim, 0...100)
            session.row("下颌", \.beauty.jaw, 0...100)
            session.row("下巴", \.beauty.chin)
            session.row("大眼", \.beauty.eyes, 0...100)
            session.row("瘦鼻", \.beauty.nose, 0...100)
        }
        PanelSection("五官", isModified: session.isModified(Self.features)) { session.reset(Self.features) } content: {
            session.row("亮眼", \.beauty.eyeBright, 0...100)
            session.row("淡化黑眼圈", \.beauty.darkCircles, 0...100)
            session.row("美白牙齿", \.beauty.teeth, 0...100)
            session.row("唇色", \.beauty.lips, 0...100)
        }

        Text("画笔").font(.headline)
        Picker("画笔", selection: $session.tool) {
            Text("移动").tag(EditSession.Tool.pan)
            Text("液化").tag(EditSession.Tool.liquify)
            Text("祛瑕").tag(EditSession.Tool.heal)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        switch session.tool {
        case .pan: EmptyView()
        case .liquify: liquify
        case .heal: heal
        }
    }

    @ViewBuilder private var liquify: some View {
        Picker("方式", selection: $session.brush) {
            Text("推").tag(Edit.LiquifyStroke.Tool.push)
            Text("膨胀").tag(Edit.LiquifyStroke.Tool.bloat)
            Text("收缩").tag(Edit.LiquifyStroke.Tool.pinch)
            Text("还原").tag(Edit.LiquifyStroke.Tool.restore)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        SliderRow("画笔大小", value: percent($session.brushRadius), range: 0.5...40, neutral: 5, format: .one)
        SliderRow("画笔力度", value: percent($session.brushStrength), range: 1...100, neutral: 50)
        hint("按 [ ] 或滚动滚轮调整大小, 按住空格拖动画面")
        HStack {
            Text("\(session.edit.strokes.count) 笔").foregroundStyle(.secondary)
            Spacer()
            Button("清除液化", role: .destructive) { session.reset([\Edit.strokes]) }.disabled(session.edit.strokes.isEmpty)
        }
        .padding(.horizontal, 6)
    }

    @ViewBuilder private var heal: some View {
        if let i = session.selectedSpot, session.edit.spots.indices.contains(i) {
            SliderRow("所选大小", value: Binding {
                session.edit.spots.indices.contains(i) ? session.edit.spots[i].radius * 100 : 1
            } set: { v in
                session.update("spotRadius\(i)") { if $0.spots.indices.contains(i) { $0.spots[i].radius = v / 100 } }
            }, range: 0.2...8, neutral: 1.2, format: .ev)
        }
        SliderRow("画笔大小", value: percent($session.healRadius), range: 0.2...8, neutral: 1.2, format: .ev)
        hint("点击瑕疵即可修复; 拖动虚线圈更换取样位置, 按 Delete 删除所选")
        HStack {
            Text("\(session.edit.spots.count) 处").foregroundStyle(.secondary)
            Spacer()
            Button("清除祛瑕", role: .destructive) { session.reset([\Edit.spots]) }.disabled(session.edit.spots.isEmpty)
        }
        .padding(.horizontal, 6)
    }

    private func hint(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6).fixedSize(horizontal: false, vertical: true)
    }
    private func percent(_ b: Binding<Float>) -> Binding<Float> { Binding { b.wrappedValue * 100 } set: { b.wrappedValue = $0 / 100 } }
}
