import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @Bindable private var store = LibraryStore.shared
    @State private var isDropTarget = false

    var body: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay { if isDropTarget { dropHint } }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard store.draggedIDs.isEmpty, !urls.isEmpty else { return false }
            store.beginImport(urls)
            return true
        } isTargeted: { isDropTarget = $0 && store.draggedIDs.isEmpty }
        .sheet(isPresented: $store.showImport) { ImportSheet() }
        .sheet(item: $store.faceTarget) { FacesSheet(assetID: $0.id) }
        .sheet(isPresented: $store.showExport) { ExportSheet(ids: store.targets) }
        .sheet(isPresented: $store.showPicker) { PickSheet() }
        .alert(store.errorTitle, isPresented: Binding { store.errorMessage != nil } set: { if !$0 { store.errorMessage = nil } }) {
            Button("好") {}
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    @ViewBuilder private var detail: some View {
        if let id = store.openAsset {
            PhotoView(assetID: id)
        } else if store.sidebar == .people || store.sidebar == nil {
            PeopleView()
        } else if store.isCulling {
            CullView()
        } else {
            LibraryView()
        }
    }

    private var dropHint: some View {
        RoundedRectangle(cornerRadius: 16)
            .strokeBorder(.tint, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
            .overlay { Label("松开以导入", systemImage: "square.and.arrow.down").font(.title2.bold()).padding().background(.regularMaterial, in: .capsule) }
            .padding(12)
            .allowsHitTesting(false)
    }
}

/// 网格页: 内容 + 系统工具栏
struct LibraryView: View {
    @Bindable private var store = LibraryStore.shared
    @State private var newAlbum = false
    @State private var albumName = ""

    var body: some View {
        content
            .navigationTitle(store.title)
            .navigationSubtitle(subtitle)
            .searchable(text: $store.filter.text, prompt: "文件名、机身、镜头、人物、主题")
            .toolbar { toolbar }
            .safeAreaBar(edge: .bottom) { ActivityBar() }
            .alert("新建相簿", isPresented: $newAlbum) {
                TextField("名称", text: $albumName)
                Button("取消", role: .cancel) {}
                Button("创建") {
                    let name = albumName.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { store.createAlbum(name, with: store.targets) }
                }
            }
    }

    @ViewBuilder private var content: some View {
        if !store.hasLoaded {
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.cells.isEmpty {
            empty
        } else {
            PhotoGrid(revision: store.revision, selection: store.selection, focused: store.focused, size: store.gridSize) { albumName = ""; newAlbum = true } delete: { confirmDelete = true }
                .ignoresSafeArea(.container, edges: .top)
        }
    }

    @ViewBuilder private var empty: some View {
        if store.counts?.all == 0, !keepsOwnEmptyState {
            ContentUnavailableView {
                Label("图库是空的", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("把照片、文件夹或存储卡拖到这里, 支持 RAW、JPEG 与 HEIF。")
            } actions: {
                Button("导入照片…") { store.beginImport() }.buttonStyle(.borderedProminent)
            }
        } else if store.filter.isFiltered {
            ContentUnavailableView {
                Label("没有符合条件的照片", systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button("清除筛选") { store.filter.clear() }
            }
        } else {
            ContentUnavailableView(store.title, systemImage: "photo", description: Text(emptyText))
        }
    }

    private var emptyText: String {
        switch store.filter.scope {
        case .favorites: "按 F 收藏喜欢的照片。"
        case .picks: "选片时按 P 选中照片。"
        case .rejects: "选片时按 X 淘汰照片。"
        case .unreviewed: "全部照片都已挑选完毕。"
        case .edited: "修过的照片会出现在这里。"
        case .album: "把照片从图库拖到侧栏的相簿上。"
        case .trash: "废纸篓是空的。"
        default: "这里还没有照片。"
        }
    }

    /// 图库没有照片时, 废纸篓与相簿仍说明自己的情况, 其余都提示导入
    private var keepsOwnEmptyState: Bool {
        switch store.filter.scope {
        case .trash, .album: true
        default: false
        }
    }

    private var subtitle: String {
        let n = store.selection.count
        return (n > 1 ? "已选择 \(n) / \(store.cells.count) 张" : "\(store.cells.count) 张照片") + (store.filter.isFiltered ? " · 已筛选" : "")
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if case .person = store.filter.scope {
            ToolbarItem(placement: .navigation) {
                Button("返回人物", systemImage: "chevron.left") { store.sidebar = .people }.help("返回人物")
            }
        }
        ToolbarItemGroup {
            Slider(value: $store.gridSize, in: 80...420) { Text("缩略图大小") }
                .labelsHidden()
                .frame(width: 110)
                .help("缩略图大小 (也可双指捏合)")
            FilterMenu()
        }
        ToolbarItemGroup {
            if store.filter.scope == .trash {
                Button("恢复", systemImage: "arrow.uturn.backward") { store.trash(restore: true) }
                    .disabled(store.selection.isEmpty)
                    .help("恢复所选照片")
                Button("删除…", systemImage: "trash.slash") { store.askToDelete() }
                    .disabled(store.selection.isEmpty)
                    .help("从图库永久删除")
                    .confirmationDialog("从图库删除 \(store.pendingRemoval?.photos ?? 0) 张照片?", isPresented: Binding { store.pendingRemoval != nil } set: { if !$0 { store.pendingRemoval = nil } }, presenting: store.pendingRemoval) { r in
                        Button("删除并将原文件移到系统废纸篓", role: .destructive) { store.deletePermanently(r, moveFiles: true) }
                        Button("仅从图库移除", role: .destructive) { store.deletePermanently(r, moveFiles: false) }
                    } message: { Text($0.explanation) }
            } else {
                Button("收藏", systemImage: isFavorite ? "heart.fill" : "heart") { store.toggleFavorite() }
                    .disabled(store.selection.isEmpty)
                    .help("收藏 (F)")
                Button("自动调整", systemImage: "wand.and.stars") { store.autoAdjust(beauty: false) }
                    .disabled(store.selection.isEmpty || store.batch != nil)
                    .help("自动调整所选照片 (⌘E)")
                Button("导出", systemImage: "square.and.arrow.up") { store.showExport = true }
                    .disabled(store.selection.isEmpty)
                    .help("导出所选照片 (⇧⌘E)")
            }
        }
        ToolbarItemGroup {
            Button("自动选图", systemImage: "sparkles.rectangle.stack") { store.showPicker = true }
                .disabled(store.cells.isEmpty || store.filter.scope == .trash)
                .help("从当前照片里自动选出最好的若干张")
            Button("选片", systemImage: "checkmark.rectangle.stack") { store.isCulling = true }
                .disabled(store.cells.isEmpty || store.filter.scope == .trash)
                .help("选片模式 (⇧⌘K)")
            Button("导入", systemImage: "square.and.arrow.down") { store.beginImport() }
                .help("导入照片 (⇧⌘I)")
        }
    }

    private var isFavorite: Bool {
        let t = store.selection
        return !t.isEmpty && t.count < 500 && t.allSatisfy { store.cell($0)?.isFavorite == true }
    }
}

extension AssetFilter {
    /// 在侧栏所选范围之外还有没有收窄 (排序与合并显示不算)
    var isFiltered: Bool { !text.isEmpty || minRating > 0 || !issues.isEmpty || kind != .any || suggestion != .none || bestOfBurst }
    mutating func clear() {
        (text, minRating, issues, kind) = ("", 0, [], .any)
        (suggestion, bestOfBurst) = (.none, false)
    }
}

extension Catalog.Removal {
    var explanation: String {
        (paired > 0 ? "包括 \(paired) 个成对的 JPEG/HEIF 文件, 共 \(ids.count) 个文件。" : "共 \(ids.count) 个文件。") + "评分、相簿与编辑记录会一并删除, 无法撤销。"
    }
}

struct FilterMenu: View {
    @Bindable private var store = LibraryStore.shared

    var body: some View {
        Menu("筛选与排序", systemImage: store.filter.isFiltered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease") {
            Button("清除筛选", systemImage: "xmark.circle") { store.filter.clear() }.disabled(!store.filter.isFiltered)
            Divider()
            Picker("类型", selection: $store.filter.kind) {
                Text("全部类型").tag(AssetFilter.Kind.any)
                Text("仅 RAW").tag(AssetFilter.Kind.raw)
                Text("仅 JPEG / HEIF").tag(AssetFilter.Kind.other)
            }
            .pickerStyle(.inline)
            Toggle("合并 RAW+JPEG", isOn: Binding { store.filter.pairs } set: { on in
                UserDefaults.standard.set(on, forKey: "mergePairs")
                store.filter.pairs = on
            })
            Picker("最低评分", selection: $store.filter.minRating) {
                Text("不限").tag(0)
                ForEach(1...5, id: \.self) { Text(String(repeating: "★", count: $0) + " 及以上").tag($0) }
            }
            Menu("AI 检测到的问题") {
                ForEach(IssueStyle.all, id: \.title) { s in
                    Toggle(s.title, systemImage: s.symbol, isOn: Binding {
                        store.filter.issues.contains(s.issue)
                    } set: { on in
                        if on { store.filter.issues.insert(s.issue) } else { store.filter.issues.remove(s.issue) }
                    })
                }
            }
            Picker("AI 建议", selection: $store.filter.suggestion) {
                Text("不限").tag(Flag.none)
                Text("建议选中").tag(Flag.pick)
                Text("建议淘汰").tag(Flag.reject)
            }
            Toggle("连拍只看最佳", isOn: $store.filter.bestOfBurst)
            Divider()
            Picker("排序", selection: $store.filter.sort) {
                Text("拍摄时间").tag(AssetFilter.Sort.taken)
                Text("AI 评分").tag(AssetFilter.Sort.score)
                Text("文件名").tag(AssetFilter.Sort.name)
                Text("导入顺序").tag(AssetFilter.Sort.added)
            }
            .pickerStyle(.inline)
            Toggle("升序", isOn: $store.filter.ascending)
        }
        .help("筛选与排序")
    }
}

/// 问题位的图标与说明, 网格角标、选片面板、筛选菜单共用
struct IssueStyle: Sendable {
    let issue: Issues
    let title: String
    let symbol: String

    static let all: [IssueStyle] = [
        .init(issue: .blur, title: "模糊 / 失焦", symbol: "camera.metering.unknown"),
        .init(issue: .eyesClosed, title: "闭眼", symbol: "eye.slash"),
        .init(issue: .lookingAway, title: "视线偏离", symbol: "eye.trianglebadge.exclamationmark"),
        .init(issue: .overexposed, title: "过曝", symbol: "sun.max.trianglebadge.exclamationmark"),
        .init(issue: .underexposed, title: "欠曝", symbol: "moon.fill"),
        .init(issue: .smudge, title: "镜头脏污", symbol: "drop.triangle"),
        .init(issue: .duplicate, title: "连拍重复", symbol: "square.on.square"),
        .init(issue: .utility, title: "非创作照片", symbol: "doc.text"),
    ]
    static func of(_ issues: Issues) -> [IssueStyle] { issues.isEmpty ? [] : all.filter { issues.contains($0.issue) } }
}

/// 后台分析与批处理进度, 空闲时不占空间
struct ActivityBar: View {
    private var store: LibraryStore { .shared }
    private var queue: AnalysisQueue { .shared }

    var body: some View {
        if let b = store.batch {
            row("\(b.title) \(b.done)/\(b.total)", Double(b.done), Double(b.total)) {
                Button("取消", systemImage: "xmark") { store.cancelBatch() }
            }
        } else if queue.pending > 0, queue.isRunning || queue.isPaused {
            row(queue.isPaused ? "AI 分析已暂停" : "AI 分析中, 剩余 \(queue.pending) 张", Double(queue.total - queue.pending), Double(queue.total)) {
                Button(queue.isPaused ? "继续" : "暂停", systemImage: queue.isPaused ? "play.fill" : "pause.fill") { queue.isPaused.toggle() }
            }
        }
    }

    private func row(_ title: String, _ value: Double, _ total: Double, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 10) {
            ProgressView(value: min(value, total), total: max(total, 1)).frame(width: 120).accessibilityLabel(title)
            Text(title).font(.callout).monospacedDigit()
            action().labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(.bottom, 10)
    }
}
