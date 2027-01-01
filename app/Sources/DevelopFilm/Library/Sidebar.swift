import SwiftUI

struct Sidebar: View {
    private var store: LibraryStore { .shared }
    @State private var newAlbum = false
    @State private var renaming: Album?
    @State private var deleting: Album?
    @State private var name = ""
    @AppStorage("sidebar.tags") private var tagsExpanded = true

    var body: some View {
        // 点空白处或 ⌘ 点击会清空列表的选择, 保持在当前页
        List(selection: Binding { store.sidebar } set: { if let s = $0 { store.sidebar = s } }) {
            Section("图库") {
                row("全部照片", "photo.on.rectangle", .all, store.counts?.all)
                row("收藏", "heart", .favorites, store.counts?.favorites)
                if let b = store.counts?.lastBatch, b > 0 { row("最近导入", "clock", .batch(b), nil) }
                row("已编辑", "slider.horizontal.3", .edited, store.counts?.edited)
                Label("人物", systemImage: "person.crop.circle").tag(SidebarItem.people)
            }
            Section("选片") {
                row("待选", "circle.dashed", .unreviewed, store.counts?.unreviewed)
                row("已选", "flag", .picks, store.counts?.picks)
                row("淘汰", "xmark.circle", .rejects, store.counts?.rejects)
            }
            Section {
                ForEach(store.albums) { a in
                    AlbumRow(album: a)
                        .tag(SidebarItem.scope(.album(a.id)))
                        .contextMenu {
                            Button("重命名…", systemImage: "pencil") { name = a.name; renaming = a }
                            Button("删除相簿…", systemImage: "trash", role: .destructive) { deleting = a }
                        }
                }
                if store.albums.isEmpty { Text("还没有相簿").font(.callout).foregroundStyle(.secondary) }
            } header: {
                HStack {
                    Text("相簿")
                    Spacer()
                    Button("新建相簿", systemImage: "plus") { name = ""; newAlbum = true }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("新建相簿")
                }
            }
            if !store.tags.isEmpty {
                Section("主题", isExpanded: $tagsExpanded) {
                    ForEach(store.tags.prefix(20), id: \.tag) { t in
                        Label(TagNames.localized(t.tag), systemImage: "tag").badge(t.count).tag(SidebarItem.tag(t.tag))
                    }
                }
            }
            Section {
                row("废纸篓", "trash", .trash, store.counts?.trash)
            }
        }
        .listStyle(.sidebar)
        .alert("新建相簿", isPresented: $newAlbum) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("创建") { if !trimmed.isEmpty { store.createAlbum(trimmed) } }
        }
        .alert("重命名相簿", isPresented: present($renaming), presenting: renaming) { a in
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let n = trimmed
                if !n.isEmpty { store.change { try await Catalog.shared.renameAlbum(a.id, to: n) } }
            }
        }
        .confirmationDialog("删除相簿「\(deleting?.name ?? "")」?", isPresented: present($deleting), presenting: deleting) { a in
            Button("删除相簿", role: .destructive) { store.deleteAlbum(a.id) }
        } message: { _ in Text("照片仍保留在图库中。") }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func row(_ title: String, _ symbol: String, _ scope: AssetScope, _ count: Int?) -> some View {
        Label(title, systemImage: symbol).badge(count ?? 0).tag(SidebarItem.scope(scope))
    }
}

/// 可选值 → isPresented
func present<T>(_ item: Binding<T?>) -> Binding<Bool> {
    Binding { item.wrappedValue != nil } set: { if !$0 { item.wrappedValue = nil } }
}

private struct AlbumRow: View {
    let album: Album
    @State private var targeted = false

    var body: some View {
        Label(album.name, systemImage: "rectangle.stack")
            .badge(album.count)
            .listRowBackground(targeted ? RoundedRectangle(cornerRadius: 8).fill(.tint.opacity(0.3)) : nil)
            // 只为图库里的照片高亮; 访达拖来的文件与拖进窗口一样, 打开导入面板
            .onDrop(of: [.fileURL, .data], isTargeted: Binding { targeted } set: { targeted = $0 && !LibraryStore.shared.draggedIDs.isEmpty }) { providers in
                let ids = LibraryStore.shared.draggedIDs
                guard !ids.isEmpty else { return importFiles(providers) }
                LibraryStore.shared.add(ids, toAlbum: album.id)
                return true
            }
    }

    private func importFiles(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !files.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for p in files {
                let u: URL? = await withCheckedContinuation { c in _ = p.loadObject(ofClass: URL.self) { u, _ in c.resume(returning: u) } }
                if let u, u.isFileURL { urls.append(u) }
            }
            if !urls.isEmpty { LibraryStore.shared.beginImport(urls) }
        }
        return true
    }
}
