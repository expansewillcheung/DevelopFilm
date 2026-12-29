@testable import DevelopFilm
import XCTest

/// 图库: 每个用例用自己的数据库
final class CatalogTests: TestCase {
    private func open(_ name: String = "t.db") throws -> Catalog { try Catalog(url: dir.appending(path: name)) }
    private func pairs(_ on: Bool, _ scope: AssetScope = .all) -> AssetFilter {
        var f = AssetFilter()
        (f.pairs, f.scope) = (on, scope)
        return f
    }

    func testImportMarkAndFilter() async throws {
        let c = try open()
        let r = try await c.importItems([item("/a/1.jpg", taken: 1), item("/a/2.jpg", taken: 2), item("/a/1.jpg")])
        XCTAssertEqual(r.added, 2)
        XCTAssertEqual(r.skipped, 1)
        let ids = try await c.cells(pairs(true)).map(\.id)
        XCTAssertEqual(ids.count, 2)
        try await c.mark([ids[0]], rating: 9, flag: .pick, favorite: true)
        let picked = try await c.cells(pairs(true, .picks))
        XCTAssertEqual(picked.map(\.id), [ids[0]])
        XCTAssertEqual(picked.first?.rating, 5, "评分上限为 5")
        XCTAssertEqual(picked.first?.isFavorite, true)
    }

    /// 回归: 只删了 RAW 时, 「永久删除」曾把仍在图库里的同名 JPEG 一起移走
    func testDeletingTrashedRawKeepsLiveJPEG() async throws {
        let old = UserDefaults.standard.object(forKey: "mergePairs")
        defer { UserDefaults.standard.set(old, forKey: "mergePairs") }
        let c = try open()
        _ = try await c.importItems([item("/a/X.NEF", raw: true), item("/a/X.JPG")])
        let raw = try await c.cells(pairs(false)).first { $0.isRaw }
        UserDefaults.standard.set(false, forKey: "mergePairs")
        try await c.mark([XCTUnwrap(raw).id], trashed: true)
        UserDefaults.standard.set(true, forKey: "mergePairs")
        try await c.remove([XCTUnwrap(raw).id], moveFilesToTrash: false)
        let left = try await c.cells(pairs(true))
        XCTAssertEqual(left.count, 1)
        XCTAssertEqual(left.first?.isRaw, false)
    }

    func testRawAndJPEGAreTrashedTogether() async throws {
        let c = try open()
        _ = try await c.importItems([item("/a/X.NEF", raw: true), item("/a/X.JPG")])
        let shown = try await c.cells(pairs(true))
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown.first?.hasTwin, true)
        try await c.mark(shown.map(\.id), trashed: true)
        let left = try await c.cells(pairs(false))
        XCTAssertTrue(left.isEmpty)
    }

    /// 回归: 读不到的照片 (例如外置盘没插) 曾得 0 分并被建议淘汰
    func testUnreadablePhotoGetsNoSuggestion() async throws {
        let c = try open()
        _ = try await c.importItems([item("/offline/1.jpg")])
        let id = try await c.cells(pairs(true))[0].id
        try await c.skipAnalysis(id)
        try await c.judge(strictness: 1)
        let cell = try await c.cells(pairs(true))[0]
        XCTAssertEqual(cell.suggestion, .none)
        let pending = try await c.pending(limit: 5)
        XCTAssertTrue(pending.isEmpty, "不会无限重试")
    }

    func testRelocateFindsMovedFile() async throws {
        let c = try open()
        let new = dir.appending(path: "moved/sub", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        try Data([1]).write(to: new.appending(path: "1.jpg"))
        _ = try await c.importItems([item("/gone/1.jpg"), item("/gone/2.jpg")])
        let r = try await c.relocateMissing(in: dir)
        XCTAssertEqual(r.found, 1)
        XCTAssertEqual(r.missing, 1)
    }

    // MARK: 备份

    private func library() async throws -> URL {
        let lib = dir.appending(path: "lib", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        let c = try LibraryBackup.open(in: lib).catalog
        _ = try await c.importItems([item("/a/1.jpg")])
        _ = try await LibraryBackup.make(c, in: lib)
        _ = try await c.importItems([item("/a/2.jpg")])
        return lib
    }

    func testRestoreChosenBackup() async throws {
        let lib = try await library()
        try LibraryBackup.scheduleRestore(XCTUnwrap(LibraryBackup.list(in: lib).first), in: lib)
        let r = try LibraryBackup.open(in: lib)
        let n = try await r.catalog.counts().all
        XCTAssertEqual(n, 1, "回到备份时的内容")
        XCTAssertNotNil(r.note)
        let files = try FileManager.default.contentsOfDirectory(atPath: lib.path)
        XCTAssertTrue(files.contains { $0.contains("恢复前") }, "恢复前的图库要保留")
        XCTAssertFalse(files.contains { $0.contains("restoring") }, "不留临时文件")
    }

    /// 回归: 所选备份坏掉时, 曾先把好的图库挪走再报错, 下次启动就成了空图库
    func testBrokenBackupLeavesLibraryAlone() async throws {
        let lib = try await library()
        let backup = try XCTUnwrap(LibraryBackup.list(in: lib).first)
        try Data(repeating: 0x5a, count: 8192).write(to: backup)
        try LibraryBackup.scheduleRestore(backup, in: lib)
        let r = try LibraryBackup.open(in: lib)
        let n = try await r.catalog.counts().all
        XCTAssertEqual(n, 2)
        XCTAssertTrue(r.note?.contains("没有改动") == true)
    }

    func testFiftyThousandPhotos() async throws {
        let c = try open()
        _ = try await c.importItems((0..<50_000).map { item("/big/\($0).jpg", taken: Double($0)) })
        let start = Date()
        let n = try await c.cells(pairs(true)).count
        XCTAssertEqual(n, 50_000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "载入 5 万张过慢")
    }
}
