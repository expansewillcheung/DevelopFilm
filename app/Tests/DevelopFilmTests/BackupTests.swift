@testable import DevelopFilm
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// 备份与恢复。除每日备份外, 每个用例用自己的图库文件夹
final class BackupTests: FileTestCase {
    private var lib: URL { dir.appending(path: "lib", directoryHint: .isDirectory) }
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    private func open() throws -> (catalog: Catalog, note: String?) {
        try fm.createDirectory(at: lib, withIntermediateDirectories: true)
        return try LibraryBackup.open(in: lib)
    }
    /// 等连接真正关闭 (通知会短暂持有图库), 等同于退出应用。之后才能动数据库文件
    private func quit(_ c: inout Catalog?) async throws {
        c = nil
        let prefix = lib.resolvingSymlinksInPath().path + "/"
        await eventually("图库关闭") { !Self.openFiles().contains { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path.hasPrefix(prefix) } }
    }
    /// 本进程打开着的文件
    private static func openFiles() -> [String] {
        (0..<getdtablesize()).compactMap { fd in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            return fcntl(fd, F_GETPATH, &path) == 0 ? String(cString: path) : nil
        }
    }
    /// 备份并改成指定时间的文件名
    @discardableResult
    private func backup(_ c: Catalog, at time: String) async throws -> URL {
        let made = try await LibraryBackup.make(c, in: lib), to = made.deletingLastPathComponent().appending(path: "Library-\(time).db")
        try fm.moveItem(at: made, to: to)
        return to
    }
    private func fakeBackup(_ time: String, in support: URL) throws {
        let f = LibraryBackup.folder(in: support)
        try fm.createDirectory(at: f, withIntermediateDirectories: true)
        try Data("旧备份".utf8).write(to: f.appending(path: "Library-\(time).db"))
    }
    /// 写坏中间的页, 文件头完好, 打开时不报错
    private func damage(_ u: URL) throws {
        let size = try XCTUnwrap(fm.attributesOfItem(atPath: u.path)[.size] as? Int)
        let h = try FileHandle(forWritingTo: u)
        defer { try? h.close() }
        try h.seek(toOffset: 4096)
        try h.write(contentsOf: Data(repeating: 0x5a, count: size - 4096))
    }

    /// 用户在意的全部内容
    private struct Snapshot: Equatable {
        var details: [AssetDetail] = [], edits: [Edit] = [], people: [Person] = [], albums: [Album] = [], members: [[Int64]] = []
        var trash: [Int64] = []
    }
    private func snapshot(_ c: Catalog) async throws -> Snapshot {
        var s = Snapshot()
        s.details = try await assets(in: c)
        for d in s.details { s.edits.append(try await c.edit(for: d.id)) }
        s.people = try await c.people()
        s.albums = try await c.albums()
        for a in s.albums { s.members.append(try await ids(.album(a.id), in: c)) }
        s.trash = try await ids(.trash, in: c)
        return s
    }

    // MARK: 打开

    /// 预读只能在打开数据库之前进行: 之后关闭同一文件的描述符会丢掉 SQLite 的锁, 别的程序退出时就会删掉还在用的日志
    func testOpenLibraryKeepsItsLock() async throws {
        let c = try open().catalog
        _ = try await c.importItems([item("/a/1.jpg")])
        let db = lib.appending(path: "Library.db").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [db, "SELECT count(*) FROM assets"]
        p.standardOutput = Pipe()
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        XCTAssertTrue(fm.fileExists(atPath: db + "-wal"), "日志被别的程序删掉了")
        let n = try await ids(in: c).count
        XCTAssertEqual(n, 1)
    }
    func testPreloadIsHarmless() throws {
        let u = dir.appending(path: "x.db")
        LibraryBackup.preload(u)
        XCTAssertFalse(fm.fileExists(atPath: u.path))
        for size in [0, 1, 5 << 20 + 7] {
            let d = Data(repeating: 0x5a, count: size)
            try d.write(to: u)
            LibraryBackup.preload(u)
            XCTAssertEqual(try Data(contentsOf: u), d)
        }
    }

    // MARK: 恢复

    func testRestoreBringsEverythingBack() async throws {
        var c: Catalog? = try open().catalog
        let before: Snapshot
        do {
            let c = c!
            _ = try await c.importItems((1...5).map { item("/a/\($0).jpg", taken: Double($0)) })
            let id = try await ids(in: c)
            for i in 0..<3 {
                try await c.saveAnalysis(["id": id[i], "metrics": ["sharp": 0.8, "aesthetic": 0.5], "tags": [["海边", 0.9]], "print": "AACAPwAAAAA=",
                                          "faces": [["rect": [0.1, 0.1, 0.3, 0.3], "quality": 0.9, "eyes_open": 1, "gaze": 1, "sharp": 0.9, "embedding": "AACAPwAAAAA="] as [String: Any]]])
            }
            let face = try await c.detail(id[0])!.faces[0].id, face2 = try await c.detail(id[1])!.faces[0].id
            try await c.assignFaces([face, face2], name: "小林")
            var e = Edit.neutral
            (e.exposure, e.film, e.crop.w) = (0.7, .init(), 0.5)
            e.masks = [.init(kind: .radial)]
            try await c.saveEdit(e, for: [id[0]])
            try await c.mark([id[0]], rating: 4, flag: .pick, favorite: true)
            try await c.mark([id[1]], rating: 2, flag: .reject)
            try await c.mark([id[4]], trashed: true)
            let album = try await c.createAlbum("夏天 🌊")
            try await c.add([id[0], id[2]], toAlbum: album)
            before = try await snapshot(c)
            // 确认快照里真的有东西可比
            XCTAssertEqual(before.people.map(\.name), ["小林"])
            XCTAssertEqual(before.edits[0], e)
            XCTAssertEqual(before.members, [[id[0], id[2]]])
            XCTAssertEqual(before.trash, [id[4]])
            XCTAssertEqual(before.details[0].rating, 4)
            XCTAssertEqual(before.details[0].tags, ["海边"])

            let b = try await LibraryBackup.make(c, in: lib)
            // 备份之后全部改乱
            try await c.saveEdit(nil, for: id)
            try await c.mark(id, rating: 0, flag: Flag.none, favorite: false, trashed: false)
            try await c.renamePerson(before.people[0].id, to: "别人")
            try await c.deleteAlbum(album)
            try await c.remove([id[2]], moveFilesToTrash: false)
            try LibraryBackup.scheduleRestore(b, in: lib)
        }
        try await quit(&c)
        let r = try open()
        let after = try await snapshot(r.catalog)
        XCTAssertEqual(after, before)
        XCTAssertTrue(r.note?.contains("已恢复") == true, r.note ?? "没有提示")
    }

    func testRestoreChosenOlderBackup() async throws {
        let c = try open().catalog
        for i in 1...3 {
            _ = try await c.importItems([item("/a/\(i).jpg")])
            try await backup(c, at: "2024010\(i)-120000")
        }
        let list = LibraryBackup.list(in: lib)
        XCTAssertEqual(list.map(\.lastPathComponent), ["Library-20240103-120000.db", "Library-20240102-120000.db", "Library-20240101-120000.db"], "从新到旧")
        try LibraryBackup.scheduleRestore(list[1], in: lib)
        let n = try await open().catalog.counts().all
        XCTAssertEqual(n, 2)
        XCTAssertEqual(LibraryBackup.list(in: lib), list, "备份本身都还在")
    }

    /// 应用异常退出, 最近的改动还在 -wal 里没合并: 恢复后原图库连同这些改动都要能找回
    func testRestoreKeepsOldLibraryWithUnmergedLog() async throws {
        let c = try open().catalog
        _ = try await c.importItems([item("/a/1.jpg")])
        let b = try await LibraryBackup.make(c, in: lib)
        _ = try await c.importItems((2...40).map { item("/a/\($0).jpg") })
        // 连接还开着时复制三个文件, 等同于断电现场
        let crashed = dir.appending(path: "crashed", directoryHint: .isDirectory)
        try fm.copyItem(at: lib, to: crashed)
        let wal = try fm.attributesOfItem(atPath: crashed.appending(path: "Library.db-wal").path)[.size] as? Int
        XCTAssertGreaterThan(wal ?? 0, 0, "日志应未合并")

        try LibraryBackup.scheduleRestore(crashed.appending(path: "Backups/\(b.lastPathComponent)"), in: crashed)
        let r = try LibraryBackup.open(in: crashed)
        let n = try await r.catalog.counts().all
        XCTAssertEqual(n, 1, "旧日志不能混进恢复后的图库")
        let kept = try XCTUnwrap(fm.contentsOfDirectory(atPath: crashed.path).first { $0.contains("恢复前") && $0.hasSuffix(".db") })
        XCTAssertTrue(r.note?.contains(kept) == true, "提示里要写出保留的文件名")
        let old = try await Catalog(url: crashed.appending(path: kept)).counts().all
        XCTAssertEqual(old, 40)
    }

    func testRestoreHappensOnlyOnceAndLibraryStaysWritable() async throws {
        var c: Catalog? = try open().catalog
        _ = try await c!.importItems([item("/a/1.jpg")])
        let b = try await backup(c!, at: "20240101-120000")
        try LibraryBackup.scheduleRestore(b, in: lib)
        try await quit(&c)
        c = try open().catalog
        _ = try await c!.importItems([item("/a/2.jpg"), item("/a/3.jpg")])
        let all = try await ids(in: c!)
        try await c!.mark(all, rating: 3)
        try await LibraryBackup.make(c!, in: lib)
        XCTAssertEqual(LibraryBackup.list(in: lib).count, 2)
        try await quit(&c)
        let r = try open()
        XCTAssertNil(r.note, "第二次打开不再恢复")
        let rated = try await assets(in: r.catalog).map(\.rating)
        XCTAssertEqual(rated, [3, 3, 3])
    }

    /// 备份头部完好、中间坏了
    func testPartlyDamagedChosenBackupIsRefused() async throws {
        var c: Catalog? = try open().catalog
        _ = try await c!.importItems((0..<500).map { item("/a/\($0).jpg") })
        let b = try await backup(c!, at: "20240101-120000")
        _ = try await c!.importItems([item("/b/new.jpg")])
        try await quit(&c)
        try damage(b)
        try LibraryBackup.scheduleRestore(b, in: lib)
        let r = try open()
        let n = try await r.catalog.counts().all
        XCTAssertEqual(n, 501)
        XCTAssertTrue(r.note?.contains("没有恢复") == true, r.note ?? "没有提示")
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: lib.path).contains { $0.contains("恢复前") || $0.contains("checking") })
    }

    func testMissingChosenBackupLeavesLibraryAlone() async throws {
        var c: Catalog? = try open().catalog
        _ = try await c!.importItems([item("/a/1.jpg")])
        let b = try await backup(c!, at: "20240101-120000")
        _ = try await c!.importItems([item("/a/2.jpg")])
        try await quit(&c)
        try LibraryBackup.scheduleRestore(b, in: lib)
        try fm.removeItem(at: b)
        for _ in 0..<2 {
            let n = try await open().catalog.counts().all
            XCTAssertEqual(n, 2)
        }
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: lib.path).contains { $0.contains("恢复前") })
    }

    /// 图库坏了, 最新的备份也坏了: 换上次新的
    func testDamagedLibraryFallsBackToNewestIntactBackup() async throws {
        var c: Catalog? = try open().catalog
        for i in 1...3 {
            _ = try await c!.importItems((0..<300).map { item("/\(i)/\($0).jpg") })
            try await backup(c!, at: "2024010\(i)-120000")
        }
        try await quit(&c)
        try damage(LibraryBackup.list(in: lib)[0])
        try damage(lib.appending(path: "Library.db"))
        // 系统 SQLite 关闭后保留 -wal, 里面还有完好的旧页, 会掩盖损坏
        for tail in ["-wal", "-shm"] { try? fm.removeItem(atPath: lib.path + "/Library.db" + tail) }
        let r = try open()
        let n = try await r.catalog.counts().all
        XCTAssertEqual(n, 600)
        XCTAssertTrue(r.note?.contains("损坏") == true)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: lib.path).contains { $0.hasPrefix("Library-损坏") }, "坏文件保留")
    }

    /// 缩略图按「编号-版本」缓存。恢复后编号回退, 新导入的照片不能显示恢复前那张的图
    func testRestoreDoesNotReuseCachedThumbnails() async throws {
        var c: Catalog? = try open().catalog
        _ = try await c!.importItems([item("/a/1.jpg")])
        let b = try await backup(c!, at: "20240101-120000")
        _ = try await c!.importItems([item("/a/old.jpg")])
        let old = try await need(assets(in: c!).last)
        XCTAssertEqual(old.name, "old.jpg")
        try await quit(&c)
        // 恢复前看过 old.jpg, 磁盘上留有它的缩略图
        let thumb = Catalog.cacheDirectory.appending(path: "thumbs/\(old.id & 255)/\(old.id)-\(old.version)-257.heic")
        try fm.createDirectory(at: thumb.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: photo("thumb.jpg", shade: 0.5), to: thumb)
        defer { try? fm.removeItem(at: thumb) }

        try LibraryBackup.scheduleRestore(b, in: lib)
        c = try open().catalog
        _ = try await c!.importItems([item("/a/new.jpg")])
        let new = try await need(assets(in: c!).last)
        XCTAssertEqual(new.name, "new.jpg")
        let clash = (new.id, new.version) == (old.id, old.version) && fm.fileExists(atPath: thumb.path)
        XCTAssertFalse(clash)
    }

    // MARK: 生成备份

    func testBackupDuringWritesIsConsistent() async throws {
        let c = try open().catalog
        _ = try await c.importItems((0..<2000).map { item("/base/\($0).jpg") })
        let writer = Task {
            var n = 0
            while !Task.isCancelled {
                _ = try await c.importItems((0..<50).map { ["path": "/w\(n)/\($0).jpg", "name": "\($0).jpg", "size": 1, "taken": 0] })
                n += 1
            }
            return n
        }
        var made: [URL] = []
        for i in 1...4 { made.append(try await backup(c, at: "2024010\(i)-120000")) }
        writer.cancel()
        let batches = try await writer.value
        XCTAssertGreaterThan(batches, 0)
        for b in made {
            let copy = try Catalog(url: b)
            let damage = try copy.damage()
            XCTAssertNil(damage)
            let n = try await copy.counts().all
            XCTAssertGreaterThanOrEqual(n, 2000)
            XCTAssertEqual(n % 50, 0, "一次导入要么全在, 要么全不在")
        }
        let final = try await c.counts().all
        XCTAssertEqual(final, 2000 + batches * 50, "备份期间的写入都在")
    }

    /// 最新 2 份, 最近 4 天每天一份, 最近 4 周每周一份
    func testKeepsRecentDaysAndWeeks() async throws {
        let c = try open().catalog
        for d in 1...7 { try fakeBackup("2024010\(d)-120000", in: lib) }
        let new = try await LibraryBackup.make(c, in: lib)
        XCTAssertEqual(LibraryBackup.list(in: lib).map(\.lastPathComponent),
                       [new.lastPathComponent] + [7, 6, 5].map { "Library-2024010\($0)-120000.db" })
    }

    func testFailedBackupKeepsOldOnes() async throws {
        let c = try open().catalog
        for d in 1...7 { try fakeBackup("2024010\(d)-120000", in: lib) }
        let folder = LibraryBackup.folder(in: lib), before = files(folder)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        do {
            try await LibraryBackup.make(c, in: lib)
            XCTFail("文件夹不可写, 备份应报错")
        } catch {}
        XCTAssertEqual(files(folder), before)
    }

    // MARK: 每日备份 (公用图库)

    func testEmptyLibraryIsNotBackedUp() async throws {
        try await LibraryBackup.daily()
        XCTAssertEqual(LibraryBackup.list(), [])
    }

    func testDailyInterval() async throws {
        _ = try await Catalog.shared.importItems([item("/a/1.jpg")])
        try await LibraryBackup.daily()
        XCTAssertEqual(LibraryBackup.list().count, 1, "第一次就备份")
        try await LibraryBackup.daily()
        XCTAssertEqual(LibraryBackup.list().count, 1, "同一天不重复")

        try fm.removeItem(at: LibraryBackup.folder(in: Catalog.supportDirectory))
        try fakeBackup(stamp.string(from: .now.addingTimeInterval(-25 * 3600)), in: Catalog.supportDirectory)
        try await LibraryBackup.daily()
        let list = LibraryBackup.list()
        XCTAssertEqual(list.count, 2, "过了一天再备份")
        let newest = try XCTUnwrap(list.first.flatMap(LibraryBackup.date))
        XCTAssertLessThan(abs(newest.timeIntervalSinceNow), 60)
        let n = try await Catalog(url: list[0]).counts().all
        XCTAssertEqual(n, 1)
    }

    /// 系统时间曾经调错, 留下了日期在未来的备份
    func testFutureDatedBackupDoesNotStopDailyBackup() async throws {
        _ = try await Catalog.shared.importItems([item("/a/1.jpg")])
        try fakeBackup(stamp.string(from: .now.addingTimeInterval(400 * 86400)), in: Catalog.supportDirectory)
        try await LibraryBackup.daily()
        let n = LibraryBackup.list().count
        XCTAssertEqual(n, 2)
    }
}
