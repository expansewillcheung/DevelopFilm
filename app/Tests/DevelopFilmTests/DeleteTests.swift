@testable import DevelopFilm
import XCTest

/// 永久删除时原文件读不到的几种情况。真正移动文件的用例在 TrashFileTests
final class DeleteTests: TestCase {
    private let fm = FileManager.default

    /// 只列前 10 个时要说明一共多少
    func testLongFailureListSaysHowMany() async throws {
        let c = try Catalog(url: dir.appending(path: "t.db")), folder = dir.appending(path: "locked", directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (0..<13).map { folder.appending(path: "\($0).jpg") }
        for u in files { try Data([1]).write(to: u) }
        _ = try await c.importItems(files.map { item($0.path) })
        let ids = try await c.cells(AssetFilter()).map(\.id)
        // 看不到里面的文件, 也就不会真的移动
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        do {
            try await c.remove(ids, moveFilesToTrash: true)
            XCTFail("应提示有文件没移走")
        } catch let e as CatalogError {
            XCTAssertTrue(e.message.contains("13 个") && e.message.contains("另外 3 个"), e.message)
        }
        let left = try await c.cells(AssetFilter()).count
        XCTAssertEqual(left, 13)
    }

    /// 硬盘接着而文件不在, 才是真的没有了
    func testMountedVolumeWithoutFileIsGone() throws {
        let base = dir.appending(path: "volumes", directoryHint: .isDirectory), mount = base.appending(path: "m", directoryHint: .isDirectory)
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        let image = dir.appending(path: "d.dmg").path
        guard try hdiutil("create", "-size", "20m", "-fs", "HFS+", "-volname", "dfdelete", image) == 0,
              try hdiutil("attach", image, "-nobrowse", "-noautoopen", "-mountpoint", mount.path) == 0 else { throw XCTSkip("无法挂载临时磁盘映像") }
        var attached = true
        defer { if attached { _ = try? hdiutil("detach", mount.path, "-force") } }
        XCTAssertEqual(Catalog.original(at: mount.path + "/没有.jpg", volumes: base.path), .gone)
        try Data([1]).write(to: mount.appending(path: "有.jpg"))
        XCTAssertEqual(Catalog.original(at: mount.path + "/有.jpg", volumes: base.path), .present)
        attached = try hdiutil("detach", mount.path, "-force") != 0
        XCTAssertFalse(attached)
        XCTAssertEqual(Catalog.original(at: mount.path + "/有.jpg", volumes: base.path), .offline(volume: "m"))
    }

    private func hdiutil(_ args: String...) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = args
        (p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
}
