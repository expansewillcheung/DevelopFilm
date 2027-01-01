@testable import DevelopFilm
import XCTest

/// 相簿、人物、废纸篓。名字都含 OrganizeTests, 可用 --filter OrganizeTests 一起跑
class OrganizeCase: TestCase {
    func mergePairs(_ on: Bool) { prefer("mergePairs", on) }

    /// 每张照片一张脸, 存成分析结果
    func addFace(_ embedding: [Float], to id: Int64, in c: Catalog, quality: Double = 0.9) async throws {
        try await c.saveAnalysis([
            "id": id, "metrics": ["sharp": 0.8, "aesthetic": 0.5], "tags": [], "print": "",
            "faces": [["rect": [0.1, 0.1, 0.2, 0.3], "quality": quality, "eyes_open": 1, "gaze": 1, "sharp": 0.9,
                       "embedding": embedding.withUnsafeBytes { Data($0) }.base64EncodedString()] as [String: Any]],
        ])
    }
}
private let jia: [Float] = [1, 0], yi: [Float] = [0, 1]

// MARK: - 图库接口, 每例独立数据库

final class CatalogOrganizeTests: OrganizeCase {
    private func library(_ n: Int) async throws -> (Catalog, [Int64]) {
        let c = try Catalog(url: dir.appending(path: "o.db"))
        _ = try await c.importItems((1...n).map { item("/o/\($0).jpg", taken: Double($0)) })
        return (c, try await ids(c))
    }
    private func ids(_ c: Catalog, _ scope: AssetScope = .all) async throws -> [Int64] {
        var f = AssetFilter()
        f.scope = scope
        return try await c.cells(f).map(\.id).sorted()
    }
    private func names(_ c: Catalog) async throws -> [String] { try await c.people().map { "\($0.name ?? "-") \($0.count)" }.sorted() }
    /// 前两张是甲, 后两张是乙
    private func twoPeople() async throws -> (c: Catalog, ids: [Int64], a: Int64, b: Int64) {
        let (c, i) = try await library(4)
        for (k, id) in i.enumerated() { try await addFace(k < 2 ? jia : yi, to: id, in: c) }
        try await c.recluster()
        let a = try await c.detail(i[0])?.faces.first?.person, b = try await c.detail(i[2])?.faces.first?.person
        return (c, i, try XCTUnwrap(a), try XCTUnwrap(b))
    }

    func testAlbumNamesSurviveRoundTrip() async throws {
        let (c, i) = try await library(1)
        let names = ["婚礼 2026", "O'Brien \"最佳\" \\ /", "👨‍👩‍👧 家"]
        for n in names { try await c.add(i, toAlbum: try await c.createAlbum(n)) }
        let albums = try await c.albums()
        XCTAssertEqual(Set(albums.map(\.name)), Set(names))
        XCTAssertEqual(albums.map(\.count), [1, 1, 1])
        try await c.renameAlbum(albums[0].id, to: "改'\"🎞")
        let renamed = try await c.albums().first { $0.id == albums[0].id }
        XCTAssertEqual(renamed?.name, "改'\"🎞")
        XCTAssertEqual(renamed?.count, 1)
    }

    func testAlbumCountsPairAccordingToSetting() async throws {
        let c = try Catalog(url: dir.appending(path: "o.db"))
        _ = try await c.importItems([item("/a/X.NEF", raw: true), item("/a/X.JPG"), item("/a/Y.JPG")])
        mergePairs(false)
        let all = try await ids(c)
        let a = try await c.createAlbum("甲")
        try await c.add(all, toAlbum: a)
        for (on, n) in [(false, 3), (true, 2)] {
            mergePairs(on)
            let (count, shown) = (try await c.albums()[0].count, try await ids(c, .album(a)).count)
            XCTAssertEqual([count, shown], [n, n], "合并 \(on)")
        }
    }

    func testDeletingPhotosUpdatesAlbum() async throws {
        let (c, i) = try await library(3)
        let a = try await c.createAlbum("甲")
        try await c.add(i, toAlbum: a)
        try await c.mark([i[0]], trashed: true)
        try await c.remove([i[0]], moveFilesToTrash: false)
        let (count, shown) = (try await c.albums()[0].count, try await ids(c, .album(a)))
        XCTAssertEqual(count, 2)
        XCTAssertEqual(shown, [i[1], i[2]])
    }

    func testRenamePerson() async throws {
        let (c, _, a, _) = try await twoPeople()
        for (typed, want) in [(" 小林  ", "小林"), ("Zoë O'Neil", "Zoë O'Neil"), ("  ", "-")] {
            try await c.renamePerson(a, to: typed)
            let p = try await c.people().first { $0.id == a }
            XCTAssertEqual(p?.name ?? "-", want)
            XCTAssertEqual(p?.count, 2)
        }
    }

    /// 名字以目标为准, 目标没有名字时沿用来源的; 之后重新分组、重新分析都不拆开
    func testMergeKeepsNameThroughReanalysis() async throws {
        for (from, into, want) in [("小林", "", "小林 4"), ("", "小王", "小王 4"), ("小林", "小王", "小王 4")] {
            let (c, i, a, b) = try await twoPeople()
            if !from.isEmpty { try await c.renamePerson(a, to: from) }
            if !into.isEmpty { try await c.renamePerson(b, to: into) }
            try await c.mergePerson(a, into: b)
            var now = try await names(c)
            XCTAssertEqual(now, [want], "合并")
            try await c.recluster()
            now = try await names(c)
            XCTAssertEqual(now, [want], "重新分组")
            try await c.resetAnalysis()
            for (k, id) in i.enumerated() { try await addFace(k < 2 ? jia : yi, to: id, in: c) }
            try await c.recluster()
            now = try await names(c)
            XCTAssertEqual(now, [want], "重新分析")
            try await c.remove(i, moveFilesToTrash: false)
            try? FileManager.default.removeItem(at: dir.appending(path: "o.db"))
            for s in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: dir.appending(path: "o.db" + s)) }
        }
    }

    func testMergeIntoSelfIsHarmless() async throws {
        let (c, _, a, _) = try await twoPeople()
        try await c.renamePerson(a, to: "小林")
        try await c.mergePerson(a, into: a)
        let now = try await names(c)
        XCTAssertEqual(now, ["- 2", "小林 2"])
    }

    func testAssigningExistingNameReusesPerson() async throws {
        let (c, i, a, _) = try await twoPeople()
        try await c.renamePerson(a, to: "小林")
        let face = try await c.detail(i[3])?.faces.first
        try await c.assignFaces([XCTUnwrap(face).id], name: " 小林 ")
        try await c.recluster()
        let (now, shown) = (try await names(c), try await ids(c, .person(a)))
        // 乙只剩一张又没有名字, 不再单独列出
        XCTAssertEqual(now, ["小林 3"])
        XCTAssertEqual(shown, [i[0], i[1], i[3]])
    }

    func testAssigningNameOfVanishedPerson() async throws {
        let (c, i, a, b) = try await twoPeople()
        try await c.renamePerson(a, to: "小林")
        try await c.remove([i[0], i[1]], moveFilesToTrash: false)
        var now = try await names(c)
        XCTAssertEqual(now, ["- 2"], "照片都删了, 人物不再显示")
        try await c.renamePerson(b, to: "小林")
        _ = try await c.importItems([item("/o/new.jpg")])
        let last = try await ids(c).last
        let new = try XCTUnwrap(last)
        try await addFace(jia, to: new, in: c)
        let face = try await c.detail(new)?.faces.first
        try await c.assignFaces([XCTUnwrap(face).id], name: "小林")
        now = try await names(c)
        XCTAssertEqual(now, ["小林 3"])
    }

    func testPersonCountAndCoverSkipTrash() async throws {
        let (c, i) = try await library(3)
        for (id, q) in zip(i, [0.5, 0.9, 0.7]) { try await addFace(jia, to: id, in: c, quality: q) }
        try await c.recluster()
        var p = try await c.people()
        XCTAssertEqual(p.map(\.coverAsset), [i[1]], "质量最好的脸作封面")
        try await c.mark([i[1]], trashed: true)
        p = try await c.people()
        XCTAssertEqual(p.map(\.count), [2])
        XCTAssertEqual(p.map(\.coverAsset), [i[2]])
        XCTAssertEqual(p.first?.coverRect.width ?? 0, 0.2, accuracy: 0.001)
        try await c.mark([i[1]], trashed: false)
        p = try await c.people()
        XCTAssertEqual(p.map(\.count), [3])
    }
}

// MARK: - 界面状态, 公用的隔离图库

@MainActor
final class StoreOrganizeTests: OrganizeCase {
    private var store: LibraryStore { .shared }
    private var db: Catalog { .shared }
    private var token = ""

    override func setUp() async throws {
        try await super.setUp()
        AnalysisQueue.shared.isPaused = true // 恢复照片会启动分析, 这里的文件都不存在
        token = "org" + UUID().uuidString.prefix(8)
        reset()
    }
    override func tearDown() async throws {
        reset()
        mergePairs(false)
        for scope in [AssetScope.all, .trash] {
            let ids = try await db.cells(mine(scope)).map(\.id)
            if !ids.isEmpty { try await db.remove(ids, moveFilesToTrash: false) }
        }
        for a in try await db.albums() where a.name.contains(token) { try await db.deleteAlbum(a.id) }
        await store.reload()
        AnalysisQueue.shared.isPaused = false
        try await super.tearDown()
    }
    private func reset() {
        store.undoManager.removeAllActions()
        store.sidebar = .scope(.all)
        (store.openAsset, store.focused, store.selection, store.errorMessage) = (nil, nil, [], nil)
        store.filter = AssetFilter()
    }
    /// 只看本用例的照片
    private func mine(_ scope: AssetScope = .all) -> AssetFilter {
        var f = AssetFilter()
        (f.scope, f.text) = (scope, token)
        return f
    }
    private var shown: [Int64] { store.cells.map(\.id) }
    /// 一次刷新由几个查询组成, 可能正好跨过一次写入; 看到变化后再刷新一次, 照片与计数才一致
    private func settle(_ what: String, _ ok: () -> Bool) async {
        await eventually(what, seconds: 8) {
            await store.reload()
            guard ok() else { return false }
            await store.reload()
            return ok()
        }
    }
    /// 导入 n 张并显示在网格里, 顺序与返回值一致
    private func photos(_ n: Int) async throws -> [Int64] {
        try await load((0..<n).map { item("/\(token)/\(token)-\($0).jpg", taken: Double(1000 - $0)) }, shows: n)
    }
    /// 第一张是 RAW+JPEG, 第二张单独
    private func pairAndOne() async throws -> [Int64] {
        try await load([item("/\(token)/\(token)-X.NEF", raw: true, taken: 9), item("/\(token)/\(token)-X.JPG", taken: 9), item("/\(token)/\(token)-Y.JPG", taken: 1)], shows: 2)
    }
    private func load(_ items: [[String: Any]], shows n: Int) async throws -> [Int64] {
        _ = try await db.importItems(items)
        store.filter = mine()
        await settle("载入") { store.cells.count == n }
        return shown
    }
    private func open(_ scope: AssetScope, count: Int) async {
        store.sidebar = .scope(scope)
        await settle("打开 \(scope)") { store.filter.scope == scope && store.cells.count == count }
    }
    private func album(_ ids: [Int64]) async throws -> Int64 {
        store.createAlbum(token, with: ids)
        await settle("新建相簿") { store.albums.contains { $0.name == token && $0.count == ids.count } }
        return try XCTUnwrap(store.albums.first { $0.name == token }).id
    }
    private func count(_ album: Int64) -> Int? { store.albums.first { $0.id == album }?.count }

    // MARK: 相簿

    func testAlbumLifecycle() async throws {
        let i = try await photos(3)
        let a = try await album([i[0], i[1]])
        await open(.album(a), count: 2)
        XCTAssertEqual(store.title, token)
        XCTAssertEqual(shown, [i[0], i[1]])

        store.add([i[1], i[2]], toAlbum: a)
        await settle("重复加入不重复计数") { count(a) == 3 && shown == i }
        store.selection = [i[0]]
        store.removeFromAlbum()
        await settle("移出") { count(a) == 2 && shown == [i[1], i[2]] }

        try await db.renameAlbum(a, to: token + " '新'🎞")
        await settle("改名") { store.title == token + " '新'🎞" }
        try await db.deleteAlbum(a)
        await open(.all, count: 3)
        XCTAssertNil(count(a))
        XCTAssertEqual(shown, i, "删除相簿不删照片")
    }

    func testAlbumFollowsTrash() async throws {
        let i = try await photos(3)
        let a = try await album(i)
        await open(.album(a), count: 3)
        store.trash([i[0]])
        await settle("进废纸篓后减少") { count(a) == 2 && shown == [i[1], i[2]] }
        store.undoManager.undo()
        await settle("恢复后仍在相簿里") { count(a) == 3 && shown == i }
    }

    func testRemovingPairFromAlbum() async throws {
        let i = try await pairAndOne()
        mergePairs(false)
        let all = try await db.cells(mine()).map(\.id)
        mergePairs(true)
        let a = try await db.createAlbum(token)
        try await db.add(all, toAlbum: a)
        await open(.album(a), count: 2)
        store.selection = [i[0]]
        store.removeFromAlbum()
        await settle("RAW 移出") { !shown.contains(i[0]) }
        XCTAssertEqual(shown, [i[1]])
        XCTAssertEqual(count(a), 1)
    }

    // MARK: 人物

    /// 全部照片都是同一个人, 名字为 token
    private func person(_ ids: [Int64]) async throws -> Int64 {
        for id in ids { try await addFace(jia, to: id, in: db) }
        var faces: [Int64] = []
        for id in ids { faces += try await db.detail(id)?.faces.map(\.id) ?? [] }
        try await db.assignFaces(faces, name: token)
        await settle("人物") { store.people.contains { $0.name == token } }
        return try XCTUnwrap(store.people.first { $0.name == token }).id
    }

    func testRemoveFromPersonAndUndo() async throws {
        let i = try await photos(3)
        let p = try await person(i)
        await open(.person(p), count: 3)
        XCTAssertEqual(store.title, token)
        store.selection = [i[0], i[1]]
        store.removeFromPerson()
        await settle("移出") { shown == [i[2]] && store.undoManager.canUndo }
        try await db.recluster()
        await settle("重新分组不放回来") { shown == [i[2]] }
        store.undoManager.undo()
        await settle("撤销") { shown == i }
        XCTAssertEqual(store.people.first { $0.id == p }?.count, 3)
    }

    func testRemoveFromPersonCanBeRedone() async throws {
        let i = try await photos(2)
        let p = try await person(i)
        await open(.person(p), count: 2)
        store.selection = [i[0]]
        store.removeFromPerson()
        await settle("移出") { shown == [i[1]] && store.undoManager.canUndo }
        store.undoManager.undo()
        await settle("撤销") { shown == i }
        guard store.undoManager.canRedo else { return XCTFail("没有可重做的操作") }
        store.undoManager.redo()
        await settle("重做") { shown == [i[1]] }
    }

    func testRemovingPairFromPerson() async throws {
        let i = try await pairAndOne()
        mergePairs(false)
        let all = try await db.cells(mine()).map(\.id)
        mergePairs(true)
        let p = try await person(all)
        await open(.person(p), count: 2)
        store.selection = [i[0]]
        store.removeFromPerson()
        await settle("RAW 移出") { !shown.contains(i[0]) }
        XCTAssertEqual(shown, [i[1]])
    }

    // MARK: 废纸篓

    func testTrashUndoRedo() async throws {
        let i = try await photos(4)
        let before = try XCTUnwrap(store.counts)
        store.selection = [i[0], i[2]]
        store.trash()
        await settle("移入") { shown == [i[1], i[3]] }
        XCTAssertEqual(store.counts?.trash, before.trash + 2)
        XCTAssertEqual(store.counts?.all, before.all - 2)
        store.undoManager.undo()
        await settle("撤销") { shown == i }
        XCTAssertEqual(store.counts, before)
        store.undoManager.redo()
        await settle("重做") { shown == [i[1], i[3]] }
        await open(.trash, count: 2)
        XCTAssertEqual(store.title, "废纸篓")
        store.selection = [i[2]]
        store.trash(restore: true)
        await settle("恢复所选") { shown == [i[0]] }
        store.undoManager.undo()
        await settle("撤销恢复") { shown == [i[0], i[2]] }
    }

    func testMarksSurviveTrash() async throws {
        let i = try await photos(2)
        store.mark([i[0]], rating: 4, flag: .pick, favorite: true)
        await settle("已选") { store.cell(i[0])?.flag == .pick }
        store.trash([i[0]])
        for s in [AssetScope.favorites, .picks] { await open(s, count: 0) }
        await open(.unreviewed, count: 1)
        await open(.trash, count: 1)
        store.trash([i[0]], restore: true)
        await open(.picks, count: 1)
        let c = try XCTUnwrap(store.cell(i[0]))
        XCTAssertEqual([c.rating, c.isFavorite ? 1 : 0], [4, 1])
        // 按先后顺序撤销: 恢复 → 移入 → 标记
        await open(.all, count: 2)
        store.undoManager.undo()
        await settle("撤销恢复") { shown == [i[1]] }
        store.undoManager.undo()
        await settle("撤销移入") { shown == i }
        XCTAssertEqual(store.cell(i[0])?.flag, .pick)
        store.undoManager.undo()
        await settle("撤销标记") { store.cell(i[0])?.flag == Flag.none && store.cell(i[0])?.rating == 0 }
    }

    func testTrashingOpenPhotoMovesOn() async throws {
        let i = try await photos(3)
        store.openAsset = i[1]
        store.trash()
        XCTAssertEqual(store.openAsset, i[2], "跳到下一张")
        XCTAssertEqual(store.focused, i[2])
        await settle("少一张") { shown == [i[0], i[2]] }
        store.trash()
        XCTAssertEqual(store.openAsset, i[0], "删的是末尾一张, 退到前一张")
        await settle("剩一张") { shown == [i[0]] }
        store.trash()
        XCTAssertNil(store.openAsset, "没有照片了, 回到网格")
        await settle("空") { shown.isEmpty }
        XCTAssertNil(store.focused)
    }

    func testGridFocusStaysInPlaceAfterTrash() async throws {
        let i = try await photos(3)
        store.focus(i[1])
        store.trash()
        await settle("少一张") { shown == [i[0], i[2]] }
        XCTAssertEqual(store.focused, i[2])
        XCTAssertEqual(store.targets, [i[2]])
    }

    func testPairIsTrashedAndRestoredTogether() async throws {
        let i = try await pairAndOne()
        func split(_ s: AssetScope) async throws -> Int {
            var f = mine(s)
            f.pairs = false
            return try await db.cells(f).count
        }
        store.trash([i[0]])
        await settle("移入") { shown == [i[1]] }
        var n = [try await split(.all), try await split(.trash)]
        XCTAssertEqual(n, [1, 2])
        await open(.trash, count: 1)
        XCTAssertEqual(store.cells.first?.hasTwin, true)
        store.undoManager.undo()
        await open(.all, count: 2)
        n = [try await split(.all), try await split(.trash)]
        XCTAssertEqual(n, [3, 0])
    }

    func testDeletePermanentlyClearsUndo() async throws {
        let i = try await photos(3)
        store.mark([i[0]], rating: 3)
        store.trash([i[0], i[1]])
        await open(.trash, count: 2)
        store.selection = [i[0]]
        let r = try await db.removal(of: store.targets)
        store.deletePermanently(r, moveFiles: false)
        await settle("只删所选") { shown == [i[1]] }
        XCTAssertFalse(store.undoManager.canUndo)
        store.undoManager.undo()
        store.undoManager.redo()
        await open(.all, count: 1)
        XCTAssertNil(store.errorMessage)
        let gone = try await db.detail(i[0])
        XCTAssertNil(gone)
        // 之后的操作照常可撤销
        store.trash([i[2]])
        await settle("移入") { shown.isEmpty }
        store.undoManager.undo()
        await settle("撤销") { shown == [i[2]] }
    }

    /// 确认框打开后选区又变了: 删除的仍是打开那一刻的那批
    func testConfirmedDeletionIgnoresLaterSelection() async throws {
        let i = try await photos(3)
        store.trash(i)
        await open(.trash, count: 3)
        store.selection = [i[0]]
        store.askToDelete()
        await eventually("确认框") { store.pendingRemoval != nil }
        let r = try XCTUnwrap(store.pendingRemoval)
        XCTAssertEqual([r.photos, r.paired], [1, 0])
        store.selection = [i[1], i[2]]
        store.deletePermanently(r, moveFiles: false)
        store.pendingRemoval = nil
        await settle("只删确认的那张") { shown == [i[1], i[2]] }
        XCTAssertEqual(store.selection, [i[1], i[2]])
    }

    /// 在废纸篓里时不分析, 恢复后要自动补上, 不用等下次打开应用
    func testRestoredPhotoIsAnalyzed() async throws {
        let i = try await photos(1)
        store.trash(i)
        await settle("移入") { shown.isEmpty }
        AnalysisQueue.shared.isPaused = false
        await eventually("没有可分析的") { !AnalysisQueue.shared.isRunning }
        store.trash(i, restore: true)
        await settle("恢复后处理过 (文件不存在, 记为读不到)") { shown == i && store.counts?.pending == 0 && store.counts?.unreachable == 1 }
        AnalysisQueue.shared.isPaused = true
        await eventually("分析停下") { !AnalysisQueue.shared.isRunning }
    }

    /// 移入后立刻撤销, 两次写库的先后不能颠倒
    func testImmediateUndoOfTrashWins() async throws {
        let i = try await photos(20)
        let written = expectation(forNotification: Catalog.didChange, object: db)
        (written.expectedFulfillmentCount, written.assertForOverFulfill) = (i.count * 2, false)
        for id in i {
            store.trash([id])
            store.undoManager.undo()
        }
        await fulfillment(of: [written], timeout: 8)
        await eventually("全部恢复", seconds: 1) { await store.reload(); return shown == i }
    }
}
