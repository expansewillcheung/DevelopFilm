import SwiftUI

struct LightPanel: View {
    @Bindable var session: EditSession

    private static let global: [WritableKeyPath<Edit, Float>] = [\.lighting.ambient, \.lighting.relief]
    private var lights: [Edit.Light] { session.edit.lighting.lights }

    var body: some View {
        if session.isLightingFlat {
            Label("没有识别到人物或主体。灯光会照在一张平面上, 没有立体起伏; 照亮范围选「主体」的灯不起作用。", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        PanelSection("一键布光", open: true) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible())], spacing: 8) {
                ForEach(LightPreset.allCases) { p in
                    Button { session.applyPreset(p) } label: {
                        Label(p.title, systemImage: p.symbol).lineLimit(1).frame(maxWidth: .infinity)
                    }
                    .help(p.hint)
                }
            }
            .controlSize(.large)
            .disabled(!session.isPeopleReady) // 识别完才知道脸在哪里
            Text(session.isPeopleReady ? "会替换现有灯光, 并压暗原有光线" : "识别人物后可用")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
        }
        PanelSection("灯光", open: true, isModified: !lights.isEmpty) { session.reset([\Edit.lighting.lights]) } content: {
            Menu("添加灯光", systemImage: "plus") {
                ForEach(Edit.Light.Kind.allCases, id: \.self) { k in
                    Button(k.title, systemImage: k.symbol) { session.addLight(k) }
                }
            }
            .controlSize(.large)
            .disabled(!session.canAddLight || !session.hasSource)
            .help(session.canAddLight ? "点光像柔光箱, 平行光像窗光或阳光" : "最多 \(EditSession.maxLights) 盏灯")
            ForEach(Array(lights.enumerated()), id: \.element.id) { i, l in row(i + 1, l) }
            if let l = lights.first(where: { $0.id == session.selectedLight }) {
                // 换灯时重建, 没提交的输入不会写进另一盏灯
                VStack(alignment: .leading, spacing: 4) { controls(l) }.id(l.id)
            }
        }
        PanelSection("整体", open: true, isModified: session.isModified(Self.global)) { session.reset(Self.global) } content: {
            session.row("压暗原有光线", \.lighting.ambient, -100...0)
            session.row("立体感", \.lighting.relief, 0...100, neutral: Edit.Lighting.neutral.relief)
        }
    }

    private func row(_ number: Int, _ l: Edit.Light) -> some View {
        let selected = session.selectedLight == l.id
        let name = "\(l.kind.title) \(number)"
        return HStack {
            Toggle("打开\(name)", isOn: discrete(l.id, "isOn", \.isOn)).toggleStyle(.switch).controlSize(.mini).labelsHidden()
            Button { session.selectedLight = selected ? nil : l.id } label: {
                Label(name, systemImage: l.kind.symbol)
                    .foregroundStyle(l.isOn ? .primary : .secondary)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button("复制\(name)", systemImage: "plus.square.on.square") { session.duplicateLight(l.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(!session.canAddLight)
                .help("复制")
            Button("删除\(name)", systemImage: "trash") { session.deleteLight(l.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("删除 (Delete)")
        }
        .padding(.horizontal, 8)
        .background(selected ? AnyShapeStyle(Color.accentColor.opacity(0.25)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: .rect(cornerRadius: 8))
    }

    @ViewBuilder private func controls(_ l: Edit.Light) -> some View {
        Text(l.kind == .point ? "在照片上拖动灯光调整位置" : "在照片上拖动太阳调整方向; 光朝画面中心照射, 越靠近中心越接近正面光")
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6).fixedSize(horizontal: false, vertical: true)
        slider(l.id, "强度", "intensity", \.intensity, 0...100)
        if !session.edit.monochrome { // 黑白画面里灯光没有颜色
            slider(l.id, "色温 (K)", "kelvin", \.kelvin, 2000...12000)
        }
        slider(l.id, "柔和度", "softness", \.softness, 0...100)
        if l.kind == .point { slider(l.id, "照射范围", "range", \.range, 5...100) }
        slider(l.id, "前后距离", "height", \.height, -100...100)
            .help("正值在主体前方, 负值在主体后方, 用来勾轮廓")
        slider(l.id, "投影", "shadow", \.shadow, 0...100)
        Picker("照亮范围", selection: discrete(l.id, "target", \.target)) {
            ForEach(Edit.Light.Target.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 6)
    }

    private func slider(_ id: UUID, _ title: String, _ field: String, _ path: WritableKeyPath<Edit.Light, Float>, _ range: ClosedRange<Float>) -> some View {
        SliderRow(title, value: self.field(id, field, path), range: range, neutral: Edit.Light()[keyPath: path])
    }

    /// 按 id 而非下标绑定, 删除灯光时残留的控件不会越界
    private func field<V>(_ id: UUID, _ name: String, _ path: WritableKeyPath<Edit.Light, V>) -> Binding<V> {
        Binding {
            (session.edit.lighting.lights.first { $0.id == id } ?? Edit.Light())[keyPath: path]
        } set: { v in
            session.updateLight(id, name) { $0[keyPath: path] = v }
        }
    }
    /// 开关与选项: 每次操作单独一步撤销
    private func discrete<V>(_ id: UUID, _ name: String, _ path: WritableKeyPath<Edit.Light, V>) -> Binding<V> {
        let b = field(id, name, path)
        return Binding { b.wrappedValue } set: { b.wrappedValue = $0; session.endGesture() }
    }
}
