@testable import DevelopFilm
import XCTest

/// 图库或备份暂时不在原处时, 必须报错或说明原因, 不能悄悄换成空的。每个用例用自己的图库文件夹
final class DataSafetyTests: FileTestCase {
    private var lib: URL { dir.appending(path: "lib", directoryHint: .isDirectory) }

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
    private func fakeBackup(_ time: String, in support: URL) throws {
        let f = LibraryBackup.folder(in: support)
        try fm.createDirectory(at: f, withIntermediateDirectories: true)
        try Data("旧备份".utf8).write(to: f.appending(path: "Library-\(time).db"))
    }

    /// 图库文件不见了或坏了, 而备份文件夹暂时读不出来 (没有权限, 或指向没接的磁盘): 不能当成没有备份, 新建空图库
    func testUnreadableBackupFolderIsNotNoBackup() async throws {
        let folder = LibraryBackup.folder(in: lib), db = lib.appending(path: "Library.db"), away = dir.appending(path: "away")
        func lock(_ on: Bool) throws { try fm.setAttributes([.posixPermissions: on ? 0 : 0o755], ofItemAtPath: folder.path) }
        func unplug(_ on: Bool) throws {
            if on { try fm.moveItem(at: folder, to: away); try fm.createSymbolicLink(at: folder, withDestinationURL: dir.appending(path: "没接的磁盘")) }
            else { try fm.removeItem(at: folder); try fm.moveItem(at: away, to: folder) }
        }
        defer { try? lock(false) }
        for (hide, ruin) in [(lock, false), (lock, true), (unplug, false), (unplug, true)] {
            var c: Catalog? = try open().catalog
            _ = try await c!.importItems([item("/a/\(UUID().uuidString).jpg")])
            let all = try await c!.counts().all
            try await LibraryBackup.make(c!, in: lib)
            try await quit(&c)
            for tail in ["-wal", "-shm"] { try? fm.removeItem(atPath: db.path + tail) }
            if ruin { try Data(repeating: 0x5a, count: 9000).write(to: db) } else { try fm.removeItem(at: db) }
            try hide(true)
            let before = Set(try fm.contentsOfDirectory(atPath: lib.path))
            do {
                let r = try open()
                XCTFail("应说明原因并停下, 却打开了: \(r.note ?? "没有提示")")
            } catch { XCTAssertTrue(error.localizedDescription.contains("备份文件夹"), error.localizedDescription) }
            XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: lib.path)), before, "没有改动任何文件")
            try hide(false)
            let r = try open(), n = try await r.catalog.counts().all
            XCTAssertEqual(n, all, "备份读得到之后照常恢复")
            XCTAssertTrue(r.note?.contains("已自动恢复") == true, r.note ?? "没有提示")
        }
    }

    /// 应用开着时图库文件被移走: 不能存下一份空的「最新备份」, 也不能在原处留下空图库, 否则下次打开就悄悄变空
    func testBackupFailsWhenLibraryFileIsGone() async throws {
        var c: Catalog? = try open().catalog
        _ = try await c!.importItems([item("/a/1.jpg")])
        let good = try await LibraryBackup.make(c!, in: lib), db = lib.appending(path: "Library.db")
        for tail in ["", "-wal", "-shm"] { try? fm.moveItem(atPath: db.path + tail, toPath: dir.path + "/moved.db" + tail) }
        do {
            try await LibraryBackup.make(c!, in: lib)
            XCTFail("图库文件不在, 备份应报错")
        } catch { XCTAssertTrue(error.localizedDescription.contains("找不到"), error.localizedDescription) }
        XCTAssertEqual(LibraryBackup.list(in: lib).map(\.lastPathComponent), [good.lastPathComponent])
        XCTAssertFalse(fm.fileExists(atPath: db.path))
        c = nil
        let r = try open(), n = try await r.catalog.counts().all
        XCTAssertEqual(n, 1)
        XCTAssertTrue(r.note?.contains("找不到图库数据库文件") == true, r.note ?? "没有提示")
    }

    /// 选好了要恢复的备份、应用还没退出时又备份了一次: 所选的那份不能被当成旧备份清理掉
    func testChosenBackupIsNotCleanedUp() async throws {
        let c = try open().catalog
        for d in 1...7 { try fakeBackup("2024010\(d)-120000", in: lib) }
        let chosen = LibraryBackup.folder(in: lib).appending(path: "Library-20240102-120000.db")
        try LibraryBackup.scheduleRestore(chosen, in: lib)
        try await LibraryBackup.make(c, in: lib)
        XCTAssertTrue(fm.fileExists(atPath: chosen.path))
        XCTAssertFalse(fm.fileExists(atPath: chosen.path.replacingOccurrences(of: "0102-", with: "0101-")), "其余的照常清理")
    }
}
