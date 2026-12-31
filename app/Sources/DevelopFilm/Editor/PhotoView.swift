import SwiftUI

/// 单张查看与编辑。画布在切图时保留, 只更换会话, 避免闪烁。
struct PhotoView: View {
    let assetID: Int64
    @State private var session: EditSession?
    @State private var confirmReset = false
    @Bindable private var store = LibraryStore.shared

    init(assetID: Int64) { self.assetID = assetID }

    var body: some View {
        Group {
            if let session { stage(session) } else { Color.clear }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Color(nsColor: .underPageBackgroundColor).ignoresSafeArea() }
        // 只接受面板被收起: 展开动画没结束就退出编辑时, 面板会回写「已展开」, 又进入编辑
        .inspector(isPresented: Binding { store.isEditing } set: { if !$0 { store.isEditing = false } }) {
            if let session { InspectorView(session: session).inspectorColumnWidth(min: 280, ideal: 310, max: 380) }
        }
        .navigationTitle(session?.detail?.name ?? "")
        .navigationSubtitle(subtitle)
        .toolbar { if let session { items(session) } }
        .onChange(of: assetID, initial: true) { switchSession() }
        .onChange(of: store.isEditing) { _, on in
            session?.setComparing(false) // 查看时没有对比开关, 不能停在原图上
            session?.isEditing = on
        }
        .onDisappear { session?.close() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in EditSession.flushBlocking() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            session?.setComparing(false) // 切走时收不到按键松开事件
            session?.flush()
        }
        .task(id: assetID) { await prefetchNeighbors() }
    }

    private var subtitle: String {
        guard let i = store.index(assetID) else { return "" }
        let decoder = session?.decoderName ?? ""
        return "\(i + 1) / \(store.cells.count)" + (decoder.isEmpty ? "" : " · \(decoder)")
    }

    /// reopen: 同一张也重新载入
    private func switchSession(reopen: Bool = false) {
        let old = session
        if !reopen, old?.assetID == assetID { old?.open(); return }
        old?.close() // 先落盘旧照片的编辑
        let s = EditSession(assetID: assetID)
        if let old {
            (s.tab, s.tool) = (old.tab, old.tool)
            (s.brush, s.brushRadius, s.brushStrength, s.healRadius) = (old.brush, old.brushRadius, old.brushStrength, old.healRadius)
        }
        s.isEditing = store.isEditing
        session = s
        s.open()
    }

    /// 停留片刻才预取, 连续翻页时不浪费解码
    private func prefetchNeighbors() async {
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled, let i = store.index(assetID) else { return }
        var items: [(id: Int64, path: String)] = []
        for j in [i + 1, i - 1] where store.cells.indices.contains(j) {
            let id = store.cells[j].id
            if let d = try? await Catalog.shared.detail(id) { items.append((id, d.path)) }
        }
        guard !Task.isCancelled, let session else { return }
        RawDecoder.shared.prefetch(items, maxPixel: session.proxyPixels)
    }

    // MARK: 画面

    private func stage(_ s: EditSession) -> some View {
        VStack(spacing: 0) {
            ZStack {
                if !s.hasFrame, let p = s.placeholder {
                    Image(decorative: p, scale: 1).resizable().scaledToFit().padding(s.isEditing ? 20 : 0)
                }
                CanvasView(session: s, tool: s.tool, isZoomed: s.zoom > 1)
                CanvasOverlays(session: s)
                if s.isComparing { CompareReset(session: s) }
                if let e = s.loadError { unreadable(e) }
            }
            .overlay(alignment: .bottom) { floating(s) }
            if store.isEditing { Filmstrip(current: assetID) }
        }
    }

    private func unreadable(_ reason: String) -> some View {
        ContentUnavailableView {
            Label("无法打开原文件", systemImage: "photo.badge.exclamationmark")
        } description: {
            Text(reason + "\n\n已有的编辑不受影响。")
        } actions: {
            Button("重试") { switchSession(reopen: true) }
            Button("查找丢失的照片…") { store.findMissing() }
        }
        .frame(maxWidth: 440)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .padding(20)
    }

    private func floating(_ s: EditSession) -> some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 12) {
                if let text = s.isComparing ? "原图" : s.busy ?? (s.isDecoding ? "正在载入…" : nil) {
                    HStack(spacing: 8) {
                        if !s.isComparing { ProgressView().controlSize(.small) }
                        Text(text).font(.callout)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .glassEffect(.regular, in: .capsule)
                }
                if !s.showsFrame, s.frame != nil {
                    Button("\(s.percent)%") { s.toggleZoom() }
                        .monospacedDigit()
                        .buttonStyle(.glass)
                        .help("在适合窗口与 100% 之间切换 (Z)")
                        .accessibilityLabel("缩放 \(s.percent)%")
                }
            }
        }
        .padding(.bottom, 14)
    }

    // MARK: 工具栏

    @ToolbarContentBuilder private func items(_ s: EditSession) -> some ToolbarContent {
        @Bindable var s = s
        ToolbarItem(placement: .navigation) {
            Button("返回图库", systemImage: "chevron.left") { store.openAsset = nil }.help("返回图库")
        }
        if store.isEditing {
            ToolbarItem(placement: .principal) {
                Picker("编辑模式", selection: $s.tab) {
                    ForEach(EditSession.Tab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            ToolbarItemGroup {
                Button("撤销", systemImage: "arrow.uturn.backward") { s.undo() }.disabled(!s.canUndo).help("撤销 (⌘Z)")
                Button("重做", systemImage: "arrow.uturn.forward") { s.redo() }.disabled(!s.canRedo).help("重做 (⇧⌘Z)")
            }
            ToolbarItemGroup {
                Toggle("对比原图", systemImage: "square.split.2x1", isOn: Binding { s.isComparing } set: { s.setComparing($0) })
                    .help("对比原图 (按住 \\ 或按 ⌘\\)")
                Menu("更多", systemImage: "ellipsis") {
                    Button("拷贝编辑", systemImage: "doc.on.doc") { s.copyEdit() }.disabled(s.edit.isNeutral)
                    Button("粘贴编辑", systemImage: "doc.on.clipboard") { s.pasteEdit() }.disabled(store.copiedEdit == nil)
                    Button("同步到所选的 \(s.syncTargets.count) 张照片", systemImage: "arrow.triangle.2.circlepath") { s.syncToSelection() }
                        .disabled(s.syncTargets.isEmpty)
                    Divider()
                    Button("还原编辑…", systemImage: "arrow.counterclockwise", role: .destructive) { confirmReset = true }.disabled(s.edit.isNeutral)
                }
                .help("拷贝、同步与还原")
                .confirmationDialog("还原这张照片的全部编辑?", isPresented: $confirmReset) {
                    Button("还原", role: .destructive) { s.resetEdit() }
                } message: { Text("可以用撤销找回。") }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { store.isEditing = false }.buttonStyle(.glassProminent)
            }
        } else {
            ToolbarItemGroup {
                Button("收藏", systemImage: store.cell(assetID)?.isFavorite == true ? "heart.fill" : "heart") { store.toggleFavorite() }.help("收藏 (F)")
                Button("自动调整", systemImage: "wand.and.stars") { s.autoAdjust() }.disabled(s.busy != nil || !s.hasSource).help("自动调整 (⌘E)")
                Button("导出", systemImage: "square.and.arrow.up") {
                    let saved = s.flush()
                    Task { await saved?.value; store.showExport = true } // 导出读数据库, 先等编辑写完
                }
                .help("导出 (⇧⌘E)")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("编辑") { store.isEditing = true }.help("编辑 (回车)")
            }
        }
    }
}

/// 对比时一改动就回到编辑后的画面, 否则像是没有反应。单独成一个视图, 免得整页都订阅编辑
private struct CompareReset: View {
    let session: EditSession

    var body: some View {
        Color.clear.allowsHitTesting(false).onChange(of: session.edit) { session.setComparing(false) }
    }
}

private struct InspectorView: View {
    let session: EditSession

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                switch session.tab {
                case .adjust: AdjustPanel(session: session)
                case .film: FilmPanel(session: session)
                case .portrait: PortraitPanel(session: session)
                case .light: LightPanel(session: session)
                case .crop: CropPanel(session: session)
                }
            }
            .padding(14)
            .disabled(!session.isLoaded || session.loadError != nil)
        }
        .id(session.tab) // 切换标签回到顶部
    }
}

/// 编辑时的胶片条: 点击切换, ⌘ 点击或 ⇧ 点击多选作为同步目标
private struct Filmstrip: View {
    let current: Int64
    private var store: LibraryStore { .shared }

    /// 只取附近的照片, 十万张图库也不会拖慢
    private var nearby: ArraySlice<AssetCell> {
        guard let i = store.index(current) else { return [] }
        return store.cells[max(0, i - 150)..<min(store.cells.count, i + 151)]
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 4) {
                    ForEach(nearby) { c in
                        Button { click(c.id) } label: { StripCell(cell: c, isCurrent: c.id == current, isSelected: store.selection.contains(c.id)) }
                            .buttonStyle(.plain)
                            .id(c.id)
                    }
                }
                .padding(.horizontal, 8)
            }
            .scrollIndicators(.never)
            .onChange(of: current, initial: true) { proxy.scrollTo(current, anchor: .center) }
        }
        .frame(height: 64)
        .help("⌘ 点击或 ⇧ 点击可多选, 再用「更多」同步编辑")
    }

    private func click(_ id: Int64) {
        // 没提交的数值先写进当前照片, 不能带到下一张
        if let w = NSApp.keyWindow, w.firstResponder is NSText { w.makeFirstResponder(nil) }
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if id != current { store.selection.formSymmetricDifference([id]) }
        } else if flags.contains(.shift), let a = store.index(current), let b = store.index(id) {
            store.selection.formUnion(store.cells[min(a, b)...max(a, b)].map(\.id))
        } else {
            store.focus(id)
        }
    }
}

private struct StripCell: View {
    let cell: AssetCell
    let isCurrent: Bool
    let isSelected: Bool
    @State private var image: CGImage?

    var body: some View {
        Rectangle().fill(.quaternary)
            .overlay { if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() } }
            .frame(width: 52, height: 52)
            .clipShape(.rect(cornerRadius: 6))
            .overlay {
                if isCurrent || isSelected {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(isCurrent ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint), lineWidth: isCurrent ? 3 : 2)
                }
            }
            .contentShape(.rect)
            .accessibilityLabel(cell.taken.formatted(date: .abbreviated, time: .shortened))
            .accessibilityAddTraits(isCurrent || isSelected ? .isSelected : [])
            .task(id: cell.version) {
                image = await ThumbnailService.shared.image(id: cell.id, version: cell.version, isEdited: cell.isEdited, pixel: 256)
            }
    }
}
