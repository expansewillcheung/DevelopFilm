import SwiftUI
import UniformTypeIdentifiers

extension EditSession {
    func row(_ title: String, _ path: WritableKeyPath<Edit, Float>, _ range: ClosedRange<Float> = -100...100, neutral: Float = 0,
             format: FloatingPointFormatStyle<Float> = .number.precision(.fractionLength(0))) -> some View {
        SliderRow(title, value: binding(path), range: range, neutral: neutral, format: format).skippingUnchanged(owner: self)
    }
    /// 任一字段偏离默认值
    func isModified(_ paths: [PartialKeyPath<Edit>]) -> Bool {
        paths.contains { (edit[keyPath: $0] as? AnyHashable) != (Edit.neutral[keyPath: $0] as? AnyHashable) }
    }
    func reset<V>(_ paths: [WritableKeyPath<Edit, V>]) {
        update("resetSection") { e in for p in paths { e[keyPath: p] = Edit.neutral[keyPath: p] } }
        endGesture()
    }
}

struct AdjustPanel: View {
    let session: EditSession

    private static let light: [WritableKeyPath<Edit, Float>] = [\.exposure, \.contrast, \.highlights, \.shadows, \.whites, \.blacks]
    private static let color: [WritableKeyPath<Edit, Float>] = [\.temp, \.tint, \.vibrance, \.saturation]
    private static let effects: [WritableKeyPath<Edit, Float>] = [\.texture, \.clarity, \.dehaze, \.glow, \.vignette]
    private static let detail: [WritableKeyPath<Edit, Float>] = [\.sharpen, \.noise, \.colorNoise]
    private static let curves: [WritableKeyPath<Edit, [Edit.CurvePoint]>] = [\.curve, \.curveR, \.curveG, \.curveB]
    private static let grades: [WritableKeyPath<Edit, Edit.Grade>] = [\.gradeShadows, \.gradeMidtones, \.gradeHighlights]

    var body: some View {
        HistogramView(session: session)
        Button { session.autoAdjust() } label: {
            Label("自动调整", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .disabled(session.busy != nil || !session.hasSource)
        .help("自动曝光、白平衡与影调 (⌘E)")

        PanelSection("光效", open: true, isModified: session.isModified(Self.light)) { session.reset(Self.light) } content: {
            session.row("曝光", \.exposure, -5...5, format: .ev)
            session.row("对比度", \.contrast)
            session.row("高光", \.highlights)
            session.row("阴影", \.shadows)
            session.row("白色色阶", \.whites)
            session.row("黑色色阶", \.blacks)
        }
        PanelSection("色彩", open: true, isModified: session.isModified(Self.color) || session.edit.monochrome) {
            session.update("resetColor") { e in
                for p in Self.color { e[keyPath: p] = 0 }
                e.monochrome = false
            }
        } content: {
            session.row("色温", \.temp)
            session.row("色调", \.tint)
            if let k = session.asShotKelvin {
                Text("相机白平衡 \(Int(k)) K").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
            }
            if !session.edit.monochrome {
                session.row("自然饱和度", \.vibrance)
                session.row("饱和度", \.saturation)
            }
            Toggle("黑白", isOn: session.binding(\.monochrome)).toggleStyle(.switch).controlSize(.small).padding(.horizontal, 6)
        }
        PanelSection("质感", isModified: session.isModified(Self.effects)) { session.reset(Self.effects) } content: {
            session.row("纹理", \.texture)
            session.row("清晰度", \.clarity)
            session.row("去雾", \.dehaze)
            session.row("柔光", \.glow, 0...100)
            session.row("暗角", \.vignette)
        }
        PanelSection("细节", isModified: session.isModified(Self.detail)) { session.reset(Self.detail) } content: {
            session.row("锐化", \.sharpen, 0...100)
            session.row("降噪", \.noise, 0...100)
            session.row("彩色降噪", \.colorNoise, 0...100)
        }
        PanelSection("曲线", isModified: session.isModified(Self.curves)) { session.reset(Self.curves) } content: {
            CurveEditor(session: session)
        }
        PanelSection("颜色混合", isModified: session.isModified([\Edit.hsl])) { session.reset([\Edit.hsl]) } content: {
            HSLEditor(session: session)
        }
        PanelSection("颜色分级", isModified: session.isModified(Self.grades)) { session.reset(Self.grades) } content: {
            GradeEditor(session: session)
        }
        PanelSection("局部调整", isModified: !session.edit.masks.isEmpty) { session.reset([\Edit.masks]) } content: {
            MaskEditor(session: session)
        }
        PanelSection("追色与 LUT", isModified: session.edit.lut != nil) { session.reset([\Edit.lut]) } content: {
            LookEditor(session: session)
        }
    }
}

// MARK: 颜色混合

private struct HSLEditor: View {
    let session: EditSession
    @State private var index = 0
    private static let names = ["红", "橙", "黄", "绿", "青", "蓝", "紫", "洋红"]
    private static let hues = [0.0, 30, 55, 120, 180, 225, 275, 320]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<8, id: \.self) { i in
                Button { index = i } label: {
                    Circle()
                        .fill(Color(hue: Self.hues[i] / 360, saturation: 0.75, brightness: 0.9))
                        .frame(width: 20, height: 20)
                        .overlay { if index == i { Circle().stroke(.primary, lineWidth: 2).padding(-3) } }
                        .overlay(alignment: .bottom) {
                            if session.edit.hsl[i] != .init() { Circle().fill(.primary).frame(width: 4, height: 4).offset(y: 9) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(Self.names[i])
                .accessibilityLabel(Self.names[i])
                .accessibilityAddTraits(index == i ? .isSelected : [])
            }
        }
        if !session.edit.monochrome {
            session.row("\(Self.names[index])色相", \.hsl[index].h)
            session.row("\(Self.names[index])饱和度", \.hsl[index].s)
        }
        session.row("\(Self.names[index])明度", \.hsl[index].l)
    }
}

// MARK: 颜色分级

private struct GradeEditor: View {
    let session: EditSession
    @State private var zone = 0

    private var path: WritableKeyPath<Edit, Edit.Grade> { [\Edit.gradeShadows, \Edit.gradeMidtones, \Edit.gradeHighlights][zone] }

    var body: some View {
        Picker("区域", selection: $zone) {
            Text("阴影").tag(0)
            Text("中间调").tag(1)
            Text("高光").tag(2)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        ColorWheel(grade: session.binding(path)) { session.endGesture() }
            .frame(width: 168, height: 168)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        Group {
            session.row("色相", path.appending(path: \.hue), 0...360)
            session.row("强度", path.appending(path: \.amount), 0...100)
            session.row("明度", path.appending(path: \.lum))
        }
        .id(zone) // 各区标题相同, 数值也相同时滑块会跳过更新, 仍改着上一个区
    }
}

/// 角度为 OkLab 色相, 与 Develop.metal 的分级一致 (右侧为 0°, 逆时针), 半径为强度; 双击归零
private struct ColorWheel: View {
    @Binding var grade: Edit.Grade
    let end: () -> Void

    /// SwiftUI 的角度渐变是顺时针, 所以倒序排列
    private static let ring: [Color] = stride(from: 360.0, through: 0, by: -15).map(color)
    private static func color(_ degrees: Double) -> Color {
        let (l, c, h) = (0.74, 0.13, degrees * .pi / 180)
        let (a, b) = (c * cos(h), c * sin(h))
        let x = pow(l + 0.3963377774 * a + 0.2158037573 * b, 3)
        let y = pow(l - 0.1055613458 * a - 0.0638541728 * b, 3)
        let z = pow(l - 0.0894841775 * a - 1.2914855480 * b, 3)
        return Color(.sRGBLinear, red: max(0, 4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z),
                     green: max(0, -1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z),
                     blue: max(0, -0.0041960863 * x - 0.7034186147 * y + 1.7076147010 * z))
    }

    var body: some View {
        GeometryReader { g in
            let r = min(g.size.width, g.size.height) / 2
            let a = Double(grade.hue) * .pi / 180
            let k = CGFloat(grade.amount) / 100 * r
            ZStack {
                Circle().fill(AngularGradient(colors: Self.ring, center: .center))
                Circle().fill(RadialGradient(colors: [.gray, .gray.opacity(0)], center: .center, startRadius: 0, endRadius: r))
                Circle().fill(.white).stroke(.black.opacity(0.6), lineWidth: 1.5).frame(width: 14, height: 14)
                    .position(x: r + cos(a) * k, y: r - sin(a) * k)
            }
            .contentShape(.circle)
            .gesture(DragGesture(minimumDistance: 1).onChanged { v in
                let d = CGPoint(x: v.location.x - r, y: r - v.location.y)
                var h = atan2(d.y, d.x) * 180 / .pi
                if h < 0 { h += 360 }
                var next = grade
                (next.hue, next.amount) = (Float(h), Float(min(1, hypot(d.x, d.y) / r) * 100))
                grade = next
            }.onEnded { _ in end() })
            .simultaneousGesture(TapGesture(count: 2).onEnded { grade.amount = 0; end() })
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement()
        .accessibilityLabel("色轮")
        .accessibilityValue("色相 \(Int(grade.hue)) 度, 强度 \(Int(grade.amount))")
    }
}

// MARK: 局部调整

private struct MaskEditor: View {
    @Bindable var session: EditSession

    var body: some View {
        Menu("添加蒙版", systemImage: "plus") {
            Section("自动识别") {
                ForEach([Edit.LocalMask.Kind.subject, .background, .person, .skin, .sky], id: \.self, content: add)
            }
            Section("手动") {
                ForEach([Edit.LocalMask.Kind.linear, .radial], id: \.self, content: add)
            }
        }
        .controlSize(.large)
        .disabled(session.edit.masks.count >= EditSession.maxMasks)
        if session.edit.masks.count >= EditSession.maxMasks {
            let n = session.edit.masks.count, most = EditSession.maxMasks
            Label(n > most ? "共 \(n) 个蒙版, 只有前 \(most) 个生效。" : "已到 \(most) 个蒙版的上限, 删掉不用的才能再添加。", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary)
        }
        ForEach(session.edit.masks) { m in
            let selected = session.selectedMask == m.id
            HStack {
                Button { session.selectedMask = selected ? nil : m.id } label: {
                    Label(m.kind.title + (m.inverted ? " (反选)" : ""), systemImage: m.kind.symbol)
                        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                Button("删除\(m.kind.title)蒙版", systemImage: "trash") {
                    session.selectedMask = m.id
                    _ = session.deleteSelection()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 8)
            .background(selected ? AnyShapeStyle(Color.accentColor.opacity(0.25)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: .rect(cornerRadius: 8))
        }
        if let i = session.edit.masks.firstIndex(where: { $0.id == session.selectedMask }) {
            let m = session.edit.masks[i]
            if !m.kind.needsAnalysis {
                Text("在照片上拖动手柄调整范围").font(.caption).foregroundStyle(.secondary)
            }
            if session.isLightingFlat, !m.inverted, [.subject, .person, .skin].contains(m.kind) {
                Text("没有识别到人物或主体, 这个蒙版不起作用。可改用线性或径向渐变。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("反选", isOn: field(m.id, \.inverted)).toggleStyle(.switch).controlSize(.small).padding(.horizontal, 6)
            if m.kind != .linear { row(m.id, "羽化", \.feather, 0...100, neutral: 50) }
            row(m.id, "曝光", \.exposure, -4...4, format: .ev)
            row(m.id, "对比度", \.contrast)
            row(m.id, "高光", \.highlights)
            row(m.id, "阴影", \.shadows)
            row(m.id, "色温", \.temp)
            row(m.id, "色调", \.tint)
            row(m.id, "饱和度", \.saturation)
            row(m.id, "清晰度", \.clarity)
        }
    }

    private func add(_ k: Edit.LocalMask.Kind) -> some View {
        Button(k.title, systemImage: k.symbol) { session.addMask(k) }
    }

    private func row(_ id: UUID, _ title: String, _ path: WritableKeyPath<Edit.LocalMask, Float>, _ range: ClosedRange<Float> = -100...100, neutral: Float = 0,
                     format: FloatingPointFormatStyle<Float> = .number.precision(.fractionLength(0))) -> some View {
        SliderRow(title, value: field(id, path), range: range, neutral: neutral, format: format)
    }

    /// 按 id 而非下标绑定, 删除蒙版时残留的控件不会越界
    private func field<V>(_ id: UUID, _ path: WritableKeyPath<Edit.LocalMask, V>) -> Binding<V> {
        Binding {
            (session.edit.masks.first { $0.id == id } ?? Edit.LocalMask())[keyPath: path]
        } set: { v in
            session.update("mask\(id)\(path.hashValue)") { e in
                if let i = e.masks.firstIndex(where: { $0.id == id }) { e.masks[i][keyPath: path] = v }
            }
        }
    }
}

// MARK: 追色与 LUT

private struct LookEditor: View {
    let session: EditSession
    @State private var luts: [String] = []
    @State private var pickReference = false
    @State private var pickLUT = false

    var body: some View {
        Button("匹配参考图…", systemImage: "eyedropper.halffull") { pickReference = true }
            .controlSize(.large)
            .disabled(session.busy != nil || !session.hasSource)
            .help("选一张喜欢的照片, 让当前照片的影调与色彩向它靠拢")
            .fileImporter(isPresented: $pickReference, allowedContentTypes: Importer.supportedTypes.filter { $0 != .folder }, allowsMultipleSelection: false) { r in
                switch r {
                case .success(let urls): if let u = urls.first { session.matchLook(to: u) }
                case .failure(let e): LibraryStore.shared.present(e)
                }
            }
        HStack {
            Picker("LUT", selection: name) {
                Text("无").tag("")
                ForEach(luts, id: \.self) { Text($0).tag($0) }
                // LUT 文件被删掉时仍显示原名, 不悄悄改动编辑
                if let n = session.edit.lut?.name, !luts.contains(n) { Text("\(n) (文件缺失)").tag(n) }
            }
            Button("导入 LUT", systemImage: "plus") { pickLUT = true }
                .labelStyle(.iconOnly)
                .help("导入 .cube 文件")
                .fileImporter(isPresented: $pickLUT, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data], allowsMultipleSelection: true, onCompletion: importLUTs)
        }
        .padding(.horizontal, 6)
        .task { luts = await Task.detached { Renderer.loadUserLUTs() }.value }
        if session.edit.lut != nil {
            SliderRow("强度", value: Binding { session.edit.lut?.amount ?? 100 } set: { v in session.update("lutAmount") { $0.lut?.amount = v } }, range: 0...100, neutral: 100)
        }
    }

    private var name: Binding<String> {
        Binding { session.edit.lut?.name ?? "" } set: { n in
            session.update("lut") { $0.lut = n.isEmpty ? nil : .init(name: n, amount: $0.lut?.amount ?? 100) }
            session.endGesture()
        }
    }

    private func importLUTs(_ r: Result<[URL], any Error>) {
        do {
            var last: String?
            for u in try r.get() {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                last = try Renderer.importLUT(u)
            }
            luts = Renderer.loadUserLUTs()
            if let last { name.wrappedValue = last }
        } catch { LibraryStore.shared.present(error) }
    }
}
