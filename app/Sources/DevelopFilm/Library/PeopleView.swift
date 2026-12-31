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
                ContentUnavailableView("还没有人物", systemImage: "person.crop.circle.dashed", description: Text(emptyText))
            } else if people.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130, maximum: 170), spacing: 20, alignment: .top)], spacing: 24) {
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
                Button("重新分组", systemImage: "arrow.triangle.2.circlepath") { store.change { try await Catalog.shared.recluster() } }
                    .help("重新识别并分组人物, 已命名的人物会保留")
            }
        }
        .safeAreaBar(edge: .bottom) { ActivityBar() }
        .safeAreaInset(edge: .top) { FaceModelNotice().padding(.horizontal, 24) }
        .alert("人物姓名", isPresented: present($renaming), presenting: renaming) { p in
            TextField("姓名", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") { rename(p) }.disabled(isBlank(name))
        } message: { p in
            let same = store.people.contains { $0.id != p.id && $0.name == name.trimmingCharacters(in: .whitespacesAndNewlines) }
            Text(same ? "已有同名人物, 保存后会合并, 可以撤销。" : "命名后可在搜索框中按姓名查找。")
        }
        .sheet(item: $merging) { p in MergeSheet(source: p.source, target: p.target) }
    }

    private var emptyText: String {
        if let c = store.counts, c.all > 0, c.pending == 0 { return "没有找到出现两次以上的人物。只出现一次的人不会列出。" }
        return "AI 分析完成后, 同一个人的照片会自动归在一起。"
    }

    private func startRenaming(_ p: Person) { name = p.name ?? ""; renaming = p }

    private func card(_ p: Person) -> some View {
        VStack(spacing: 8) {
            Button { store.sidebar = .scope(.person(p.id)) } label: {
                VStack(spacing: 8) {
                    FaceCover(person: p).frame(width: 120, height: 120)
                    if let name = p.name { Text(name).font(.headline).lineLimit(1) }
                    Text("\(p.count) 张").font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(p.name ?? "未命名"), \(p.count) 张")
            .accessibilityHint("查看此人的全部照片")
            if p.name == nil {
                Button("命名…") { startRenaming(p) }.font(.headline).buttonStyle(.borderless).help("给这个人物命名")
            }
        }
        .contextMenu {
            Button(p.name == nil ? "命名…" : "重命名…", systemImage: "pencil") { startRenaming(p) }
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
        store.changePeople(p.name == nil ? "命名人物" : "重命名人物") { try await Catalog.shared.renamePerson(p.id, to: n) } // 同名时由核心合并
    }
}

private func isBlank(_ name: String) -> Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

/// 人脸模型载入失败或换过模型时的说明, 平时不占位置
struct FaceModelNotice: View {
    @State private var text: String?
    var body: some View {
        Group {
            if let text { Label(text, systemImage: "exclamationmark.triangle").font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8) }
        }
        .task(id: AnalysisQueue.shared.isRunning) { text = await FaceEmbedder.shared.notice() }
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
        .task(id: [CGFloat(id), rect.minX, rect.minY, rect.width, rect.height]) { // 封面可能换成同一张照片里的另一张脸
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
            ScrollViewReader { proxy in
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
                // 拖放时已选好对象, 让它露出来
                .task { if let target { proxy.scrollTo(target, anchor: .center) } }
            }
            .safeAreaInset(edge: .bottom) {
                if let into = store.people.first(where: { $0.id == target }) { note(into) }
            }
            .navigationTitle("将「\(source.name ?? "未命名")」合并到")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("合并") {
                        guard let target else { return }
                        store.changePeople("合并人物") { try await Catalog.shared.mergePerson(source.id, into: target) } // 名字由核心保留
                        dismiss()
                    }
                    .disabled(target == nil)
                }
            }
        }
        .frame(width: 420, height: 480)
    }

    private func note(_ into: Person) -> some View {
        HStack(spacing: 8) {
            FaceCover(person: source).frame(width: 32, height: 32)
            Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
            FaceCover(person: into).frame(width: 32, height: 32).id(into.id)
            Group {
                if let a = source.name, let b = into.name {
                    Text("合并后使用「\(b)」, 不再保留「\(a)」。可以撤销。")
                } else {
                    Text("两组照片会归为同一个人。可以撤销。")
                }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
        .padding(8)
    }
}

/// 逐张指定照片里的每张脸是谁。改过的脸, 自动分组不会再动
struct FacesSheet: View {
    let assetID: Int64
    @Environment(\.dismiss) private var dismiss
    @State private var faces: [Face]?
    @State private var naming: Face?
    @State private var name = ""
    private var store: LibraryStore { .shared }

    var body: some View {
        NavigationStack {
            Group {
                if let faces, !faces.isEmpty {
                    List(faces) { f in row(f) }.scrollContentBackground(.hidden)
                } else if faces != nil {
                    ContentUnavailableView("没有识别到人脸", systemImage: "person.crop.circle.dashed", description: Text(store.cell(assetID)?.isAnalyzed == true ? "这张照片已分析过, 没有可以更正的人脸。" : "AI 分析完成后, 识别到的人脸会列在这里。"))
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("更正人脸")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .frame(width: 420, height: 400)
        .task(id: store.people) { await load() } // 撤销或重新分组后, 显示的归属也要跟上
        .alert("新人物", isPresented: present($naming), presenting: naming) { f in
            TextField("姓名", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !n.isEmpty { assign(f, name: n) }
            }
            .disabled(isBlank(name))
        } message: { _ in Text("已有同名人物时会归到此人。") }
    }

    private func row(_ f: Face) -> some View {
        HStack(spacing: 12) {
            CroppedFace(id: assetID, rect: f.rect, side: 52).frame(width: 52, height: 52).clipShape(.circle).accessibilityHidden(true)
            Text(f.name ?? (f.person == nil ? "未归类" : "未命名人物")).foregroundStyle(f.name == nil ? .secondary : .primary)
            Spacer()
            Menu("更改") {
                ForEach(store.people.filter { $0.id != f.person }) { p in
                    Button("\(p.name ?? "未命名人物") (\(p.count) 张)") { assign(f, person: p.id) }
                }
                Divider()
                Button("新人物…", systemImage: "plus") { name = ""; naming = f }
                Button("不属于任何人物", systemImage: "person.crop.circle.badge.minus") { assign(f) }.disabled(f.person == nil)
            }
            .fixedSize()
        }
        .padding(.vertical, 4)
    }

    private func load() async { faces = (try? await Catalog.shared.detail(assetID))?.faces ?? [] }

    private func assign(_ f: Face, person: Int64? = nil, name: String? = nil) {
        store.changePeople("更正人脸") {
            let before: String
            do { before = try await Catalog.shared.assignFaces([f.id], person: person, name: name) } catch {
                await load() // 照片刚重新分析过, 换成新的脸再让用户选
                throw error
            }
            await load()
            return before
        }
    }
}
