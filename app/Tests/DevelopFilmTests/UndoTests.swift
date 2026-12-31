@testable import DevelopFilm
import XCTest

/// 单张查看 (未进编辑) 时用快捷键改了编辑, ⌘Z 要能撤销
@MainActor
final class UndoTests: TestCase {
    func testPasteInViewerCanBeUndone() async throws {
        let store = LibraryStore.shared
        let d = try await importOne(TestData.small("burst-3.jpg"))
        await store.reload()
        store.openAsset = d.id
        let s = EditSession(assetID: d.id)
        s.open()
        defer { s.close(); store.openAsset = nil }
        await eventually("会话载入") { s.isLoaded && s.hasSource }

        var look = Edit.neutral
        look.exposure = 1
        store.copiedEdit = look
        store.pasteEdit()
        XCTAssertEqual(s.edit.exposure, 1)
        store.undoManager.undo()
        await eventually("撤销") { s.edit.exposure == 0 }
        store.undoManager.redo()
        await eventually("重做") { s.edit.exposure == 1 }

        // 离开这张之后仍能撤销, 直接写库
        await s.flush()?.value
        s.close()
        store.openAsset = nil
        store.undoManager.undo()
        try await eventually("离开后撤销") { try await Catalog.shared.edit(for: d.id).isNeutral }
    }
}

/// 「待选」里撤销标记, 以及相簿的增减。使用公用的隔离图库
@MainActor
final class StoreUndoTests: TestCase {
    private var store: LibraryStore { .shared }
    private var db: Catalog { .shared }
    private var token = ""
    private var shown: [Int64] { store.cells.map(\.id) }

    override func setUp() async throws {
        try await super.setUp()
        token = "undo" + UUID().uuidString.prefix(8)
        reset()
    }
    override func tearDown() async throws {
        reset()
        for scope in [AssetScope.all, .trash] {
            var f = AssetFilter()
            (f.scope, f.text, f.pairs) = (scope, token, false)
            let ids = try await db.cells(f).map(\.id)
            if !ids.isEmpty { try await db.remove(ids, moveFilesToTrash: false) }
        }
        for a in try await db.albums() where a.name.contains(token) { try await db.deleteAlbum(a.id) }
        await store.reload()
        try await super.tearDown()
    }
    private func reset() {
        store.undoManager.removeAllActions()
        store.sidebar = .scope(.all)
        (store.openAsset, store.isCulling, store.focused, store.selection, store.errorMessage) = (nil, false, nil, [], nil)
        store.filter = AssetFilter()
    }
    private func settle(_ what: String, _ ok: () -> Bool) async {
        await eventually(what, seconds: 8) { await store.reload(); return ok() }
    }
    /// 导入并显示在 scope 里, 顺序与返回值一致
    private func load(_ items: [[String: Any]], shows n: Int, in scope: AssetScope = .all) async throws -> [Int64] {
        _ = try await db.importItems(items)
        store.sidebar = .scope(scope)
        store.filter.pairs = true // 异步 setUp 早于偏好设置, reset() 读到的可能是上一个用例留下的值
        store.filter.text = token
        await settle("载入") { store.cells.count == n }
        return shown
    }
    private func photos(_ n: Int, in scope: AssetScope = .all) async throws -> [Int64] {
        try await load((0..<n).map { item("/\(token)/\(token)-\($0).jpg", taken: Double(1000 - $0)) }, shows: n, in: scope)
    }
    private func members(_ album: Int64) async throws -> Set<Int64> {
        var f = AssetFilter()
        (f.scope, f.pairs) = (.album(album), false)
        return Set(try await db.cells(f).map(\.id))
    }
    /// 修改按顺序执行, 后一个完成时前面的一定已完成
    private func drain() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in store.change { c.resume() } }
    }
    private func flag(_ id: Int64) async throws -> Flag? { try await db.detail(id)?.flag }

    // MARK: 待选

    func testUndoAndRedoAfterPhotoLeftUnreviewed() async throws {
        let i = try await photos(3, in: .unreviewed)
        store.focus(i[1])
        store.mark(flag: .reject, advance: true)
        await settle("淘汰后离开待选") { shown == [i[0], i[2]] }
        XCTAssertEqual(store.focused, i[2])

        store.undoManager.undo()
        await settle("撤销后回来") { shown == i }
        XCTAssertEqual(store.focused, i[1], "回到撤销的那张")
        XCTAssertEqual(store.selection, [i[1]])

        store.undoManager.redo()
        await settle("重做后又离开") { shown == [i[0], i[2]] }
        var f = try await flag(i[1])
        XCTAssertEqual(f, .reject)
        store.undoManager.undo()
        await settle("再次撤销") { shown == i }
        f = try await flag(i[1])
        XCTAssertEqual(f, Flag.none)
    }

    func testUndoDoesNotStealFocus() async throws {
        let i = try await photos(4, in: .unreviewed)
        store.focus(i[0])
        store.mark(flag: .reject, advance: true)
        await settle("离开待选") { shown == [i[1], i[2], i[3]] }
        store.undoManager.undo()
        store.focus(i[3]) // 刷新之前又选了别的
        await settle("撤销后回来") { shown == i }
        XCTAssertEqual(store.focused, i[3])
    }

    func testUndoAfterChangingScopeKeepsPlace() async throws {
        let i = try await photos(3, in: .unreviewed)
        store.focus(i[0])
        store.mark(flag: .reject, advance: true)
        await settle("离开待选") { shown == [i[1], i[2]] }
        store.undoManager.undo()
        store.sidebar = .scope(.all)
        await settle("全部照片") { store.filter.scope == .all && shown == i && store.cell(i[0])?.flag == Flag.none }
        XCTAssertNil(store.focused)
    }

    // MARK: 侧栏切换

    func testPeopleLeavesNoHiddenSelection() async throws {
        let i = try await photos(2)
        store.focus(i[0])
        store.sidebar = .people
        XCTAssertNil(store.focused)
        XCTAssertEqual(store.targets, [])
        store.trash()
        XCTAssertFalse(store.undoManager.canUndo)
    }

    func testCullingFocusesFirstUnmarkedAfterScopeChange() async throws {
        let i = try await photos(3)
        store.mark([i[0]], flag: .pick, favorite: true)
        store.mark([i[1]], favorite: true)
        store.isCulling = true
        store.sidebar = .scope(.favorites)
        await settle("收藏") { store.filter.scope == .favorites && shown == [i[0], i[1]] }
        XCTAssertEqual(store.focused, i[1])
        store.sidebar = .scope(.trash)
        XCTAssertFalse(store.isCulling, "废纸篓里不选片")
    }

    // MARK: 相簿

    func testAddToAlbumUndoKeepsExistingMembers() async throws {
        let i = try await photos(3)
        let a = try await db.createAlbum(token)
        try await db.add([i[0]], toAlbum: a)
        store.add([i[0], i[1]], toAlbum: a)
        await eventually("加入") { store.undoManager.canUndo }
        store.undoManager.undo()
        try await eventually("只移走新加的") { try await members(a) == [i[0]] }
        store.undoManager.redo()
        try await eventually("重做") { try await members(a) == [i[0], i[1]] }
    }

    func testAddingExistingMembersIsNotAStep() async throws {
        let i = try await photos(1)
        let a = try await db.createAlbum(token)
        try await db.add(i, toAlbum: a)
        store.add(i, toAlbum: a)
        await drain()
        XCTAssertFalse(store.undoManager.canUndo)
    }

    /// 相簿里原有 JPEG, 再加入同名 RAW: 撤销只移走 RAW
    func testUndoAddingRawKeepsItsJPEG() async throws {
        _ = try await load([item("/\(token)/\(token)-X.NEF", raw: true), item("/\(token)/\(token)-X.JPG")], shows: 1)
        var f = store.filter
        f.pairs = false
        let all = try await db.cells(f)
        let raw = try XCTUnwrap(all.first { $0.isRaw }).id, jpeg = try XCTUnwrap(all.first { !$0.isRaw }).id
        let a = try await db.createAlbum(token)
        try await db.add([jpeg], toAlbum: a)
        store.add([raw], toAlbum: a)
        await eventually("加入") { store.undoManager.canUndo }
        store.undoManager.undo()
        try await eventually("JPEG 还在") { try await members(a) == [jpeg] }
    }

    func testRemoveFromAlbumUndoRedoIncludesPair() async throws {
        _ = try await load([item("/\(token)/\(token)-X.NEF", raw: true, taken: 9), item("/\(token)/\(token)-X.JPG", taken: 9), item("/\(token)/\(token)-Y.JPG", taken: 1)], shows: 2)
        var f = store.filter
        f.pairs = false
        let all = Set(try await db.cells(f).map(\.id))
        let i = shown
        let a = try await db.createAlbum(token)
        try await db.add(Array(all), toAlbum: a)
        store.sidebar = .scope(.album(a))
        await settle("打开相簿") { store.filter.scope == .album(a) && shown == i }
        store.selection = [i[0]]
        store.removeFromAlbum()
        await eventually("移除") { store.undoManager.canUndo }
        var now = try await members(a)
        XCTAssertEqual(now, [i[1]], "RAW 与 JPEG 一起移走")
        store.undoManager.undo()
        try await eventually("撤销") { try await members(a) == all }
        store.undoManager.redo()
        try await eventually("重做") { try await members(a) == [i[1]] }
        store.undoManager.undo()
        try await eventually("再次撤销") { try await members(a) == all }
        now = try await members(a)
        XCTAssertEqual(now.count, 3)
    }

    /// 相簿编号会重复使用: 撤销不能把照片放进后来新建的相簿
    func testAlbumUndoIgnoresReusedNumber() async throws {
        let i = try await photos(2)
        let a = try await db.createAlbum(token)
        try await db.add(i, toAlbum: a)
        store.sidebar = .scope(.album(a))
        await settle("打开相簿") { store.filter.scope == .album(a) && shown == i }
        store.selection = [i[0]]
        store.removeFromAlbum()
        await eventually("移除") { store.undoManager.canUndo }
        store.deleteAlbum(a)
        await drain()
        let b = try await db.createAlbum(token + "-新")
        store.undoManager.undo()
        await drain()
        let m = try await members(b)
        XCTAssertEqual(m, [])
        XCTAssertNil(store.errorMessage)
    }
}
