import AppKit
import Observation
import SwiftUI

enum SidebarItem: Hashable {
    case scope(AssetScope)
    case people
    case tag(String)
}

/// 图库界面的唯一状态源。所有写操作先乐观更新内存, 再落库, 连续按键不等数据库。
@MainActor @Observable
final class LibraryStore {
    static let shared = LibraryStore()

    // MARK: 状态

    var filter = AssetFilter() {
        didSet {
            guard filter != oldValue else { return }
            // 打字时防抖, 其余筛选立即生效
            scheduleReload(after: filter.text == oldValue.text ? 0 : 0.2)
        }
    }
    private(set) var cells: [AssetCell] = []
    /// cells 每次变化 +1, 网格据此判断是否需要更新, 避免比较十万个元素
    private(set) var revision = 0
    @ObservationIgnored private var indexOf: [Int64: Int] = [:]

    var selection: Set<Int64> = []
    var focused: Int64?
    private(set) var counts: LibraryCounts?
    private(set) var people: [Person] = []
    private(set) var albums: [Album] = []
    private(set) var tags: [TagCount] = []
    private(set) var hasLoaded = false

    var openAsset: Int64? {
        didSet {
            guard let id = openAsset else { isEditing = false; return }
            focused = id
            selection = [id]
        }
    }
    var isEditing = false
    var isCulling = false
    var isComparing = true
    var isZoomedToFace = false
    var copiedEdit: Edit?

    var sidebar: SidebarItem? = .scope(.all) {
        didSet { applySidebar() }
    }

    var showImport = false
    var showExport = false
    var showPicker = false
    var pendingImport: [URL] = []
    var errorMessage: String? { didSet { if errorMessage == nil { errorTitle = Self.failed } } }
    private(set) var errorTitle = LibraryStore.failed
    private static let failed = "无法完成操作"
    /// 批量任务进度 (完成数, 总数, 标题)
    var batch: (done: Int, total: Int, title: String)?
    @ObservationIgnored private var batchTask: Task<Void, Never>?

    var gridSize = UserDefaults.standard.object(forKey: "gridSize") as? Double ?? 170 {
        didSet {
            // @Observable 下在 didSet 里赋值会再次进入 didSet, 只在越界时改一次
            let clamped = min(420, max(80, gridSize))
            guard clamped == gridSize else { gridSize = clamped; return }
            UserDefaults.standard.set(gridSize, forKey: "gridSize")
        }
    }
    var strictness = UserDefaults.standard.object(forKey: "cullStrictness") as? Double ?? 0.5 {
        didSet { UserDefaults.standard.set(strictness, forKey: "cullStrictness") }
    }
    var autoAdvance = UserDefaults.standard.object(forKey: "autoAdvance") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoAdvance, forKey: "autoAdvance") }
    }

    /// 每次操作自成一步。系统默认按「事件」分组, 应用在后台或操作异步完成时, 前后两步会并成一步
    @ObservationIgnored let undoManager = {
        let m = UndoManager()
        m.groupsByEvent = false
        return m
    }()
    private func undoStep(_ name: String, _ back: @escaping @MainActor (LibraryStore) -> Void) {
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { store in MainActor.assumeIsolated { back(store) } }
        undoManager.setActionName(name)
        undoManager.endUndoGrouping()
    }
    /// 正从网格拖出的照片; 侧栏相簿据此接收, 主窗口据此忽略自己拖出的文件
    @ObservationIgnored var draggedIDs: [Int64] = []
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var changeTask: Task<Void, Never>?
    @ObservationIgnored private var observer: NSObjectProtocol?
    /// 乐观更新与重新查询的先后关系: 有未落库的标记, 或查询期间又有标记时, 查询结果作废重来
    @ObservationIgnored private var pendingWrites = 0
    @ObservationIgnored private var writeGeneration = 0
    @ObservationIgnored private var reloadSequence = 0
    @ObservationIgnored private var appliedSequence = 0

    private init() {
        observer = NotificationCenter.default.addObserver(forName: Catalog.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LibraryStore.shared.catalogChanged() }
        }
    }

    // MARK: 载入

    private func scheduleReload(after delay: Double) {
        reloadTask?.cancel()
        reloadTask = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    /// 分析期间通知很密, 固定节奏刷新而不是不断推迟
    private func catalogChanged() {
        guard changeTask == nil else { return }
        changeTask = Task {
            try? await Task.sleep(for: .seconds(0.25))
            changeTask = nil
            await reload()
        }
    }

    func reload() async {
        let f = filter
        let generation = writeGeneration
        reloadSequence += 1
        let sequence = reloadSequence
        do {
            async let c = Catalog.shared.cells(f)
            async let n = Catalog.shared.counts()
            async let p = Catalog.shared.people()
            async let a = Catalog.shared.albums()
            async let t = Catalog.shared.tags(limit: 40)
            let (cells, counts, people, albums, tags) = try await (c, n, p, a, t)
            guard f == filter, !Task.isCancelled, sequence > appliedSequence else { return }
            guard pendingWrites == 0, generation == writeGeneration else { return catalogChanged() }
            appliedSequence = sequence
            setCells(cells)
            (self.counts, self.people, self.albums, self.tags) = (counts, people, albums, tags)
            hasLoaded = true
        } catch is CancellationError {
        } catch {
            hasLoaded = true
            present(error)
        }
    }

    /// 撤销标记后要回到的照片当时不在列表里 (例如在「待选」里撤销淘汰): 等它重新出现。期间换过位置或照片就不再跳回
    private struct Place: Equatable { let sidebar: SidebarItem?, filter: AssetFilter, open: Int64?, isEditing: Bool, focused: Int64?, selection: Set<Int64> }
    private var place: Place { Place(sidebar: sidebar, filter: filter, open: openAsset, isEditing: isEditing, focused: focused, selection: selection) }
    @ObservationIgnored private var comeback: (id: Int64, from: Place)?

    private func setCells(_ new: [AssetCell]) {
        let oldIndex = focused.flatMap { indexOf[$0] }
        if new != cells {
            cells = new
            indexOf = Dictionary(uniqueKeysWithValues: new.enumerated().map { ($1.id, $0) })
            revision += 1
        }
        // 有未落库的标记时查询结果不会用到这里, 所以第一次刷新就能定下来
        if let c = comeback {
            comeback = nil
            if indexOf[c.id] != nil, c.from == place { focus(c.id) }
        }
        let kept = selection.filter { indexOf[$0] != nil }
        if kept != selection { selection = kept }
        // 焦点照片离开了当前筛选 (例如在「待选」里标记后): 停在原位置的下一张
        if let f = focused, indexOf[f] == nil, openAsset == nil {
            focused = cells.isEmpty ? nil : cells[min(oldIndex ?? 0, cells.count - 1)].id
            if let f = focused { selection = [f] }
        }
        // 选片时换到别的列表: 从第一张没标记的开始, 不留空白画面
        if isCulling, openAsset == nil, focused == nil, let c = cells.first(where: { $0.flag == .none }) ?? cells.first { focus(c.id) }
    }

    func cell(_ id: Int64?) -> AssetCell? { id.flatMap { indexOf[$0] }.map { cells[$0] } }
    func index(_ id: Int64?) -> Int? { id.flatMap { indexOf[$0] } }

    /// 当前操作对象: 单张视图/选片时是焦点照片, 网格里是选区
    var targets: [Int64] {
        if let openAsset { return [openAsset] }
        if isCulling { return focused.map { [$0] } ?? [] }
        return cells.lazy.map(\.id).filter(selection.contains)
    }

    private func applySidebar() {
        openAsset = nil
        var f = filter
        f.tag = ""
        switch sidebar {
        case .scope(let s):
            f.scope = s
            if s == .trash { isCulling = false }
        case .tag(let t): f.scope = .all; f.tag = t
        case .people, nil:
            // 网格不在画面上, 不留看不见的选区给快捷键
            (isCulling, selection, focused) = (false, [], nil)
            return
        }
        if f != filter {
            selection = []
            focused = nil
        }
        filter = f
    }

    var title: String {
        switch sidebar {
        case .people, nil: return "人物"
        case .tag(let t): return TagNames.localized(t)
        case .scope(let s):
            switch s {
            case .all: return "图库"
            case .favorites: return "收藏"
            case .picks: return "已选"
            case .rejects: return "淘汰"
            case .unreviewed: return "待选"
            case .edited: return "已编辑"
            case .trash: return "废纸篓"
            case .batch: return "最近导入"
            case .group: return "连拍"
            case .album(let id): return albums.first { $0.id == id }?.name ?? "相簿"
            case .person(let id): return people.first { $0.id == id }?.name ?? "未命名人物"
            }
        }
    }

    // MARK: 导航

    func step(_ delta: Int) {
        guard !cells.isEmpty else { return }
        let i = index(focused).map { min(max($0 + delta, 0), cells.count - 1) } ?? 0
        focus(cells[i].id)
    }

    func focus(_ id: Int64) {
        guard focused != id else { return }
        focused = id
        selection = [id]
        if openAsset != nil { openAsset = id }
    }

    /// 选片时上下键: 跳到前一组/后一组 (单张自成一组)
    func stepGroup(_ delta: Int) {
        guard let i = index(focused) else { return step(0) }
        let g = cells[i].group
        var j = i + delta
        while cells.indices.contains(j), g != 0, cells[j].group == g { j += delta }
        if cells.indices.contains(j) { focus(cells[j].id) }
    }

    /// 焦点照片所在的连拍组 (按当前排序, 只含相邻的)
    var focusedGroup: [AssetCell] {
        guard let i = index(focused) else { return [] }
        let g = cells[i].group
        guard g != 0 else { return [cells[i]] }
        var (a, b) = (i, i)
        while a > 0, cells[a - 1].group == g { a -= 1 }
        while b + 1 < cells.count, cells[b + 1].group == g { b += 1 }
        return Array(cells[a...b])
    }

    // MARK: 标记 (带撤销)

    private struct Marks { var rating: Int; var flag: Flag; var favorite: Bool }

    func mark(_ ids: [Int64]? = nil, rating: Int? = nil, flag: Flag? = nil, favorite: Bool? = nil, advance: Bool = false) {
        let ids = ids ?? targets
        guard !ids.isEmpty else { NSSound.beep(); return }
        let next = advance && autoAdvance && ids.count == 1 ? index(ids[0]).flatMap { cells.indices.contains($0 + 1) ? cells[$0 + 1].id : nil } : nil
        let old = ids.compactMap { id in cell(id).map { (id, Marks(rating: $0.rating, flag: $0.flag, favorite: $0.isFavorite)) } }
        let new = old.map { id, m in (id, Marks(rating: rating ?? m.rating, flag: flag ?? m.flag, favorite: favorite ?? m.favorite)) }
        registerUndo(flag != nil ? "标记" : rating != nil ? "评分" : "收藏", restoring: old, from: new)
        updateLocally(ids) {
            if let rating { $0.rating = rating }
            if let flag { $0.flag = flag }
            if let favorite { $0.isFavorite = favorite }
        }
        if let next { focus(next) }
        write { try await Catalog.shared.mark(ids, rating: rating, flag: flag, favorite: favorite) }
    }

    func toggleFavorite() {
        let ids = targets
        mark(ids, favorite: !ids.allSatisfy { cell($0)?.isFavorite == true })
    }

    /// 改动前后的标记都在操作时记下: 撤销时照片可能已不在当前列表里, 读不到
    private func registerUndo(_ name: String, restoring old: [(Int64, Marks)], from new: [(Int64, Marks)]) {
        guard !old.isEmpty else { return }
        undoStep(name) { $0.restore(old, from: new, name: name) }
    }

    private func restore(_ marks: [(Int64, Marks)], from current: [(Int64, Marks)], name: String) {
        registerUndo(name, restoring: current, from: marks)
        // 按相同取值合并, 撤销大批量标记时只写几次库
        var groups: [String: (Marks, [Int64])] = [:]
        for (id, m) in marks { groups["\(m.rating)|\(m.flag.rawValue)|\(m.favorite)", default: (m, [])].1.append(id) }
        for (m, ids) in groups.values {
            updateLocally(ids) { ($0.rating, $0.flag, $0.isFavorite) = (m.rating, m.flag, m.favorite) }
        }
        write {
            for (m, ids) in groups.values { try await Catalog.shared.mark(ids, rating: m.rating, flag: m.flag, favorite: m.favorite) }
        }
        guard marks.count == 1, sidebar != .people, sidebar != nil else { return }
        let id = marks[0].0
        if index(id) != nil { focus(id) } else { comeback = (id, place) }
    }

    private func updateLocally(_ ids: [Int64], _ change: (inout AssetCell) -> Void) {
        for id in ids { if let i = indexOf[id] { change(&cells[i]) } }
        revision += 1
    }

    /// 已乐观更新过的写入
    private func write(_ work: @escaping @MainActor () async throws -> Void) {
        (pendingWrites, writeGeneration) = (pendingWrites + 1, writeGeneration + 1)
        change {
            defer { self.pendingWrites -= 1; self.writeGeneration += 1 }
            try await work()
        }
    }

    func trash(_ ids: [Int64]? = nil, restore: Bool = false) {
        let ids = ids ?? targets
        guard !ids.isEmpty else { return }
        if let o = openAsset, ids.contains(o) {
            let i = index(o) ?? 0
            let rest = cells.filter { !ids.contains($0.id) }
            openAsset = rest.isEmpty ? nil : rest[min(i, rest.count - 1)].id
        }
        setTrashed(ids, !restore)
    }

    private func setTrashed(_ ids: [Int64], _ value: Bool) {
        undoStep(value ? "移到废纸篓" : "恢复") { $0.setTrashed(ids, !value) }
        change { try await Catalog.shared.mark(ids, trashed: value) }
    }

    func deletePermanently(_ ids: [Int64], moveFiles: Bool) {
        selection.subtract(ids)
        undoManager.removeAllActions(withTarget: self) // 记录已删除, 之前的标记无从撤销
        change { try await Catalog.shared.remove(ids, moveFilesToTrash: moveFiles) }
    }

    /// 接受 AI 建议: 只作用于尚未人工标记的照片。
    func acceptSuggestions(_ ids: [Int64]? = nil) {
        let scope = ids.map { $0.compactMap { cell($0) } } ?? cells
        let hit = scope.filter { $0.flag == .none && $0.suggestion != .none }
        guard !hit.isEmpty else { return }
        registerUndo("接受 AI 建议", restoring: hit.map { ($0.id, Marks(rating: $0.rating, flag: $0.flag, favorite: $0.isFavorite)) },
                     from: hit.map { ($0.id, Marks(rating: $0.rating, flag: $0.suggestion, favorite: $0.isFavorite)) })
        let ids = hit.map(\.id)
        updateLocally(ids) { $0.flag = $0.suggestion }
        write { try await Catalog.shared.acceptSuggestions(ids) }
    }

    /// 应用自动选图。标记与相簿合为一步撤销。与其他修改一起排队
    func applyPicks(_ plan: PickPlan) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            change {
                do {
                    let applied = Later(try await Catalog.shared.applyPicks(plan))
                    self.undoStep("自动选图") { $0.undoPicks(plan, applied) }
                    done.resume()
                } catch { done.resume(throwing: error) } // 由选图面板显示
            }
        }
    }
    private func undoPicks(_ plan: PickPlan, _ applied: Later<AppliedPicks>) {
        undoStep("自动选图") { $0.redoPicks(plan, applied) }
        change {
            guard let a = applied.value else { return }
            try await Catalog.shared.undoPicks(a)
            applied.value = nil
            // 正看着的相簿随撤销消失时回到图库
            if case .scope(.album(let id)) = self.sidebar, id == a.album, let all = try? await Catalog.shared.albums(), !all.contains(where: { $0.id == id }) { self.sidebar = .scope(.all) }
        }
    }
    private func redoPicks(_ plan: PickPlan, _ applied: Later<AppliedPicks>) {
        undoStep("自动选图") { $0.undoPicks(plan, applied) }
        change { if applied.value == nil { applied.value = try await Catalog.shared.applyPicks(plan) } } // 上一步撤销失败时标记还在, 不重复应用
    }
    /// 撤销闭包必须同步登记下一步, 而它要用的状态稍后才有。读写都排在 change 的队列里, 用到时一定已经填好
    private final class Later<T> {
        var value: T?
        init(_ v: T? = nil) { value = v }
    }

    /// 连拍中保留焦点这张, 其余淘汰
    func keepOnlyFocused() {
        let g = focusedGroup
        guard g.count > 1, let f = focused else { return mark(flag: .pick, advance: true) }
        let rest = g.map(\.id).filter { $0 != f }
        undoManager.beginUndoGrouping()
        mark(rest, flag: .reject)
        mark([f], flag: .pick)
        undoManager.endUndoGrouping()
        undoManager.setActionName("只留这张")
        if autoAdvance { stepGroup(1) }
    }

    func judge() {
        let s = Float(strictness)
        change { try await Catalog.shared.judge(strictness: s) }
    }

    // MARK: 相簿与人物

    func createAlbum(_ name: String, with ids: [Int64] = []) {
        change {
            let id = try await Catalog.shared.createAlbum(name)
            if !ids.isEmpty { try await Catalog.shared.add(ids, toAlbum: id) }
        }
    }
    func add(_ ids: [Int64], toAlbum id: Int64) { changeAlbum("添加到相簿", id, ids, adding: true) }
    func removeFromAlbum() {
        guard case .album(let id) = filter.scope else { return }
        changeAlbum("从相簿移除", id, targets, adding: false)
    }

    func deleteAlbum(_ id: Int64) {
        if sidebar == .scope(.album(id)) { sidebar = .scope(.all) }
        change {
            try await Catalog.shared.deleteAlbum(id)
            self.albumLives[id, default: 0] += 1
        }
    }
    /// 各编号的相簿删除过几次。编号会重复使用, 撤销时据此认出已不是原来那个
    @ObservationIgnored private var albumLives: [Int64: Int] = [:]

    /// 只登记真正加入或移出的照片: 撤销添加时, 原本就在相簿里的不会被移走
    private func changeAlbum(_ name: String, _ album: Int64, _ ids: [Int64], adding: Bool) {
        guard !ids.isEmpty else { return }
        change {
            let life = self.albumLives[album, default: 0]
            let before = try await self.members(of: album)
            if adding { try await Catalog.shared.add(ids, toAlbum: album) } else { try await Catalog.shared.remove(ids, fromAlbum: album) }
            let hit = Array(before.symmetricDifference(try await self.members(of: album)))
            if !hit.isEmpty { self.undoStep(name) { $0.revertAlbum(name, album, life, hit, adding: !adding) } }
        }
    }
    private func revertAlbum(_ name: String, _ album: Int64, _ life: Int, _ ids: [Int64], adding: Bool) {
        undoStep(name) { $0.revertAlbum(name, album, life, ids, adding: !adding) }
        change {
            // 相簿已删除: 编号可能已给了新相簿, 不能只看还在不在
            guard life == self.albumLives[album, default: 0], try await Catalog.shared.albums().contains(where: { $0.id == album }) else { return }
            if adding { return try await Catalog.shared.add(ids, toAlbum: album) }
            let before = try await self.members(of: album)
            try await Catalog.shared.remove(ids, fromAlbum: album)
            // 移出 RAW 会带走同名 JPEG, 原本就在相簿里的放回去
            let extra = before.subtracting(try await self.members(of: album)).subtracting(ids)
            if !extra.isEmpty { try await Catalog.shared.add(Array(extra), toAlbum: album) }
        }
    }
    /// 相簿里的全部照片, 含合并显示时隐藏的同名 JPEG
    private func members(of album: Int64) async throws -> Set<Int64> {
        var f = AssetFilter()
        (f.scope, f.pairs) = (.album(album), false)
        return Set(try await Catalog.shared.cells(f).map(\.id))
    }

    /// 「更正人脸」正在处理的照片
    struct FaceTarget: Identifiable { let id: Int64 }
    var faceTarget: FaceTarget?
    func correctFaces() { if let id = openAsset ?? focused ?? targets.first { faceTarget = FaceTarget(id: id) } }

    /// 所选照片里没有此人: 移出, 之后自动分组不会再放回来
    func removeFromPerson() {
        guard case .person(let id) = filter.scope else { return }
        let ids = targets
        guard !ids.isEmpty else { return }
        changePeople("移出人物") { try await Catalog.shared.removeFaces(of: id, in: ids) }
    }

    /// 改动人物归属并登记撤销。work 返回操作前的状态
    func changePeople(_ name: String, _ work: @escaping @MainActor () async throws -> String) {
        change {
            let before = Later(try await work())
            self.undoStep(name) { $0.restorePeople(name, before) }
        }
    }
    private func restorePeople(_ name: String, _ from: Later<String>) {
        let back = Later<String>()
        undoStep(name) { $0.restorePeople(name, back) }
        change { if let s = from.value { back.value = try await Catalog.shared.restorePeople(s) } }
    }

    // MARK: 编辑同步与批处理

    func copyEdit() {
        if isEditing, let s = EditSession.current { return s.copyEdit() }
        guard let id = focused ?? targets.first else { return }
        change { self.copiedEdit = try await Catalog.shared.edit(for: id) }
    }

    func pasteEdit() {
        if openAsset != nil, let s = EditSession.current { return s.pasteEdit() }
        guard let look = copiedEdit else { return }
        runBatch("粘贴编辑", ids: targets) { _, old in old.applyingLook(of: look) }
    }

    func resetEdits() {
        if openAsset != nil, let s = EditSession.current { return s.resetEdit() }
        runBatch("还原编辑", ids: targets) { _, _ in .neutral }
    }

    func autoAdjust(beauty: Bool) {
        if openAsset != nil, let s = EditSession.current { return beauty ? s.autoBeauty() : s.autoAdjust() }
        runBatch(beauty ? "自动美颜" : "自动调整", ids: targets) { id, old in
            guard let d = try await Catalog.shared.detail(id) else { return old }
            let src = try await RawDecoder.shared.source(id: id, path: d.path, edit: old, maxPixel: 1024)
            if beauty { await RawDecoder.shared.prepareRetouch(src, id: id) }
            let report = try await AutoAdjust.analyze(src, id: id)
            var e = old
            if beauty {
                if let b = report.beauty { e.beauty = b.scaled(BeautyLevel.current) }
            } else {
                e.merge(report.tone)
            }
            return e
        }
    }

    /// 逐张计算新编辑并保存, 完成后整批可撤销。
    private func runBatch(_ title: String, ids: [Int64], _ transform: @escaping @Sendable (Int64, Edit) async throws -> Edit) {
        guard !ids.isEmpty, batchTask == nil else { return NSSound.beep() }
        batch = (0, ids.count, title)
        batchTask = Task {
            var (old, failed) = ([(Int64, Edit)](), 0)
            await changes?.value
            await EditSession.waitForSaves()
            for (n, id) in ids.enumerated() {
                if Task.isCancelled { break }
                do {
                    let before = try await Catalog.shared.edit(for: id)
                    let after = try await transform(id, before)
                    if after != before {
                        try await Catalog.shared.saveEdit(after.isNeutral ? nil : after, for: [id])
                        old.append((id, before))
                    }
                } catch is CancellationError { break } catch { failed += 1 }
                batch = (n + 1, ids.count, title)
            }
            (batch, batchTask) = (nil, nil)
            if !old.isEmpty { registerEditUndo(title, old) }
            if failed > 0 { errorMessage = "\(title): \(failed) 张照片处理失败, 其余已完成。" }
        }
    }
    func cancelBatch() { batchTask?.cancel() }

    func registerEditUndo(_ name: String, _ edits: [(Int64, Edit)]) {
        let box = Box(edits)
        undoStep(name) { $0.restoreEdits(name, box) }
    }
    /// 撤销闭包必须同步登记重做, 而当前值要异步读出, 所以先交出盒子。取用也排在队列里, 那时一定已经填好
    private final class Box {
        var edits: [(Int64, Edit)]
        init(_ e: [(Int64, Edit)] = []) { edits = e }
    }
    private func restoreEdits(_ name: String, _ from: Box) {
        let box = Box()
        undoStep(name) { $0.restoreEdits(name, box) }
        change {
            await EditSession.waitForSaves()
            for (id, e) in from.edits {
                // 正打开的照片由会话改, 画面立即更新, 也不会被会话里的旧编辑覆盖回来
                if let s = EditSession.current, s.assetID == id, s.isLoaded {
                    box.edits.append((id, s.edit))
                    s.replace(e)
                    continue
                }
                let now = try await Catalog.shared.edit(for: id)
                box.edits.append((id, now))
                try await Catalog.shared.saveEdit(e.isNeutral ? nil : e, for: [id])
            }
        }
    }

    // MARK: 文件

    func revealInFinder() {
        let ids = targets
        perform {
            var urls: [URL] = []
            for id in ids.prefix(50) { if let d = try await Catalog.shared.detail(id) { urls.append(URL(filePath: d.path)) } }
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    func beginImport(_ urls: [URL] = []) {
        pendingImport = urls
        showImport = true
    }

    // MARK: 错误

    func perform(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await work() } catch is CancellationError {} catch {
                present(error)
                await reload() // 乐观更新可能与库不一致, 以数据库为准
            }
        }
    }

    @ObservationIgnored private var changes: Task<Void, Never>?
    /// 修改图库的操作按发起顺序逐个执行: 否则连按撤销与重做时, 后一步会读到前一步写了一半的结果
    func change(_ work: @escaping @MainActor () async throws -> Void) {
        let previous = changes
        changes = Task {
            await previous?.value
            do { try await work() } catch is CancellationError {} catch {
                present(error)
                await reload()
            }
        }
    }

    func present(_ error: Error) {
        // EditorMessage 是给用户的提示, 不是故障
        errorTitle = error is EditorMessage ? "提示" : Self.failed
        errorMessage = error.localizedDescription
    }
    func inform(_ title: String, _ text: String) { (errorTitle, errorMessage) = (title, text) }

    /// 原文件被移动后, 让用户指出新的文件夹
    func findMissing() {
        let p = NSOpenPanel()
        (p.canChooseDirectories, p.canChooseFiles, p.prompt) = (true, false, "查找")
        p.message = "选择照片现在所在的文件夹 (含子文件夹), 会按文件名、大小与拍摄时间找回, 编辑与评分保持不变。"
        guard p.runModal() == .OK, let u = p.url else { return }
        perform {
            let r = try await Catalog.shared.relocateMissing(in: u)
            let unsure = r.unsure > 0 ? "\n\n其中 \(r.unsure) 张有同名文件, 但无法确定是不是同一张, 没有改动。可以选择更具体的文件夹再试。" : ""
            self.inform("查找完成", r.found + r.missing == 0 ? "没有丢失的照片。" : "找回 \(r.found) 张, 仍缺少 \(r.missing) 张。" + unsure)
            AnalysisQueue.shared.start() // 之前读不到的照片补分析
        }
    }

    // MARK: 键盘 (左手区: P/X/U 标记, 1–5 评分, 空格/回车)

    /// 返回 true 表示已处理。编辑状态与文字输入时不拦截。
    func handleKey(_ e: NSEvent) -> Bool {
        guard !isEditing, !showImport, !showExport, !showPicker, errorMessage == nil,
              let window = e.window, !(window is NSPanel), window.sheetParent == nil, window.attachedSheet == nil,
              window.identifier?.rawValue.contains("Settings") != true, window.identifier?.rawValue.contains("shortcuts") != true,
              !(window.firstResponder is NSText),
              e.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if sidebar == .people || sidebar == nil { return false }
        let single = openAsset != nil || isCulling
        switch e.keyCode {
        case 123 where single: step(-1)
        case 124 where single: step(1)
        case 126 where isCulling && openAsset == nil: stepGroup(-1)
        case 125 where isCulling && openAsset == nil: stepGroup(1)
        case 49: // 空格
            if openAsset != nil { openAsset = nil } else if let f = focused { openAsset = f } else { return false }
        case 36, 76: // 回车
            if openAsset != nil { isEditing = true } else if let f = focused { openAsset = f } else { return false }
        case 53: // Esc
            if openAsset != nil { openAsset = nil } else if isCulling { isCulling = false } else { return false }
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "p": mark(flag: .pick, advance: true)
            case "x": mark(flag: .reject, advance: true)
            case "u": mark(flag: Flag.none, advance: true)
            case "k" where isCulling && openAsset == nil: keepOnlyFocused()
            case "g" where isCulling && openAsset == nil: isComparing.toggle()
            case "z" where isCulling && openAsset == nil: isZoomedToFace.toggle()
            case "f", ".": toggleFavorite()
            case let c? where c.count == 1 && "012345".contains(c): mark(rating: Int(c), advance: true)
            default: return false
            }
        }
        return true
    }
}

/// Vision 分类标签是英文标识符, 常见的给出中文。
enum TagNames {
    private static let map: [String: String] = [
        "people": "人物", "adult": "成人", "child": "儿童", "baby": "婴儿", "crowd": "人群", "portrait": "人像", "clothing": "服饰",
        "outdoor": "户外", "indoor": "室内", "sky": "天空", "blue_sky": "蓝天", "cloudy": "多云", "sunset_sunrise": "日出日落", "night_sky": "夜空", "moon": "月亮",
        "land": "陆地", "mountain": "山", "hill": "丘陵", "forest": "森林", "tree": "树木", "plant": "植物", "flower": "花", "grass": "草地", "foliage": "枝叶",
        "water": "水", "water_body": "水域", "ocean": "海", "beach": "海滩", "sand": "沙", "river": "河流", "lake": "湖", "waterfall": "瀑布", "snow": "雪", "ice": "冰",
        "animal": "动物", "mammal": "哺乳动物", "dog": "狗", "cat": "猫", "bird": "鸟", "fish": "鱼", "insect": "昆虫", "horse": "马",
        "food": "美食", "dessert": "甜点", "fruit": "水果", "drink": "饮品", "coffee": "咖啡", "tableware": "餐具",
        "structure": "建筑结构", "building": "建筑", "bridge": "桥", "street": "街道", "road": "道路", "cityscape": "城市", "skyscraper": "高楼", "house": "房屋",
        "vehicle": "交通工具", "car": "汽车", "bicycle": "自行车", "train": "火车", "airplane": "飞机", "boat": "船", "motorcycle": "摩托车",
        "furniture": "家具", "document": "文档", "screenshot": "截图", "art": "艺术", "sport": "运动", "concert": "演出", "wedding": "婚礼", "celebration": "庆祝",
        "necktie": "领带", "suit": "西装", "flag": "旗帜", "decoration": "装饰", "utensil": "器具", "spoon": "勺子", "plate": "盘子", "cup": "杯子", "rocket": "火箭",
        "wood": "木材", "jewelry": "首饰", "hat": "帽子", "eyeglasses": "眼镜", "sunglasses": "太阳镜", "footwear": "鞋", "dress": "连衣裙", "uniform": "制服", "costume": "戏服",
        "bottle": "瓶子", "bowl": "碗", "fork": "叉子", "knife": "刀", "tool": "工具", "container": "容器", "toy": "玩具", "book": "书", "sign": "标牌", "light": "灯光", "lamp": "灯具",
        "musical_instrument": "乐器", "guitar": "吉他", "piano": "钢琴", "stage": "舞台", "fireworks": "烟花", "flame": "火焰", "candle": "蜡烛", "balloon": "气球",
        "chair": "椅子", "table": "桌子", "bed": "床", "sofa": "沙发", "window": "窗", "door": "门", "stairs": "楼梯", "interior_room": "室内空间", "kitchen_room": "厨房", "bathroom_room": "浴室",
        "computer": "电脑", "phone": "手机", "camera": "相机", "printed_page": "印刷品", "handwriting": "手写", "map": "地图", "poster": "海报", "sculpture": "雕塑", "statue": "雕像",
        "tower": "塔", "church": "教堂", "temple": "寺庙", "castle": "城堡", "ruins": "遗迹", "monument": "纪念碑", "arch": "拱门", "tunnel": "隧道", "railroad": "铁路", "path": "小径", "trail": "步道",
        "park": "公园", "garden": "花园", "desert": "沙漠", "cliff": "悬崖", "rocks": "岩石", "cave": "洞穴", "island": "岛屿", "harbour": "港口", "pool": "泳池", "fountain": "喷泉",
        "rainbow": "彩虹", "fog": "雾", "storm": "风暴", "lightning": "闪电", "aurora": "极光", "sun": "太阳", "underwater": "水下", "shore": "岸边", "field": "田野", "agriculture": "农田",
        "adult_cat": "猫", "feline": "猫科", "canine": "犬科", "butterfly": "蝴蝶", "reptile": "爬行动物", "elephant": "大象", "cow": "牛", "sheep": "羊", "rabbit": "兔子", "zoo": "动物园",
        "meal": "正餐", "bread": "面包", "cake": "蛋糕", "vegetable": "蔬菜", "meat": "肉类", "seafood": "海鲜", "pizza": "披萨", "noodles": "面条", "rice": "米饭", "ice_cream": "冰淇淋",
        "tea_drink": "茶", "beer": "啤酒", "wine": "葡萄酒", "alcohol": "酒", "restaurant": "餐厅", "bar": "酒吧", "market": "市场", "store": "商店", "office": "办公室", "classroom": "教室",
        "soccer": "足球", "basketball": "篮球", "tennis": "网球", "swimming": "游泳", "skiing": "滑雪", "cycling": "骑行", "running": "跑步", "dancing": "舞蹈", "surfing": "冲浪",
        "bus": "公交车", "truck": "卡车", "aircraft": "航空器", "helicopter": "直升机", "watercraft": "船只", "sailboat": "帆船", "wheel": "车轮", "parade": "游行", "ceremony": "典礼", "graduation": "毕业",
        "bride": "新娘", "groom": "新郎", "bouquet": "花束", "christmas_tree": "圣诞树", "gift": "礼物", "textile": "织物", "material": "材质", "wood_processed": "木制品", "conveyance": "运载工具", "machine": "机械", "consumer_electronics": "电子产品",
    ]
    /// 搜索词 → 中文名里含有它的标识符。库里只存英文, 译名在查询时才换算, 改译名不必动数据库
    static func matches(in text: String) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for w in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            let tags = map.filter { $0.value.localizedStandardContains(w) }.keys.sorted()
            if !tags.isEmpty { out[w] = tags }
        }
        return out
    }
    static func localized(_ tag: String) -> String { map[tag] ?? tag.replacingOccurrences(of: "_", with: " ") }
}
