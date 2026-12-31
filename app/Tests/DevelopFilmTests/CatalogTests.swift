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
        let c = try open()
        _ = try await c.importItems([item("/a/X.NEF", raw: true), item("/a/X.JPG")])
        let raw = try await c.cells(pairs(false)).first { $0.isRaw }
        prefer("mergePairs", false)
        try await c.mark([XCTUnwrap(raw).id], trashed: true)
        prefer("mergePairs", true)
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

    // MARK: 永久删除

    /// 确认框按下前就要说清连带的文件; 等待确认期间新配上的文件不在其中, 不能一起删掉
    func testRemovalCountsPairsAndStaysFixed() async throws {
        let c = try open()
        _ = try await c.importItems([item("/a/X.NEF", raw: true), item("/a/X.JPG"), item("/a/Y.NEF", raw: true), item("/a/Y.JPG"), item("/a/Z.JPG"), item("/a/别的.JPG")])
        let shown = try await c.cells(pairs(true)), ask = shown.filter { $0.hasTwin }.map(\.id)
        XCTAssertEqual(ask.count, 2)
        let r = try await c.removal(of: ask)
        XCTAssertEqual([r.photos, r.paired, r.ids.count], [2, 2, 4])
        XCTAssertTrue(r.explanation.contains("2 个成对") && r.explanation.contains("共 4 个文件"), r.explanation)

        _ = try await c.importItems([item("/a/X.HEIC")])
        try await c.remove(r, moveFilesToTrash: false)
        var left: [String] = []
        for i in try await c.cells(pairs(false)) { if let d = try await c.detail(i.id) { left.append(d.name) } }
        XCTAssertEqual(left.sorted(), ["X.HEIC", "Z.JPG", "别的.JPG"])

        // 分开显示时不连带
        prefer("mergePairs", false)
        _ = try await c.importItems([item("/a/W.NEF", raw: true), item("/a/W.JPG")])
        let raw = try await c.cells(pairs(false)).filter { $0.isRaw }.map(\.id)
        let one = try await c.removal(of: raw)
        XCTAssertEqual([one.photos, one.paired], [1, 0])
        XCTAssertFalse(one.explanation.contains("成对"), one.explanation)
    }

    /// 推出后留下的空文件夹不算接着硬盘
    func testStaleMountFolderIsOffline() throws {
        let volumes = dir.path(percentEncoded: false) + "Volumes"
        try FileManager.default.createDirectory(atPath: volumes + "/CARD", withIntermediateDirectories: true)
        XCTAssertEqual(Catalog.original(at: volumes + "/CARD/1.jpg", volumes: volumes), .offline(volume: "CARD"))
        XCTAssertEqual(Catalog.original(at: volumes + "/没有/1.jpg", volumes: volumes), .offline(volume: "没有"))
        XCTAssertEqual(Catalog.original(at: dir.appending(path: "1.jpg").path), .gone)
    }

    /// 回归: 硬盘没接时曾静默删掉记录, 文件仍留在硬盘上
    func testOfflineVolumeKeepsRecord() async throws {
        let c = try open(), volume = "/Volumes/df-\(UUID().uuidString)"
        _ = try await c.importItems([item(volume + "/DCIM/离线.NEF", raw: true), item(volume + "/DCIM/离线.JPG"), item(dir.path + "/真的没了.jpg")])
        let all = try await c.cells(pairs(true)).map(\.id)
        XCTAssertEqual(all.count, 2)
        do {
            try await c.remove(all, moveFilesToTrash: true)
            XCTFail("应说明有照片没删除")
        } catch let e as CatalogError {
            XCTAssertTrue(e.message.contains("离线.NEF") && e.message.contains("离线.JPG") && e.message.contains("2 个"), e.message)
            XCTAssertFalse(e.message.contains("真的没了"), e.message)
        }
        let left = try await c.cells(pairs(false)).count
        XCTAssertEqual(left, 2, "离线的一对保留, 确实没有文件的那张移除")
        try await c.remove(all, moveFilesToTrash: false)
        let none = try await c.cells(pairs(false)).count
        XCTAssertEqual(none, 0, "仍可只从图库移除")
    }

    /// 文件夹没有权限时同样看不到文件, 但它还在
    func testUnreadableFolderKeepsRecord() async throws {
        let c = try open(), folder = dir.appending(path: "locked", directoryHint: .isDirectory), fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let u = folder.appending(path: "1.jpg")
        try Data([1]).write(to: u)
        _ = try await c.importItems([item(u.path)])
        let id = try await c.cells(pairs(true)).map(\.id)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        do {
            try await c.remove(id, moveFilesToTrash: true)
            XCTFail("应说明有照片没删除")
        } catch let e as CatalogError { XCTAssertTrue(e.message.contains("1.jpg"), e.message) }
        let left = try await c.cells(pairs(true)).count
        XCTAssertEqual(left, 1)
    }

    /// 回归: 读不到的照片 (例如外置盘没插) 曾得 0 分并被建议淘汰
    func testUnreadablePhotoGetsNoSuggestion() async throws {
        let c = try open()
        _ = try await c.importItems([item("/offline/1.jpg")])
        let id = try await c.cells(pairs(true))[0].id
        try await c.skipAnalysis(id, missing: true)
        try await c.judge(strictness: 1)
        let cell = try await c.cells(pairs(true))[0]
        XCTAssertEqual(cell.suggestion, .none)
        let pending = try await c.pending(limit: 5)
        XCTAssertTrue(pending.isEmpty, "不会无限重试")
    }

    func testStatusMentionsPhotosWithoutResult() {
        func status(_ pending: Int, _ unreachable: Int, _ damaged: Int, live: Int? = nil, paused: Bool = false) -> AnalysisStatus {
            var c = LibraryCounts()
            (c.pending, c.unreachable, c.damaged) = (pending, unreachable, damaged)
            return AnalysisStatus(c, live: live, paused: paused)
        }
        XCTAssertEqual(status(0, 0, 0).text, "全部照片已分析")
        XCTAssertEqual(status(0, 0, 0).notes, [])
        let s = status(0, 3, 2)
        XCTAssertFalse(s.text.contains("全部"), s.text)
        XCTAssertEqual(s.notes.map { $0.components(separatedBy: ":")[0] }, ["3 张读不到", "2 张无法分析"])
        XCTAssertEqual(status(9, 0, 0, live: 5).text, "分析中, 剩余 5 张")
        // 回归: 暂停期间导入的照片队列不知道, 曾显示「全部照片已分析」
        XCTAssertEqual(status(4, 0, 0, paused: true).text, "已暂停, 剩余 4 张")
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
        XCTAssertTrue(r.note?.contains("保持不变") == true)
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
