import SwiftUI

struct PeopleView: View {
    private var store: LibraryStore { .shared }
    @State private var renaming: Person?
    @State private var name = ""
    @State private var merging: Merge?
    @State private var search = ""

    private var people: [Person] {
        search.isEmpty ? store.people : store.people.filter { ($0.name ?? "").localizedStandardContains(search) }
    }

    var body: some View {
        Group {
            if store.people.isEmpty {
                ContentUnavailableView("还没有人物", systemImage: "person.crop.circle.dashed", description: Text("AI 分析完成后, 同一个人的照片会自动归在一起。"))
            } else if people.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130, maximum: 170), spacing: 20)], spacing: 24) {
                        ForEach(people) { p in card(p) }
                    }
                    .padding(24)
                }
            }
        }
        .navigationTitle("人物")
        .navigationSubtitle("\(store.people.count) 人")
        .searchable(text: $search, prompt: "姓名")
        .toolbar {
            ToolbarItem {
                Button("重新分组", systemImage: "arrow.triangle.2.circlepath") { store.perform { try await Catalog.shared.recluster() } }
                    .help("重新识别并分组人物, 已命名的人物会保留")
            }
        }
        .safeAreaBar(edge: .bottom) { ActivityBar() }
        .alert("人物姓名", isPresented: present($renaming), presenting: renaming) { p in
            TextField("姓名", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") { rename(p) }
        } message: { p in
            let same = store.people.contains { $0.id != p.id && $0.name == name && !name.isEmpty }
            Text(same ? "已有同名人物, 保存后会合并。" : "命名后可在搜索框中按姓名查找。")
        }
        .sheet(item: $merging) { p in MergeSheet(source: p.source, target: p.target) }
    }

    private func card(_ p: Person) -> some View {
        Button { store.sidebar = .scope(.person(p.id)) } label: {
            VStack(spacing: 8) {
                FaceCover(person: p).frame(width: 120, height: 120)
                Text(p.name ?? "未命名").font(.headline).foregroundStyle(p.name == nil ? .secondary : .primary).lineLimit(1)
                Text("\(p.count) 张").font(.caption).foregroundStyle(.secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("查看此人的全部照片")
        .contextMenu {
            Button(p.name == nil ? "命名…" : "重命名…", systemImage: "pencil") { name = p.name ?? ""; renaming = p }
            Button("合并到…", systemImage: "person.2") { merging = Merge(source: p, target: nil) }.disabled(store.people.count < 2)
        }
        // 拖到另一个人物上即合并
        .draggable("person:\(p.id)") { FaceCover(person: p).frame(width: 60, height: 60) }
        .dropDestination(for: String.self) { items, _ in
            guard let s = items.first, s.hasPrefix("person:"), let from = Int64(s.dropFirst(7)), from != p.id else { return false }
            guard let source = store.people.first(where: { $0.id == from }) else { return false }
            merging = Merge(source: source, target: p.id)
            return true
        }
    }

    private func rename(_ p: Person) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        store.perform {
            if let same = store.people.first(where: { $0.id != p.id && $0.name == n }) {
                try await Catalog.shared.mergePerson(p.id, into: same.id)
            } else {
                try await Catalog.shared.renamePerson(p.id, to: n)
            }
        }
    }
}

/// 封面: 从未编辑的缩略图里裁出脸部
struct FaceCover: View {
    let person: Person
    var body: some View {
        GeometryReader { geo in
            CroppedFace(id: person.coverAsset, rect: person.coverRect, side: geo.size.width)
        }
        .clipShape(.circle)
        .accessibilityHidden(true)
    }
}

private struct CroppedFace: View {
    let id: Int64
    let rect: CGRect
    let side: CGFloat
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            Circle().fill(.quaternary)
            if let image { Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFill().frame(width: side, height: side) }
            else { Image(systemName: "person.fill").font(.largeTitle).foregroundStyle(.secondary) }
        }
        .task(id: id) {
            guard let full = await ThumbnailService.shared.image(id: id, version: 0, isEdited: false, pixel: 2048), !Task.isCancelled else { return }
            let (w, h) = (CGFloat(full.width), CGFloat(full.height))
            let s = min(max(rect.width * w, rect.height * h) * 1.6, min(w, h))
            let x = min(max(0, rect.midX * w - s / 2), w - s), y = min(max(0, rect.midY * h - s / 2), h - s)
            image = full.cropping(to: CGRect(x: x, y: y, width: s, height: s).integral) ?? full
        }
    }
}

private struct Merge: Identifiable {
    let source: Person
    let target: Int64?
    var id: Int64 { source.id }
}

private struct MergeSheet: View {
    let source: Person
    @State var target: Int64?
    @Environment(\.dismiss) private var dismiss
    private var store: LibraryStore { .shared }

    var body: some View {
        NavigationStack {
            List(store.people.filter { $0.id != source.id }, selection: $target) { p in
                HStack(spacing: 12) {
                    FaceCover(person: p).frame(width: 40, height: 40)
                    Text(p.name ?? "未命名")
                    Spacer()
                    Text("\(p.count) 张").foregroundStyle(.secondary)
                }
                .tag(p.id)
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("将「\(source.name ?? "未命名")」合并到")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("合并") {
                        guard let target else { return }
                        store.perform { try await Catalog.shared.mergePerson(source.id, into: target) } // 名字由核心保留
                        dismiss()
                    }
                    .disabled(target == nil)
                }
            }
        }
        .frame(width: 420, height: 480)
    }
}
