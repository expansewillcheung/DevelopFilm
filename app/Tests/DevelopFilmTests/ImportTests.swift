@testable import DevelopFilm
import ImageIO
import TestHarness
import UniformTypeIdentifiers
import XCTest

/// 要用公用 (隔离的) 图库与「图片」文件夹的用例: 前后都清空, 后台分析暂停
class FileTestCase: TestCase {
    let fm = FileManager.default
    static let copies = URL.picturesDirectory.appending(path: "DevelopFilm", directoryHint: .isDirectory)

    /// 「图片」与图库都在 DEVELOPFILM_HOME 之内才继续
    static func requireIsolation() throws {
        try Harness.prepare()
        let home = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["DEVELOPFILM_HOME"])).resolvingSymlinksInPath().path + "/"
        for u in [URL.picturesDirectory, Catalog.supportDirectory, Catalog.cacheDirectory] {
            guard u.resolvingSymlinksInPath().path.hasPrefix(home) else { throw CatalogError(message: "\(u.path) 不在临时目录内") }
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        try Self.requireIsolation()
        await MainActor.run { AnalysisQueue.shared.isPaused = true }
        await eventually("后台分析停下") { await !AnalysisQueue.shared.isRunning }
        try await reset()
    }
    override func tearDown() async throws {
        try Self.requireIsolation()
        try await reset()
        await MainActor.run { AnalysisQueue.shared.isPaused = false }
        try await super.tearDown()
    }
    private func reset() async throws {
        for scope in [AssetScope.all, .trash] {
            try await Catalog.shared.remove(ids(scope), moveFilesToTrash: false)
        }
        try? fm.removeItem(at: Self.copies)
        try? fm.removeItem(at: LibraryBackup.folder(in: Catalog.supportDirectory))
    }

    /// 同 XCTUnwrap, 但参数里可以有 await
    func need<T>(_ v: T?) throws -> T { try XCTUnwrap(v) }

    func ids(_ scope: AssetScope = .all, pairs: Bool = false, in c: Catalog = .shared) async throws -> [Int64] {
        var f = AssetFilter()
        (f.scope, f.pairs, f.sort, f.ascending) = (scope, pairs, .added, true)
        return try await c.cells(f).map(\.id)
    }
    func assets(pairs: Bool = false, in c: Catalog = .shared) async throws -> [AssetDetail] {
        var out: [AssetDetail] = []
        for id in try await ids(pairs: pairs, in: c) { if let d = try await c.detail(id) { out.append(d) } }
        return out
    }

    /// 文件夹里全部文件 (含隐藏) 的相对路径
    func files(_ folder: URL) -> [String] {
        ((try? fm.subpathsOfDirectory(atPath: folder.path)) ?? []).filter {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: folder.appending(path: $0).path, isDirectory: &isDir) && !isDir.boolValue
        }.sorted()
    }

    /// 生成一张纯色 JPEG。shade 不同则内容不同; date 为 EXIF 拍摄时间
    @discardableResult
    func photo(_ path: String, shade: Double, date: String? = "2024:03:05 10:00:00", size: CGSize = CGSize(width: 60, height: 40)) throws -> URL {
        let u = dir.appending(path: path)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        let c = try XCTUnwrap(ImageSupport.bitmap(Int(size.width), Int(size.height), ImageSupport.sRGB))
        c.setFillColor(CGColor(srgbRed: shade, green: 0.4, blue: 1 - shade, alpha: 1))
        c.fill(CGRect(origin: .zero, size: size))
        let data = NSMutableData()
        let d = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let exif: [CFString: Any] = date.map { [kCGImagePropertyExifDateTimeOriginal: $0] } ?? [:]
        CGImageDestinationAddImage(d, try XCTUnwrap(c.makeImage()), [kCGImagePropertyExifDictionary: exif] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(d))
        try (data as Data).write(to: u)
        return u
    }

    func copyIn(_ urls: [URL]) async throws -> ImportResult { try await Importer.shared.importItems(urls, mode: .copy) { _ in } }
}

/// 复制导入
final class ImportTests: FileTestCase {
    private var card: URL { dir.appending(path: "card", directoryHint: .isDirectory) }
    private func contents(_ folder: URL) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: files(folder).map { ($0, try Data(contentsOf: folder.appending(path: $0))) })
    }

    /// 跨年的两张各进各的日期; 原文件的内容与修改时间都不变
    func testCopiesGoToCaptureDayAndOriginalsStay() async throws {
        let a = try photo("card/A.JPG", shade: 0.1, date: "2023:12:31 23:59:59"), b = try photo("card/B.JPG", shade: 0.2, date: "2024:01:01 00:00:00")
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        for u in [a, b] { try fm.setAttributes([.modificationDate: old], ofItemAtPath: u.path) }
        let before = try contents(card)

        let r = try await copyIn([card])
        XCTAssertEqual(r.added, 2)
        XCTAssertEqual(r.failed, [])
        XCTAssertEqual(try contents(Self.copies), ["2023/12-31/A.JPG": before["A.JPG"], "2024/01-01/B.JPG": before["B.JPG"]])
        XCTAssertEqual(try contents(card), before, "原文件不变")
        for u in [a, b] { XCTAssertEqual(try fm.attributesOfItem(atPath: u.path)[.modificationDate] as? Date, old) }
        let paths = try await assets().map { $0.url.resolvingSymlinksInPath().path }
        let copies = Self.copies.resolvingSymlinksInPath().path
        XCTAssertEqual(paths, ["\(copies)/2023/12-31/A.JPG", "\(copies)/2024/01-01/B.JPG"], "图库指向复制后的文件")
    }

    func testSameNameNeverOverwrites() async throws {
        for i in 1...3 {
            let u = try photo("card\(i)/IMG_0001.JPG", shade: Double(i) / 4)
            let r = try await copyIn([u])
            XCTAssertEqual(r.added, 1)
        }
        let stored = try contents(Self.copies)
        XCTAssertEqual(stored.keys.sorted(), ["2024/03-05/IMG_0001-1.JPG", "2024/03-05/IMG_0001-2.JPG", "2024/03-05/IMG_0001.JPG"])
        for (i, name) in [(1, "IMG_0001"), (2, "IMG_0001-1"), (3, "IMG_0001-2")] {
            XCTAssertEqual(stored["2024/03-05/\(name).JPG"], try Data(contentsOf: dir.appending(path: "card\(i)/IMG_0001.JPG")), name)
        }
    }

    /// 其中一张因重名带了序号, 再次导入也要认得出来
    func testImportingSameCardTwiceAddsNothing() async throws {
        try photo("card/100/IMG_1.JPG", shade: 0.1)
        try photo("card/101/IMG_1.JPG", shade: 0.5)
        try photo("card/101/IMG_2.JPG", shade: 0.9)
        let first = try await copyIn([card])
        XCTAssertEqual(first.added, 3)
        let stored = try contents(Self.copies)
        let again = try await copyIn([card])
        XCTAssertEqual(again.added, 0)
        XCTAssertEqual(again.skipped, 3)
        XCTAssertEqual(try contents(Self.copies), stored)
        let n = try await ids().count
        XCTAssertEqual(n, 3)
    }

    /// 多个子文件夹里同名不同内容, 并发复制时一张都不能少
    func testSameNamesInOneBatchAllSurvive() async throws {
        for i in 0..<24 { try photo("card/\(i)/IMG_0001.JPG", shade: Double(i) / 24) }
        let r = try await copyIn([card])
        XCTAssertEqual(r.added, 24)
        XCTAssertEqual(r.failed, [])
        XCTAssertEqual(Set(try contents(Self.copies).values), Set(try contents(card).values))
        let stored = try await assets()
        XCTAssertEqual(Set(stored.map(\.path)).count, 24)
        for d in stored { XCTAssertTrue(fm.fileExists(atPath: d.path), d.path) }
    }

    // MARK: RAW+JPEG (RAW 用改了扩展名的 JPEG 代替, 配对只看文件名)

    func testPairStaysPairAfterNumbering() async throws {
        for i in 1...2 {
            let raw = try photo("card\(i)/DSC_0001.NEF", shade: Double(i) * 0.2), jpg = try photo("card\(i)/DSC_0001.JPG", shade: Double(i) * 0.2 + 0.1)
            let r = try await copyIn([raw, jpg])
            XCTAssertEqual(r.added, 2, "\(r.failed)")
        }
        try await checkPairs(expected: 2)
    }

    /// 当天文件夹里已有另一台相机的同名 JPEG (没有 RAW)
    func testPairIsNotMixedWithAnotherPhoto() async throws {
        let other = try photo("cardA/DSC_0001.JPG", shade: 0.9)
        _ = try await copyIn([other])
        try photo("cardB/DSC_0001.NEF", shade: 0.1)
        try photo("cardB/DSC_0001.JPG", shade: 0.2)
        let r = try await copyIn([dir.appending(path: "cardB")])
        XCTAssertEqual(r.added, 2)

        let shown = try await assets(pairs: true)
        let otherData = try Data(contentsOf: other)
        XCTAssertTrue(shown.contains { (try? Data(contentsOf: $0.url)) == otherData }, "先导入的照片从图库里消失了")
        try await checkPairs(expected: 1, bug: true)
    }

    /// 上面错配的后果: 删除后导入的那张 RAW, 不能连累先导入的照片
    func testDeletingRawNeverRemovesAnotherCamerasPhoto() async throws {
        let other = try photo("cardA/DSC_0001.JPG", shade: 0.9), otherData = try Data(contentsOf: other)
        _ = try await copyIn([other])
        try photo("cardB/DSC_0001.NEF", shade: 0.1)
        try photo("cardB/DSC_0001.JPG", shade: 0.2)
        _ = try await copyIn([dir.appending(path: "cardB")])
        let raw = try await need(assets().first { $0.isRaw })
        try await Catalog.shared.mark([raw.id], trashed: true)
        try await Catalog.shared.remove([raw.id], moveFilesToTrash: false)
        let left = try await assets()
        XCTAssertTrue(left.contains { (try? Data(contentsOf: $0.url)) == otherData })
    }

    /// 一批里多个文件夹各有同名的一对
    func testPairsFromManyFoldersInOneBatch() async throws {
        for i in 0..<12 {
            try photo("card/\(i)/DSC_0001.NEF", shade: Double(i) / 24)
            try photo("card/\(i)/DSC_0001.JPG", shade: Double(i + 12) / 24)
        }
        let r = try await copyIn([card])
        XCTAssertEqual(r.added, 24)
        try await checkPairs(expected: 12, bug: true)
    }

    /// 图库里同名的 RAW 与 JPEG 必须来自同一个来源文件夹
    private func checkPairs(expected: Int, bug: Bool = false) async throws {
        var origin: [Data: String] = [:]
        for f in files(dir) { origin[try Data(contentsOf: dir.appending(path: f))] = (f as NSString).deletingLastPathComponent }
        let all = try await assets()
        var good = 0
        for raw in all where raw.isRaw {
            let twin = all.first { !$0.isRaw && $0.url.deletingPathExtension() == raw.url.deletingPathExtension() }
            if let twin, try origin[Data(contentsOf: raw.url)] == origin[Data(contentsOf: twin.url)] { good += 1 }
        }
        let o = XCTExpectedFailure.Options()
        o.isStrict = false
        o.isEnabled = bug
        XCTExpectFailure("BUG-F1: RAW 与 JPEG 分别编号, 加序号后拆散或错配", options: o) {
            XCTAssertEqual(good, expected, "配对正确的 RAW+JPEG")
        }
    }

    // MARK: 日期与文件名

    func testWithoutEXIFUsesFileTime() async throws {
        let u = try photo("card/plain.JPG", shade: 0.3, date: nil)
        let day = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2019, month: 7, day: 8, hour: 12)))
        try fm.setAttributes([.creationDate: day, .modificationDate: day], ofItemAtPath: u.path)
        _ = try await copyIn([u])
        XCTAssertEqual(files(Self.copies), ["2019/07-08/plain.JPG"])
        let taken = try await assets().first?.taken
        XCTAssertEqual(taken, day)
    }

    func testUnusualFileNames() async throws {
        let names = ["旅行 第一天.JPG", "🌅 日出.JPG", "100%25 a#b?.JPG", "café.JPG", "a.b.c.JPG"]
        for (i, n) in names.enumerated() { try photo("card/\(n)", shade: Double(i) / 5) }
        let r = try await copyIn([card])
        XCTAssertEqual(r.failed, [])
        let stored = try await assets()
        XCTAssertEqual(Set(stored.map(\.name)), Set(names))
        for d in stored { XCTAssertEqual(try Data(contentsOf: d.url), try Data(contentsOf: card.appending(path: d.name)), d.name) }
        let again = try await copyIn([card])
        XCTAssertEqual(again.added, 0)
        XCTAssertEqual(files(Self.copies).count, names.count)
    }

    /// 同一张照片只是文件名大小写不同时, 磁盘上仍是同一个文件, 图库里也只能有一条
    func testCaseOnlyRenameIsStillTheSamePhoto() async throws {
        let a = try photo("card/IMG_5.JPG", shade: 0.3)
        try XCTSkipUnless(fm.fileExists(atPath: card.appending(path: "img_5.jpg").path), "磁盘区分大小写")
        _ = try await copyIn([a])
        let b = dir.appending(path: "img_5.jpg")
        try fm.copyItem(at: a, to: b)
        let r = try await copyIn([b])
        XCTAssertEqual(files(Self.copies).count, 1)
        XCTAssertEqual(r.added, 0)
    }

    // MARK: 失败与取消

    func testBrokenFileLeavesNothingBehind() async throws {
        try photo("card/good.JPG", shade: 0.4)
        try Data().write(to: card.appending(path: "empty.JPG"))
        try Data("这不是照片".utf8).write(to: card.appending(path: "text.JPG"))
        let r = try await copyIn([card])
        XCTAssertEqual(r.added, 1)
        XCTAssertEqual(r.failed.count, 2)
        XCTAssertEqual(files(Self.copies), ["2024/03-05/good.JPG"])
    }

    /// 打不开的子文件夹里可能有照片, 不能当作没有
    func testUnreadableFolderIsReported() async throws {
        try photo("card/A.JPG", shade: 0.1)
        let locked = try photo("card/锁住/B.JPG", shade: 0.2).deletingLastPathComponent()
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let r = try await Importer.shared.importItems([card], mode: .reference) { _ in }
        XCTAssertEqual(r.added, 1)
        XCTAssertEqual(r.failed.count, 1)
        XCTAssertTrue(r.failed.first?.hasPrefix("锁住") == true, "\(r.failed)")
    }

    /// 目标文件夹写不进去: 说明是哪张, 不入库, 其余照常
    func testUnwritableDestinationIsReported() async throws {
        let day = Self.copies.appending(path: "2024/03-05")
        try fm.createDirectory(at: day, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: day.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: day.path) }
        try photo("card/locked.JPG", shade: 0.1)
        try photo("card/fine.JPG", shade: 0.2, date: "2024:03:06 10:00:00")
        let r = try await copyIn([card])
        XCTAssertEqual(r.added, 1)
        XCTAssertEqual(r.failed.count, 1)
        XCTAssertTrue(r.failed.first?.hasPrefix("locked.JPG") == true, "\(r.failed)")
        XCTAssertEqual(files(Self.copies), ["2024/03-06/fine.JPG"])
        let names = try await assets().map(\.name)
        XCTAssertEqual(names, ["fine.JPG"])
    }

    func testCancelLeavesNoPartialFiles() async throws {
        let count = 1500
        let one = try photo("one.JPG", shade: 0.6, size: CGSize(width: 900, height: 600))
        try fm.createDirectory(at: card, withIntermediateDirectories: true)
        for i in 0..<count { try fm.linkItem(at: one, to: card.appending(path: "\(i).JPG")) }

        let card = card
        let task = Task { try await Importer.shared.importItems([card], mode: .copy) { p in
            if p.done < p.total { withUnsafeCurrentTask { $0?.cancel() } }
        } }
        do {
            let r = try await task.value
            XCTFail("应在中途取消, 却导入了 \(r.added) 张")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }

        let left = files(Self.copies), whole = try Data(contentsOf: one)
        XCTAssertGreaterThan(left.count, 0)
        XCTAssertLessThan(left.count, count)
        for f in left { XCTAssertEqual(try Data(contentsOf: Self.copies.appending(path: f)), whole, "\(f) 不完整") }
        let n = try await ids().count
        XCTAssertEqual(n, 0, "取消后不入库")

        // 重新导入: 已复制的直接沿用, 不再多出一份
        let r = try await copyIn([card])
        XCTAssertEqual(r.added, count)
        XCTAssertEqual(files(Self.copies).count, count)
    }

    // MARK: 不该复制的情况

    func testReferenceImportCopiesNothing() async throws {
        let u = try photo("card/A.JPG", shade: 0.1)
        let r = try await Importer.shared.importItems([card], mode: .reference) { _ in }
        XCTAssertEqual(r.added, 1)
        XCTAssertEqual(files(Self.copies), [])
        let path = try await assets().first?.url.resolvingSymlinksInPath()
        XCTAssertEqual(path, u.resolvingSymlinksInPath())
    }

    /// 重新导入仍在废纸篓里的一对: 单独报告, 不自动恢复, 按下恢复后两张都回来, 可撤销
    @MainActor func testTrashedPhotosAreReportedAndRestorable() async throws {
        try photo("card/A.NEF", shade: 0.1)
        try photo("card/A.JPG", shade: 0.2)
        try photo("card/B.JPG", shade: 0.3)
        _ = try await copyIn([card])
        let raw = try await need(assets().first { $0.isRaw }).id
        try await Catalog.shared.mark([raw], trashed: true)
        let r = try await copyIn([card])
        XCTAssertEqual([r.added, r.skipped, r.trashed.count], [0, 3, 2])
        var n = [try await ids().count, try await ids(.trash).count]
        XCTAssertEqual(n, [1, 2], "不自动恢复")

        // 只选 RAW 时, 恢复也要带上同名 JPEG
        let one = try await copyIn([card.appending(path: "A.NEF")])
        XCTAssertEqual(one.trashed, [raw])
        let store = LibraryStore.shared
        store.undoManager.removeAllActions()
        try await store.restoreImported(one.trashed)
        n = [try await ids().count, try await ids(.trash).count]
        XCTAssertEqual(n, [3, 0])
        store.undoManager.undo()
        await eventually("撤销恢复") { ((try? await ids(.trash).count) ?? 0) == 2 }
        store.undoManager.removeAllActions()
        let again = try await copyIn([card.appending(path: "B.JPG")])
        XCTAssertEqual(again.trashed, [])
    }

    func testImportingLibraryFolderItselfAddsNothing() async throws {
        try photo("card/A.JPG", shade: 0.1)
        _ = try await copyIn([card])
        let r = try await copyIn([Self.copies])
        XCTAssertEqual(files(Self.copies), ["2024/03-05/A.JPG"])
        XCTAssertEqual(r.added, 0)
    }
}
