@testable import DevelopFilm
import XCTest

/// 刷新时跳过没变的统计, 不能漏掉变了的
final class CatalogStampTests: OrganizeCase {
    private struct Side: Equatable { let counts: LibraryCounts, people: [Person], albums: [Album], tags: [TagCount] }

    func testStampCoversEveryChange() async throws {
        let c = try Catalog(url: dir.appending(path: "s.db"))
        func side() async throws -> Side { Side(counts: try await c.counts(), people: try await c.people(), albums: try await c.albums(), tags: try await c.tags(limit: 40)) }
        func analyze(_ id: Int64, _ tag: String, _ faces: Int = 1) async throws {
            try await c.saveAnalysis(["id": id, "metrics": ["sharp": 0.8], "tags": [[tag, 0.9] as [Any]], "print": "",
                                      "faces": (0..<faces).map { _ in ["rect": [0.1, 0.1, 0.2, 0.3], "quality": 0.9, "eyes_open": 1, "gaze": 1, "sharp": 0.9, "embedding": ""] as [String: Any] }])
        }
        var (last, stamp) = (try await side(), c.stamp)
        /// 做一步, 内容变了的部分数字也必须变。同时确认这一步确实影响了 expect 里的部分, 否则等于没测
        func step(_ name: String, changes expect: Set<String>, _ work: () async throws -> Void) async throws {
            try await work()
            let (new, now) = (try await side(), c.stamp)
            let parts: [(String, Bool, Bool)] = [
                ("counts", new.counts != last.counts, now.counts != stamp.counts), ("people", new.people != last.people, now.people != stamp.people),
                ("albums", new.albums != last.albums, now.albums != stamp.albums), ("tags", new.tags != last.tags, now.tags != stamp.tags),
            ]
            for (part, changed, stamped) in parts where changed { XCTAssertTrue(stamped, "\(name): \(part) 变了却不会重新统计") }
            XCTAssertEqual(Set(parts.filter(\.1).map(\.0)), expect, name)
            (last, stamp) = (new, now)
        }

        try await step("导入", changes: ["counts"]) { _ = try await c.importItems((1...4).map { self.item("/s/\($0).jpg", taken: Double($0)) }) }
        try await step("分析", changes: ["counts", "tags"]) { for i in 1...3 { try await analyze(Int64(i), "sky") } }
        try await step("指定人物", changes: ["people"]) { try await c.assignFaces([1, 2], name: "甲") }
        try await step("改名", changes: ["people"]) { try await c.renamePerson(1, to: "乙") }
        var undo = ""
        try await step("移出人物", changes: ["people"]) { undo = try await c.removeFaces(of: 1, in: [1]) }
        try await step("撤销移出", changes: ["people"]) { try await c.restorePeople(undo) }
        try await step("新建相簿", changes: ["albums"]) { try await c.createAlbum("集") }
        try await step("加入相簿", changes: ["albums"]) { try await c.add([1, 2, 3], toAlbum: 1) }
        try await step("移出相簿", changes: ["albums"]) { try await c.remove([3], fromAlbum: 1) }
        try await step("相簿改名", changes: ["albums"]) { try await c.renameAlbum(1, to: "集二") }
        try await step("评分", changes: []) { try await c.mark([1], rating: 3) }
        try await step("标记", changes: ["counts"]) { try await c.mark([1], flag: .pick, favorite: true) }
        var e = Edit()
        e.exposure = 1
        try await step("编辑", changes: ["counts"]) { try await c.saveEdit(e, for: [2]) }
        try await step("废纸篓", changes: ["counts", "people", "albums", "tags"]) { try await c.mark([1], trashed: true) }
        try await step("恢复", changes: ["counts", "people", "albums", "tags"]) { try await c.mark([1], trashed: false) }
        try await step("重新分析", changes: ["people", "tags"]) { try await analyze(1, "ocean", 0) }
        try await step("重排分析", changes: ["counts"]) { try await c.resetAnalysis() }
        try await step("分析失败", changes: ["counts"]) { try await c.skipAnalysis(4, missing: false) }
        try await step("应用选图", changes: ["counts", "albums"]) { _ = try await c.applyPicks(PickPlan(picks: [2], flag: true, album: "精选", rejects: [3])) }
        try await step("删除记录", changes: ["counts", "people", "albums", "tags"]) { try await c.remove([2], moveFilesToTrash: false) }
        try await step("删除相簿", changes: ["albums"]) { try await c.deleteAlbum(1) }
    }

    /// 只评分时不必重新统计人物、相簿与主题
    func testRatingLeavesOtherStampsAlone() async throws {
        let c = try Catalog(url: dir.appending(path: "r.db"))
        _ = try await c.importItems([item("/r/1.jpg")])
        let a = c.stamp
        try await c.mark([1], rating: 4)
        _ = try await c.detail(1)
        let b = c.stamp
        XCTAssertNotEqual(a.counts, b.counts)
        XCTAssertEqual([a.people, a.albums, a.tags], [b.people, b.albums, b.tags])
    }
}

@MainActor
final class ReloadTests: OrganizeCase {
    private var store: LibraryStore { .shared }
    private var token = ""

    private func load(_ n: Int) async throws -> [Int64] {
        token = "rel" + UUID().uuidString.prefix(8)
        _ = try await Catalog.shared.importItems((0..<n).map { item("/\(token)/\(token)-\($0).jpg", taken: Double(1000 - $0)) })
        store.sidebar = .scope(.all)
        (store.openAsset, store.focused, store.selection) = (nil, nil, [])
        store.filter = AssetFilter()
        store.filter.text = token
        await eventually("载入") { await store.reload(); return store.cells.count == n }
        return store.cells.map(\.id)
    }
    override func tearDown() async throws {
        store.undoManager.removeAllActions()
        var f = AssetFilter()
        f.text = token
        for s in [AssetScope.all, .trash] {
            f.scope = s
            let ids = try await Catalog.shared.cells(f).map(\.id)
            if !ids.isEmpty { try await Catalog.shared.remove(ids, moveFilesToTrash: false) }
        }
        store.filter = AssetFilter()
        await store.reload()
        try await super.tearDown()
    }

    /// 刷新的任何一步途中按键, 界面都不能退回旧值
    func testMarkDuringReloadIsNeverRolledBack() async throws {
        let ids = try await load(40)
        for i in 1...120 {
            let r = Task { await store.reload() }
            if i % 3 == 0 { try await Task.sleep(for: .microseconds(i * 40)) } else { for _ in 0..<i % 12 { await Task.yield() } }
            let (id, rating) = (ids[i % 40], i % 5 + 1)
            store.mark([id], rating: rating)
            XCTAssertEqual(store.cell(id)?.rating, rating)
            await r.value
            XCTAssertEqual(store.cell(id)?.rating, rating, "第 \(i) 次")
        }
        let shown = store.cells
        try await eventually("落库") { try await Catalog.shared.cells(store.filter) == shown }
        await store.reload()
        XCTAssertEqual(store.cells, shown)
    }

    /// 只改内容时排列号不变, 网格原地更新; 增减照片时必须变, 索引也要跟上
    func testArrangementFollowsOrderOnly() async throws {
        let ids = try await load(5)
        let (order, revision) = (store.arrangement, store.revision)
        try await Catalog.shared.mark([ids[2]], rating: 5)
        await store.reload()
        XCTAssertEqual(store.cell(ids[2])?.rating, 5)
        XCTAssertEqual(store.arrangement, order)
        XCTAssertGreaterThan(store.revision, revision)

        store.selection = Set(ids)
        store.focused = ids[1]
        try await Catalog.shared.mark([ids[1]], trashed: true)
        await store.reload()
        XCTAssertGreaterThan(store.arrangement, order)
        XCTAssertEqual(store.cells.map(\.id), [ids[0], ids[2], ids[3], ids[4]])
        XCTAssertEqual(ids.map { store.index($0) }, [0, nil, 1, 2, 3])
        XCTAssertEqual(store.focused, ids[2], "停在原位置的下一张")
        XCTAssertEqual(store.selection, [ids[2]])

        let before = store.arrangement
        store.filter.ascending = true
        await eventually("倒序") { store.cells.first?.id == ids[4] }
        XCTAssertGreaterThan(store.arrangement, before)
        XCTAssertEqual(store.index(ids[4]), 0)
    }

    /// 选区多少都按显示顺序给出, 已不在列表里的不算
    func testTargetsKeepDisplayOrder() async throws {
        let ids = try await load(1100)
        store.selection = [ids[7], ids[2], ids[900], -1]
        XCTAssertEqual(store.targets, [ids[2], ids[7], ids[900]])
        store.selection = Set(ids.dropFirst(3)).union([-1])
        XCTAssertEqual(store.targets, Array(ids.dropFirst(3)))
    }

    /// 跳过统计后, 侧栏仍与数据库一致
    func testSidebarStaysCurrent() async throws {
        let ids = try await load(3)
        try await addFace([1, 0], to: ids[0], in: .shared)
        try await Catalog.shared.saveAnalysis(["id": ids[1], "metrics": ["sharp": 0.8], "tags": [[token, 0.9] as [Any]], "print": "", "faces": [Any]()])
        await store.reload()
        XCTAssertEqual(store.tags.first { $0.tag == token }?.count, 1)
        try await Catalog.shared.mark([ids[1]], rating: 2)
        await store.reload()
        XCTAssertEqual(store.tags.first { $0.tag == token }?.count, 1)
        try await Catalog.shared.mark([ids[1]], trashed: true)
        await store.reload()
        XCTAssertNil(store.tags.first { $0.tag == token })
        let counts = try await Catalog.shared.counts()
        XCTAssertEqual(store.counts, counts)
    }
}
