import SwiftUI

/// 自动选图: 设条件 → 预览并增减 → 一次写入。应用之前不改动图库。
struct PickSheet: View {
    @Environment(\.dismiss) private var dismiss
    private var store: LibraryStore { .shared }

    /// 打开时的范围; 后台分析刷新列表时预览不跟着跳
    private let shown: [AssetCell]
    private let selected: Set<Int64>
    private let place: String
    private let cells: [Int64: AssetCell]

    @State private var usesSelection: Bool
    @State private var byPercent = false
    @AppStorage("pick.count") private var count = 30
    @AppStorage("pick.percent") private var percent = 10
    @AppStorage("pick.perBurst") private var perBurst = 1
    @AppStorage("pick.people") private var people = true
    @State private var flawed = false
    /// 正在输入的数字, 没改过时为 nil。空或 0 时不能应用
    @State private var typed: String?

    @State private var preview: PickPreview?
    /// 预览对应的条件; 与当前条件不同就是过期的, 不能应用
    @State private var previewed: Query?
    @State private var failure: String?
    /// 手动增减, 改条件后仍然有效
    @State private var added: Set<Int64> = []
    @State private var removed: Set<Int64> = []

    @State private var flags = true
    @State private var toAlbum = false
    @State private var album: String
    @State private var rejectsRest = false
    @State private var applying = false
    @State private var applyFailure: String?

    init() {
        let s = LibraryStore.shared
        shown = s.cells
        selected = s.isCulling || s.openAsset != nil ? [] : s.selection
        place = s.title
        cells = Dictionary(uniqueKeysWithValues: s.cells.map { ($0.id, $0) })
        _usesSelection = State(initialValue: !s.isCulling && s.openAsset == nil && s.selection.count > 1)
        _album = State(initialValue: "\(s.title) 精选")
    }

    private struct Query: Hashable { let options: PickOptions, usesSelection: Bool }
    private var query: Query {
        Query(options: PickOptions(count: byPercent ? nil : max(1, count), percent: Double(min(100, max(1, percent))), perBurst: perBurst, people: people, flawed: flawed), usesSelection: usesSelection)
    }
    private var isNumberValid: Bool { typed.map { (Int($0) ?? 0) > 0 } ?? true }
    private var isOutdated: Bool { !isNumberValid || previewed != query }
    /// 每次击键都生效, 不等回车
    private var number: Binding<String> {
        Binding { typed ?? String(byPercent ? min(100, max(1, percent)) : max(1, count)) } set: { text in
            let digits = text.compactMap(\.wholeNumberValue).filter { $0 < 10 }.prefix(6).map(String.init).joined()
            guard let n = Int(digits), n > 0 else { typed = digits; return }
            let value = byPercent ? min(100, n) : n
            typed = String(value)
            if byPercent { percent = value } else { count = value }
        }
    }
    private var scope: [Int64] { shown.lazy.map(\.id).filter { !usesSelection || selected.contains($0) } }

    private var auto: [PickPreview.Pick] { preview?.picks ?? [] }
    /// 最终入选, 按拍摄时间
    private var final: [Int64] {
        let ids = Set(auto.map(\.id)).union(added).subtracting(removed)
        return ids.compactMap { cells[$0] }.sorted { ($0.taken, $0.id) < ($1.taken, $1.id) }.map(\.id)
    }
    private var albumName: String? {
        let n = album.trimmingCharacters(in: .whitespacesAndNewlines)
        return toAlbum && !n.isEmpty ? n : nil
    }

    var body: some View {
        let final = final
        NavigationStack {
            VStack(spacing: 0) {
                conditions
                Divider()
                results(final)
                Divider()
                output(final)
            }
            .navigationTitle("自动选图")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") { apply(final) }
                        .disabled(final.isEmpty || isOutdated || failure != nil || applying || (toAlbum ? albumName == nil : !flags && !rejectsRest))
                }
            }
        }
        .frame(minWidth: 860, idealWidth: 980, minHeight: 620, idealHeight: 760)
        .interactiveDismissDisabled(applying)
        .task(id: query) { await compute() }
        .alert("没有应用成功", isPresented: present($applyFailure), presenting: applyFailure) { _ in
            Button("好") {}
        } message: { Text($0) }
    }

    // MARK: 条件

    private var conditions: some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 8) {
                if selected.count > 1 {
                    Picker("范围", selection: $usesSelection) {
                        Text("所选 \(selected.count) 张").tag(true)
                        Text("\(place) \(shown.count) 张").tag(false)
                    }
                    .fixedSize()
                } else {
                    Text("范围: \(place), \(shown.count) 张")
                }
                HStack {
                    Text("选出")
                    TextField("数量", text: number)
                        .frame(width: 64)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel(byPercent ? "选出的百分比" : "选出的张数")
                    Picker("单位", selection: $byPercent) {
                        Text("张").tag(false)
                        Text("%").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .accessibilityLabel("数量单位")
                    .onChange(of: byPercent) { typed = nil }
                }
                if !isNumberValid { Text("请输入大于 0 的数字").font(.caption).foregroundStyle(.secondary) }
            }
            VStack(alignment: .leading, spacing: 8) {
                Stepper("每组连拍最多 \(perBurst) 张", value: $perBurst, in: 1...10)
                Toggle("尽量让每个人物都出现", isOn: $people)
                Toggle("张数不够时, 用模糊的补足", isOn: $flawed)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    // MARK: 预览

    @ViewBuilder private func results(_ final: [Int64]) -> some View {
        if let failure {
            ContentUnavailableView("无法选图", systemImage: "exclamationmark.triangle", description: Text(failure))
                .frame(maxHeight: .infinity)
        } else if let preview {
            let picks = Dictionary(uniqueKeysWithValues: preview.picks.map { ($0.id, $0) })
            let chosen = Set(final)
            let alike = Dictionary(grouping: preview.left.filter { $0.like != nil && !chosen.contains($0.id) }) { $0.like! }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 240), spacing: 12)], alignment: .leading, spacing: 16) {
                    Section {
                        ForEach(final, id: \.self) { id in
                            if let c = cells[id] {
                                PickTile(cell: c, reasons: reasons(picks[id]), action: .remove) { toggle(id, on: false) } more: {
                                    if let near = alike[id] { AlikeButton(near: near.compactMap { cells[$0.id] }) { toggle($0, on: true) } swap: { toggle(id, on: false); toggle($0, on: true) } }
                                }
                            }
                        }
                    } header: { header("入选 \(final.count) 张", shortfall(preview)) }

                    let out = preview.picks.filter { removed.contains($0.id) }
                    if !out.isEmpty { section("你移出的", out.map(\.id)) }
                    ForEach(PickReason.left, id: \.code) { r in
                        let ids = preview.left.filter { $0.why == r.code && !chosen.contains($0.id) }.map(\.id)
                        if !ids.isEmpty { LeftSection(title: r.title, ids: ids, cells: cells) { toggle($0, on: true) } }
                    }
                    ForEach(PickReason.skipped, id: \.code) { r in
                        let ids = preview.skipped.filter { $0.why == r.code && !chosen.contains($0.id) }.map(\.id)
                        if !ids.isEmpty { LeftSection(title: "未参与: \(r.title)", ids: ids, cells: cells, canAdd: r.code != "trashed") { toggle($0, on: true) } }
                    }
                }
                .padding(16)
            }
            .opacity(isOutdated ? 0.5 : 1)
        } else {
            ProgressView("正在挑选…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func section(_ title: String, _ ids: [Int64]) -> some View {
        LeftSection(title: title, ids: ids, cells: cells) { toggle($0, on: true) }
    }

    private func header(_ title: String, _ note: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reasons(_ p: PickPreview.Pick?) -> [String] {
        p.map { p in p.why.map { PickReason.title($0, person: p.person) } } ?? ["手动加入"]
    }

    /// 张数为什么与要求的不同, 以及哪些照片没有参与
    private func shortfall(_ p: PickPreview) -> String? {
        var parts: [String] = []
        let want = byPercent ? p.target : max(1, count), kept = p.picks.count { $0.why.contains("kept") }
        if kept > 0 { parts.append("含你已选中的 \(kept) 张" + (kept > want ? ", 已超过 \(want) 张, 没有再添加" : "")) }
        if p.picks.count < want {
            let blocked = Set(p.left.map(\.why))
            var hints: [String] = []
            if !flawed, blocked.contains("flawed") { hints.append("允许补足有瑕疵的") }
            if blocked.contains("burst") { hints.append("提高每组连拍的上限") }
            parts.append("只找到 \(p.picks.count) 张合适的" + (hints.isEmpty ? "" : ", 可以" + hints.joined(separator: "或")))
        }
        let rejected = p.left.count { $0.why == "rejected" }
        if rejected > 0 { parts.append("你已淘汰的 \(rejected) 张不参与") }
        if !p.skipped.isEmpty { parts.append("\(p.skipped.count) 张没有分析结果, 未参与, 列在最后") }
        if people, p.everyone > 0 { parts.append("自动入选的照片里出现了 \(p.people) / \(p.everyone) 位人物") }
        return parts.isEmpty ? nil : parts.joined(separator: "。") + "。"
    }

    private func toggle(_ id: Int64, on: Bool) {
        if on {
            removed.remove(id)
            if !auto.contains(where: { $0.id == id }) { added.insert(id) }
        } else {
            added.remove(id)
            removed.insert(id)
        }
    }

    // MARK: 应用

    private func output(_ final: [Int64]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 20) {
                Toggle("标记为选中", isOn: $flags)
                Toggle("放入新相簿", isOn: $toAlbum)
                TextField("相簿名称", text: $album).frame(width: 200).disabled(!toAlbum)
                Spacer(minLength: 0)
                Toggle("其余标记为淘汰 (\(rest(final).count) 张)", isOn: $rejectsRest)
                    .help("只标记, 不会删除照片。没有分析结果的照片不会被标记")
            }
            Text("你已经标记过的照片不会改动; 不会删除任何照片。应用后可用 ⌘Z 一次撤销。").font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
    }

    /// 可以标为淘汰的: 参与了挑选、没入选、也没有手动标记过
    private func rest(_ final: [Int64]) -> [Int64] {
        guard let preview else { return [] }
        let chosen = Set(final)
        let out = preview.left.filter { $0.why != "rejected" }.map(\.id) + preview.picks.filter { !$0.why.contains("kept") }.map(\.id)
        return out.filter { !chosen.contains($0) }
    }

    private func compute() async {
        let asked = query
        // 连续改数字时只算最后一次
        if preview != nil { try? await Task.sleep(for: .seconds(0.25)) }
        guard !Task.isCancelled else { return }
        do {
            let p = try await Catalog.shared.choosePicks(from: scope, asked.options)
            guard !Task.isCancelled, asked == query else { return }
            // 换到更小的范围后, 范围外手动加入的不再算数
            added.formIntersection(scope)
            (preview, previewed, failure) = (p, asked, nil)
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }

    private func apply(_ final: [Int64]) {
        applying = true
        let plan = PickPlan(picks: final, flag: flags, album: albumName, rejects: rejectsRest ? rest(final) : [])
        Task {
            do {
                try await store.applyPicks(plan)
                dismiss()
            } catch { applyFailure = error.localizedDescription }
            applying = false
        }
    }
}

/// 落选的一类, 默认收起
private struct LeftSection: View {
    let title: String
    let ids: [Int64]
    let cells: [Int64: AssetCell]
    var canAdd = true
    let add: (Int64) -> Void
    @State private var expanded = false

    var body: some View {
        Section {
            if expanded {
                ForEach(ids, id: \.self) { id in
                    if let c = cells[id] { PickTile(cell: c, reasons: IssueStyle.of(c.issues).map(\.title), action: canAdd ? .add : nil) { add(id) } more: {} }
                }
            }
        } header: {
            Button { expanded.toggle() } label: {
                Label("\(title) · \(ids.count) 张", systemImage: expanded ? "chevron.down" : "chevron.right").font(.headline)
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "已展开" : "已收起")
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct PickTile<More: View>: View {
    enum Action { case add, remove }
    let cell: AssetCell
    let reasons: [String]
    let action: Action?
    let perform: () -> Void
    @ViewBuilder let more: More

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ThumbnailView(id: cell.id, version: cell.version, isEdited: cell.isEdited, pixel: 512)
                .frame(maxWidth: .infinity)
                .frame(height: 130)
                .accessibilityElement()
                .accessibilityLabel(([PhotoItemView.describe(cell)] + reasons).joined(separator: ", "))
                .accessibilityAddTraits(.isImage)
                .overlay(alignment: .topTrailing) {
                    if let action {
                        Button(action == .add ? "加入" : "移出", systemImage: action == .add ? "plus.circle.fill" : "xmark.circle.fill", action: perform)
                            .labelStyle(.iconOnly).buttonStyle(.plain).font(.title2)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, action == .add ? .green : .gray)
                            .padding(4)
                            .help(action == .add ? "加入入选" : "移出入选")
                            .accessibilityLabel("\(action == .add ? "加入" : "移出") \(cell.taken.formatted(date: .abbreviated, time: .standard)) 的照片")
                    }
                }
            Text(reasons.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(reasons.joined(separator: " · ")).accessibilityHidden(true)
            HStack {
                if cell.isAnalyzed { Text("AI \(Int((cell.score * 100).rounded()))").font(.caption).monospacedDigit().foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                more
            }
        }
    }
}

/// 「相近的 n 张」: 看看哪些因为相近而落选, 可以加入或替换
private struct AlikeButton: View {
    let near: [AssetCell]
    let add: (Int64) -> Void
    let swap: (Int64) -> Void
    @State private var open = false

    var body: some View {
        Button("相近 \(near.count) 张") { open = true }
            .font(.caption).buttonStyle(.borderless)
            .help("因为与这张相近而没有入选")
            .accessibilityLabel("查看因相近而未入选的 \(near.count) 张")
            .popover(isPresented: $open) {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
                        ForEach(near) { c in
                            PickTile(cell: c, reasons: IssueStyle.of(c.issues).map(\.title), action: .add) { add(c.id) } more: {
                                Button("换成这张") { open = false; swap(c.id) }.font(.caption).buttonStyle(.borderless)
                            }
                        }
                    }
                    .padding(16)
                }
                .frame(width: 420, height: near.count > 2 ? 420 : 220)
            }
    }
}
