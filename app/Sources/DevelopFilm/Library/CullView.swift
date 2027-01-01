import SwiftUI

/// SwiftUI 侧的缩略图: 先显示内存里现成的, 再换成目标尺寸
struct ThumbnailView: View {
    let id: Int64
    var version: UInt32 = 0
    var isEdited = false
    var pixel = 512
    var contentMode = ContentMode.fit
    @State private var image: CGImage?
    @State private var failed = false

    private struct Key: Hashable { let id: Int64, version: UInt32, pixel: Int }

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: contentMode)
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark").font(.title).foregroundStyle(.secondary).accessibilityLabel("无法读取照片")
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: Key(id: id, version: version, pixel: pixel)) {
            let service = ThumbnailService.shared
            failed = false
            image = service.cached(id: id, version: version, pixel: pixel) ?? service.cached(id: id, version: version, pixel: 512)
                ?? service.cached(id: id, version: version, pixel: 256)
            let full = await service.image(id: id, version: version, isEdited: isEdited, pixel: pixel)
            guard !Task.isCancelled else { return }
            if let full { image = full } else { failed = image == nil }
        }
    }
}

/// 选片: 左手 P/X/U 与 1–5, 右手方向键; ←→ 逐张, ↑↓ 逐组。
struct CullView: View {
    @Bindable private var store = LibraryStore.shared
    @State private var showAI = false

    private var group: [AssetCell] { store.focusedGroup }
    private var shown: [AssetCell] {
        if store.isComparing, group.count > 1 { return group }
        return store.cell(store.focused).map { [$0] } ?? []
    }

    var body: some View {
        Group {
            if store.cells.isEmpty {
                ContentUnavailableView {
                    if store.filter.scope == .unreviewed, store.counts?.unreviewed == 0 {
                        Label("待选照片都挑完了", systemImage: "checkmark.circle")
                    } else {
                        Label("这里没有可选的照片", systemImage: "photo")
                    }
                } actions: {
                    if store.filter.scope != .picks {
                        Button("查看已选") { store.isCulling = false; store.sidebar = .scope(.picks) }
                    }
                    Button("返回图库") { store.isCulling = false; store.sidebar = .scope(.all) }
                }
            } else {
                CompareGrid(cells: shown, focused: store.focused, zoomToFace: store.isZoomedToFace)
                    .safeAreaBar(edge: .bottom, spacing: 0) {
                        VStack(spacing: 10) {
                            CullControls()
                            Filmstrip()
                        }
                        .padding(.vertical, 10)
                    }
            }
        }
        .navigationTitle("选片 · \(store.title)")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItemGroup {
                Toggle("并排对比", systemImage: "square.split.2x1", isOn: $store.isComparing)
                    .help("并排对比连拍 (G)")
                Toggle("放大到脸部", systemImage: "face.dashed", isOn: $store.isZoomedToFace)
                    .help("放大到脸部检查对焦与眼睛 (Z)")
            }
            ToolbarItem {
                Button("AI 建议", systemImage: "sparkles") { showAI.toggle() }
                    .help("严格度与批量接受建议")
                    .popover(isPresented: $showAI, arrowEdge: .bottom) { SuggestionPanel() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { store.isCulling = false }.help("退出选片 (Esc)")
            }
        }
        .onAppear {
            // 没有焦点时从第一张未标记的接着选; 都标记过就从头看
            if store.index(store.focused) == nil, let c = store.cells.first(where: { $0.flag == .none }) ?? store.cells.first { store.focus(c.id) }
        }
        .task(id: store.focused) { await prefetch() }
    }

    private var subtitle: String {
        guard let i = store.index(store.focused) else { return "" }
        let base = "第 \(i + 1) / \(store.cells.count) 张"
        return group.count > 1 ? base + " · 连拍 \(group.count) 张" : base
    }

    /// 预取前后几张的大图, 翻页即时显示
    private func prefetch() async {
        guard let i = store.index(store.focused) else { return }
        for d in [1, 2, -1, 3] where store.cells.indices.contains(i + d) {
            let c = store.cells[i + d]
            if Task.isCancelled { return }
            _ = await ThumbnailService.shared.image(id: c.id, version: c.version, isEdited: c.isEdited, pixel: 2048)
        }
    }
}

private struct CompareGrid: View {
    let cells: [AssetCell]
    let focused: Int64?
    let zoomToFace: Bool

    var body: some View {
        GeometryReader { geo in
            let columns = columnCount(geo.size)
            let rows = (cells.count + columns - 1) / max(columns, 1)
            // 连拍很多时最多同屏三行, 其余滚动
            let height = max(120, (geo.size.height - CGFloat(min(rows, 3) + 1) * 10) / CGFloat(max(1, min(rows, 3))))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                        ForEach(cells) { c in
                            CullTile(cell: c, isFocused: c.id == focused && cells.count > 1, zoomToFace: zoomToFace)
                                .frame(height: height)
                                .id(c.id)
                                .onTapGesture(count: 2) { LibraryStore.shared.openAsset = c.id }
                                .onTapGesture { LibraryStore.shared.focus(c.id) }
                                .accessibilityAddTraits(.isButton)
                        }
                    }
                    .padding(10)
                }
                .scrollDisabled(rows <= 3)
                .onChange(of: focused) { _, id in if rows > 3 { withAnimation { proxy.scrollTo(id) } } }
            }
        }
    }

    /// 选出让单张照片面积最大的列数
    private func columnCount(_ size: CGSize) -> Int {
        guard cells.count > 1, size.height > 0 else { return 1 }
        let aspect = cells.first.map { CGFloat(max($0.width, 1)) / CGFloat(max($0.height, 1)) } ?? 1.5
        return (1...min(cells.count, 6)).max { a, b in
            func side(_ n: Int) -> CGFloat {
                let rows = CGFloat(min(3, (cells.count + n - 1) / n))
                return min(size.width / CGFloat(n), size.height / rows * aspect)
            }
            return side(a) < side(b)
        } ?? 1
    }
}

private struct CullTile: View {
    let cell: AssetCell
    let isFocused: Bool
    let zoomToFace: Bool
    @State private var face: CGRect?

    var body: some View {
        VStack(spacing: 6) {
            ThumbnailView(id: cell.id, version: cell.version, isEdited: cell.isEdited, pixel: 2048)
                .scaleEffect(zoom, anchor: anchor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(.rect(cornerRadius: 6))
                .opacity(cell.flag == .reject ? 0.45 : 1)
                .animation(.smooth(duration: 0.2), value: zoomToFace)
            HStack(spacing: 8) {
                FlagBadge(cell: cell)
                if cell.rating > 0 { Text(String(repeating: "★", count: cell.rating)).accessibilityLabel("\(cell.rating) 星") }
                ForEach(IssueStyle.of(cell.issues), id: \.title) { s in
                    Label(s.title, systemImage: s.symbol).foregroundStyle(.orange)
                }
                Spacer(minLength: 0)
                if cell.isAnalyzed { Text("AI \(Int((cell.score * 100).rounded()))").monospacedDigit().foregroundStyle(.secondary).help("AI 综合评分") }
                else { Text("待分析").foregroundStyle(.secondary) }
            }
            .font(.callout)
            .lineLimit(1)
            .padding(.horizontal, 4)
        }
        .padding(6)
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(isFocused ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 3) }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PhotoItemView.describe(cell))
        .task(id: zoomToFace ? cell.id : -1) {
            guard zoomToFace else { return }
            face = (try? await Catalog.shared.detail(cell.id))?.faces.map(\.rect).max { $0.width * $0.height < $1.width * $1.height }
        }
    }

    private var zoom: CGFloat {
        guard zoomToFace else { return 1 }
        guard let face, face.height > 0 else { return 2.5 }
        return min(8, max(1.5, 0.5 / face.height))
    }
    private var anchor: UnitPoint {
        guard let face, zoom > 1 else { return .center }
        // 让脸部中心落在视图中心, 且不露出画面外
        func a(_ c: CGFloat) -> CGFloat { min(1, max(0, (c * zoom - 0.5) / (zoom - 1))) }
        return UnitPoint(x: a(face.midX), y: a(face.midY))
    }
}

/// 人工标记: 实心彩色; AI 建议: 紫色虚线框, 明确写「AI 建议」
struct FlagBadge: View {
    let cell: AssetCell
    var body: some View {
        switch cell.flag {
        case .pick: solid("已选中", "flag.fill", .green)
        case .reject: solid("已淘汰", "xmark", .red)
        case .none:
            if cell.suggestion != .none {
                Label(cell.suggestion == .pick ? "AI 建议选中" : "AI 建议淘汰", systemImage: "sparkles")
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .overlay { Capsule().strokeBorder(.purple.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [3, 2])) }
            }
        }
    }
    private func solid(_ title: String, _ symbol: String, _ color: Color) -> some View {
        Label(title, systemImage: symbol).foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 2).background(color, in: .capsule)
    }
}

private struct CullControls: View {
    private var store: LibraryStore { .shared }

    var body: some View {
        let cell = store.cell(store.focused)
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 12) {
                button("淘汰", cell?.flag == .reject ? "xmark.circle.fill" : "xmark", "X") { store.mark(flag: .reject, advance: true) }
                button("清除标记", "flag.slash", "U") { store.mark(flag: Flag.none, advance: true) }
                button("选中", cell?.flag == .pick ? "flag.fill" : "flag", "P") { store.mark(flag: .pick, advance: true) }
                HStack(spacing: 2) {
                    ForEach(1...5, id: \.self) { n in
                        Button { store.mark(rating: cell?.rating == n ? 0 : n, advance: cell?.rating != n) } label: {
                            Image(systemName: n <= cell?.rating ?? 0 ? "star.fill" : "star").frame(width: 24, height: 32)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(n) 星")
                        .accessibilityAddTraits(cell?.rating == n ? .isSelected : [])
                        .help("\(n) 星 (\(n))")
                    }
                }
                .padding(.horizontal, 12)
                .glassEffect(.regular, in: .capsule)
                if store.focusedGroup.count > 1 {
                    button("只留这张", "rectangle.stack.badge.minus", "K", showsTitle: true) { store.keepOnlyFocused() }
                }
                if let cell, cell.flag == .none, cell.suggestion != .none {
                    button("接受建议", "sparkles", nil, showsTitle: true) {
                        store.acceptSuggestions([cell.id])
                        if store.autoAdvance { store.step(1) }
                    }
                }
            }
        }
        .disabled(cell == nil)
    }

    @ViewBuilder
    private func button(_ title: String, _ symbol: String, _ key: String?, showsTitle: Bool = false, action: @escaping () -> Void) -> some View {
        let base = Button(action: action) {
            Label(title, systemImage: symbol).frame(minWidth: 26, minHeight: 26)
        }
        .buttonStyle(.glass)
        .help(key.map { "\(title) (\($0))" } ?? title)
        if showsTitle { base.labelStyle(.titleAndIcon) } else { base.labelStyle(.iconOnly) }
    }
}

/// 只渲染焦点附近的一段, 与图库大小无关
private struct Filmstrip: View {
    private var store: LibraryStore { .shared }

    var body: some View {
        if let i = store.index(store.focused) {
            let range = max(0, i - 25)..<min(store.cells.count, i + 26)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(store.cells[range]) { c in
                            thumb(c).padding(.leading, isGroupEdge(c) ? 8 : 0)
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .scrollIndicators(.never)
                .frame(height: 62)
                .onAppear { proxy.scrollTo(store.focused, anchor: .center) }
                .onChange(of: store.focused) { _, id in withAnimation(.smooth(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }

    /// 与前一张不属于同一组连拍, 中间多留一点空隙
    private func isGroupEdge(_ c: AssetCell) -> Bool {
        guard let i = store.index(c.id), i > 0 else { return false }
        return store.cells[i - 1].group != c.group
    }

    private func thumb(_ c: AssetCell) -> some View {
        Button { store.focus(c.id) } label: {
            ThumbnailView(id: c.id, version: c.version, isEdited: c.isEdited, pixel: 256, contentMode: .fill)
                .frame(width: 72, height: 54)
                .clipShape(.rect(cornerRadius: 4))
                .opacity(c.flag == .reject ? 0.4 : 1)
                .overlay(alignment: .bottomLeading) {
                    if c.flag != .none {
                        Image(systemName: c.flag == .pick ? "flag.fill" : "xmark")
                            .font(.caption2.bold()).foregroundStyle(.white).padding(3)
                            .background(c.flag == .pick ? .green : .red, in: .circle).padding(3)
                    } else if c.suggestion != .none {
                        Image(systemName: c.suggestion == .pick ? "flag" : "xmark")
                            .font(.caption2).foregroundStyle(.purple).padding(3)
                            .background(.white.opacity(0.85), in: .circle).padding(3)
                    }
                }
                .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(c.id == store.focused ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 3) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(PhotoItemView.describe(c))
        .id(c.id)
    }
}

/// 严格度 + 批量接受
struct SuggestionPanel: View {
    @Bindable private var store = LibraryStore.shared

    var body: some View {
        let open = store.cells.filter { $0.flag == .none }
        let picks = open.count { $0.suggestion == .pick }, rejects = open.count { $0.suggestion == .reject }
        let waiting = open.count { !$0.isAnalyzed }
        VStack(alignment: .leading, spacing: 14) {
            Text("AI 选片建议").font(.headline)
            StrictnessSlider()
            Text("当前范围内未标记的照片: 建议选中 \(picks) 张, 建议淘汰 \(rejects) 张。")
                .font(.callout)
            if waiting > 0 { Text("还有 \(waiting) 张没有分析结果, 暂时没有建议。").font(.callout).foregroundStyle(.secondary) }
            Button("接受全部建议", systemImage: "sparkles") { store.acceptSuggestions() }
                .buttonStyle(.borderedProminent)
                .disabled(picks + rejects == 0)
            Button("自动选图…", systemImage: "sparkles.rectangle.stack") { store.showPicker = true }
                .disabled(store.cells.isEmpty)
            Text("已手动标记的照片不会被改动, 接受后可用 ⌘Z 撤销。")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("标记后自动前往下一张", isOn: $store.autoAdvance)
        }
        .padding(18)
        .frame(width: 320)
    }
}

struct StrictnessSlider: View {
    @Bindable private var store = LibraryStore.shared
    var body: some View {
        Slider(value: $store.strictness, in: 0...1) {
            Text("选片严格度")
        } minimumValueLabel: { Text("宽松").font(.caption) } maximumValueLabel: { Text("严格").font(.caption) } onEditingChanged: { editing in
            if !editing { store.judge() }
        }
        .accessibilityValue("\(Int(store.strictness * 100))%")
    }
}
