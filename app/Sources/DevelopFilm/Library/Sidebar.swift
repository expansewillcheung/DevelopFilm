import SwiftUI

struct Sidebar: View {
    @Bindable private var store = LibraryStore.shared
    @State private var newAlbum = false
    @State private var renaming: Album?
    @State private var deleting: Album?
    @State private var name = ""
    @AppStorage("sidebar.tags") private var tagsExpanded = true

    var body: some View {
        List(selection: $store.sidebar) {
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
                if !n.isEmpty { store.perform { try await Catalog.shared.renameAlbum(a.id, to: n) } }
            }
        }
        .confirmationDialog("删除相簿「\(deleting?.name ?? "")」?", isPresented: present($deleting), presenting: deleting) { a in
            Button("删除相簿", role: .destructive) {
                if store.sidebar == .scope(.album(a.id)) { store.sidebar = .scope(.all) }
                store.perform { try await Catalog.shared.deleteAlbum(a.id) }
            }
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
            .onDrop(of: [.fileURL, .data], isTargeted: $targeted) { _ in
                let ids = LibraryStore.shared.draggedIDs
                guard !ids.isEmpty else { return false }
                LibraryStore.shared.add(ids, toAlbum: album.id)
                return true
            }
    }
}
