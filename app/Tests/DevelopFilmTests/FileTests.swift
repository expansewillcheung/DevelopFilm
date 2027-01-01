@testable import DevelopFilm
import CoreGraphics
import Darwin
import ImageIO
import XCTest

/// 原文件移到废纸篓。文件都放在临时磁盘映像里, 废纸篓也就在映像内, 不碰用户的废纸篓
final class TrashFileTests: FileTestCase {
    private var disk: URL!
    /// 空白映像只建一次 (约 1 秒), 每个用例复制一份
    private static let blank: URL? = {
        let u = URL.temporaryDirectory.appending(path: "df-blank-\(UUID().uuidString).dmg")
        return (try? hdiutil("create", "-size", "20m", "-fs", "HFS+", "-volname", "dftest", u.path)) == 0 ? u : nil
    }()
    override class func tearDown() {
        if let blank { try? FileManager.default.removeItem(at: blank) }
        super.tearDown()
    }

    override func setUp() async throws {
        try await super.setUp()
        // 异步 setUp 先于 setUpWithError 执行, 此时还没有 dir
        let base = URL.temporaryDirectory.appending(path: "df-disk-\(UUID().uuidString)", directoryHint: .isDirectory)
        let mount = base.appending(path: "m", directoryHint: .isDirectory), image = base.appending(path: "d.dmg")
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        addTeardownBlock {
            if Self.mountPoint(mount.path) == Self.real(mount.path) { _ = try? Self.hdiutil("detach", mount.path, "-force") }
            // 没卸载成功就留着映像, 不去删里面的东西
            if Self.mountPoint(mount.path) != Self.real(mount.path) { try? FileManager.default.removeItem(at: base) }
        }
        guard let blank = Self.blank else { throw XCTSkip("无法建立临时磁盘映像") }
        try fm.copyItem(at: blank, to: image)
        guard try Self.hdiutil("attach", image.path, "-nobrowse", "-noautoopen", "-mountpoint", mount.path) == 0,
              Self.mountPoint(mount.path) == Self.real(mount.path) else { throw XCTSkip("无法挂载临时磁盘映像") }
        disk = mount
    }

    private static func hdiutil(_ args: String...) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = args
        (p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
    private static func real(_ path: String) -> String? { realpath(path, nil).map { p in defer { free(p) }; return String(cString: p) } }
    /// 路径所在的卷
    private static func mountPoint(_ path: String) -> String? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        return withUnsafeBytes(of: &s.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    private func library(_ names: [String]) async throws -> Catalog {
        let c = try Catalog(url: dir.appending(path: "t.db"))
        for n in names { try Data(n.utf8).write(to: disk.appending(path: n)) }
        _ = try await c.importItems(names.map { item(disk.appending(path: $0).path, raw: $0.hasSuffix(".NEF")) })
        return c
    }
    private func id(_ name: String, _ c: Catalog) async throws -> Int64 { try await need(assets(in: c).first { $0.name == name }?.id) }

    /// 唯一会真正移动文件的入口: 图库里每个存在的文件都必须在映像内
    private func trash(_ names: [String], _ c: Catalog) async throws {
        for d in try await assets(in: c) where fm.fileExists(atPath: d.path) {
            guard let m = Self.mountPoint(d.path), m == Self.real(disk.path) else { throw CatalogError(message: "\(d.path) 不在磁盘映像里, 停止") }
        }
        var list: [Int64] = []
        for n in names { list.append(try await id(n, c)) }
        try await c.remove(list, moveFilesToTrash: true)
    }
    private func onDisk() throws -> [String] { try fm.contentsOfDirectory(atPath: disk.path).filter { !$0.hasPrefix(".") }.sorted() }
    /// 映像自己的废纸篓
    private func inTrash() -> [String: Data] {
        let folder = disk.appending(path: ".Trashes/\(getuid())")
        return Dictionary(uniqueKeysWithValues: files(folder).filter { !$0.hasPrefix(".") }.compactMap { n in (try? Data(contentsOf: folder.appending(path: n))).map { (n, $0) } })
    }

    func testFileGoesToTrashAndRecordIsRemoved() async throws {
        let c = try await library(["1.jpg", "2.jpg"])
        try await trash(["1.jpg"], c)
        XCTAssertEqual(try onDisk(), ["2.jpg"])
        XCTAssertEqual(inTrash(), ["1.jpg": Data("1.jpg".utf8)], "在废纸篓里, 可以找回")
        let left = try await assets(in: c).map(\.name)
        XCTAssertEqual(left, ["2.jpg"])
    }

    func testLockedFileStaysInLibraryAndIsReported() async throws {
        let c = try await library(["1.jpg", "锁定.jpg", "3.jpg"])
        try fm.setAttributes([.immutable: true], ofItemAtPath: disk.appending(path: "锁定.jpg").path)
        do {
            try await trash(["1.jpg", "锁定.jpg", "3.jpg"], c)
            XCTFail("应提示有文件没移走")
        } catch let e as CatalogError {
            XCTAssertTrue(e.message.contains("锁定.jpg"), e.message)
            XCTAssertFalse(e.message.contains("1.jpg") || e.message.contains("3.jpg"), e.message)
        }
        XCTAssertEqual(try onDisk(), ["锁定.jpg"])
        XCTAssertEqual(inTrash().keys.sorted(), ["1.jpg", "3.jpg"], "其余照常移走")
        let left = try await assets(in: c).map(\.name)
        XCTAssertEqual(left, ["锁定.jpg"])
    }

    func testRawTakesItsJPEGAlong() async throws {
        let c = try await library(["X.NEF", "X.JPG", "Y.JPG"])
        try await trash(["X.NEF"], c)
        XCTAssertEqual(try onDisk(), ["Y.JPG"])
        XCTAssertEqual(inTrash().keys.sorted(), ["X.JPG", "X.NEF"])
        let left = try await assets(in: c).map(\.name)
        XCTAssertEqual(left, ["Y.JPG"])
    }

    func testMissingFileOnlyRemovesRecord() async throws {
        let c = try await library(["1.jpg", "2.jpg"])
        try fm.removeItem(at: disk.appending(path: "1.jpg"))
        try await trash(["1.jpg", "2.jpg"], c)
        let left = try await assets(in: c)
        XCTAssertEqual(left, [])
        XCTAssertEqual(inTrash().keys.sorted(), ["2.jpg"])
    }

    func testRemoveFromLibraryOnlyKeepsFile() async throws {
        let c = try await library(["1.jpg"])
        let i = try await id("1.jpg", c)
        try await c.remove([i], moveFilesToTrash: false)
        XCTAssertEqual(try onDisk(), ["1.jpg"])
        XCTAssertEqual(inTrash(), [:])
        let left = try await assets(in: c)
        XCTAssertEqual(left, [])
    }
}

/// 缩略图缓存与导出边界
final class FileTests: FileTestCase {
    private let thumbs = ThumbnailService.shared

    private func add(_ u: URL) async throws -> AssetDetail {
        let known = Set(try await ids())
        let r = try await Importer.shared.importItems([u], mode: .reference) { _ in }
        XCTAssertEqual(r.failed, [])
        let id = try await need(ids().first { !known.contains($0) })
        return try await need(Catalog.shared.detail(id))
    }
    /// 中心一点的颜色, 0...255
    private func center(_ im: CGImage, in space: CGColorSpace = ImageSupport.sRGB) throws -> [Int] {
        let c = try XCTUnwrap(ImageSupport.bitmap(1, 1, space))
        c.draw(im, in: CGRect(x: -im.width / 2, y: -im.height / 2, width: im.width, height: im.height))
        let p = try XCTUnwrap(c.data).assumingMemoryBound(to: UInt8.self)
        return (0..<3).map { Int(p[$0]) }
    }
    private func close(_ a: [Int], _ b: [Int], _ limit: Int) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= limit } }
    private func thumb(_ d: AssetDetail, edited: Bool = false) async -> CGImage? { await thumbs.image(id: d.id, version: d.version, isEdited: edited, pixel: 128) }

    // MARK: 缩略图

    func testEditGetsNewThumbnail() async throws {
        let d = try await add(photo("a.jpg", shade: 0.3, size: CGSize(width: 300, height: 200)))
        let original = try await center(need(thumb(d)))
        var e = Edit.neutral
        e.exposure = 1.5
        try await Catalog.shared.saveEdit(e, for: [d.id])
        let edited = try await need(Catalog.shared.detail(d.id))
        let bright = try await center(need(thumb(edited, edited: true)))
        XCTAssertGreaterThan(bright[1], original[1] + 20, "提亮后缩略图也要变亮")
        try await Catalog.shared.saveEdit(nil, for: [d.id])
        let reverted = try await need(Catalog.shared.detail(d.id))
        let back = try await center(need(thumb(reverted)))
        XCTAssertTrue(close(back, original, 2), "还原后 \(back), 原来 \(original)")
    }

    /// 原文件所在硬盘拔掉后, 看过的照片仍有缩略图
    func testDiskCacheWorksWithoutOriginal() async throws {
        let u = try photo("a.jpg", shade: 0.3, size: CGSize(width: 300, height: 200))
        let d = try await add(u)
        let first = try await center(need(thumb(d)))
        _ = await thumbs.usage() // 等写盘队列走完
        thumbs.trimMemory()
        try fm.removeItem(at: u)
        XCTAssertNil(thumbs.cached(id: d.id, version: d.version, pixel: 128))
        let again = try await center(need(thumb(d)))
        XCTAssertTrue(close(again, first, 4), "\(again) \(first)")
    }

    func testClearFreesSpaceThenRegenerates() async throws {
        let d = try await add(photo("a.jpg", shade: 0.3, size: CGSize(width: 300, height: 200)))
        _ = await thumb(d)
        let used = await thumbs.usage()
        XCTAssertGreaterThan(used, 0)
        let freed = await thumbs.clear()
        XCTAssertEqual(freed, used)
        let empty = await thumbs.usage()
        XCTAssertEqual(empty, 0)
        XCTAssertNil(thumbs.cached(id: d.id, version: d.version, pixel: 128))
        let again = await thumb(d)
        XCTAssertNotNil(again)
        let refilled = await thumbs.usage()
        XCTAssertGreaterThan(refilled, 0)
        XCTAssertTrue(fm.fileExists(atPath: d.path), "原文件不受影响")
    }

    /// 超出上限时先清最久没看的; 刚看过的旧图留下
    func testBudgetDropsLeastRecentlyViewed() async throws {
        let saved = UserDefaults.standard.object(forKey: "cacheBudget")
        defer { UserDefaults.standard.set(saved, forKey: "cacheBudget") }
        _ = await thumbs.clear()
        var all: [AssetDetail] = []
        for i in 0..<4 { all.append(try await add(photo("\(i).jpg", shade: 0.3, size: CGSize(width: 300, height: 200)))) }
        for d in all { _ = await thumb(d) }
        let used = await thumbs.usage()
        for (i, d) in all.enumerated() {
            let folder = Catalog.cacheDirectory.appending(path: "thumbs/\(d.id & 255)")
            for f in files(folder) where f.hasPrefix("\(d.id)-") {
                try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(Double(i - 10) * 86400)], ofItemAtPath: folder.appending(path: f).path)
            }
        }
        thumbs.trimMemory()
        _ = await thumb(all[0]) // 0 最旧, 但刚又看过; 于是 1 成了最久没看的
        thumbs.budget = used - 1
        let after = await thumbs.usage()
        XCTAssertLessThan(after, used)
        XCTAssertGreaterThan(after, 0)

        thumbs.trimMemory()
        for d in all { try fm.removeItem(atPath: d.path) }
        var kept: [Bool] = []
        for d in all { kept.append(await thumb(d) != nil) }
        XCTAssertEqual(kept, [true, false, true, true])
    }

    func testMissingFileHasNoThumbnailUntilItReturns() async throws {
        let u = try photo("a.jpg", shade: 0.3), away = dir.appending(path: "away.jpg")
        let d = try await add(u)
        try fm.moveItem(at: u, to: away)
        let none = await thumb(d)
        XCTAssertNil(none)
        try fm.moveItem(at: away, to: u)
        let back = await thumb(d)
        XCTAssertNotNil(back)
    }

    // MARK: 导出

    private func out() throws -> URL {
        let u = dir.appending(path: "out", directoryHint: .isDirectory)
        try fm.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private func export(_ d: [AssetDetail], to folder: URL, _ change: (inout ExportOptions) -> Void = { _ in }) async {
        var o = ExportOptions()
        change(&o)
        let bad = await Exporter.shared.export(d.map(\.id), options: o, to: folder) { _, _ in }
        XCTAssertEqual(bad, [])
    }
    private func size(_ u: URL) throws -> [Int?] {
        let p = try properties(u)
        return [p["PixelWidth"] as? Int, p["PixelHeight"] as? Int]
    }

    func testLongEdgeNeverEnlarges() async throws {
        let wide = try await add(photo("wide.jpg", shade: 0.3, size: CGSize(width: 300, height: 200)))
        let tall = try await add(photo("tall.jpg", shade: 0.3, size: CGSize(width: 200, height: 300)))
        let folder = try out()
        await export([wide, tall], to: folder) { $0.longEdge = 4000 }
        XCTAssertEqual(try size(folder.appending(path: "wide.jpg")), [300, 200])
        XCTAssertEqual(try size(folder.appending(path: "tall.jpg")), [200, 300])
        await export([wide, tall], to: folder) { ($0.longEdge, $0.suffix) = (150, "-s") }
        XCTAssertEqual(try size(folder.appending(path: "wide-s.jpg")), [150, 100])
        XCTAssertEqual(try size(folder.appending(path: "tall-s.jpg")), [100, 150])
    }

    func testSuffixWithSlashStaysInFolder() async throws {
        let d = try await add(photo("a.jpg", shade: 0.3)), folder = try out()
        for f in [ExportOptions.Format.jpeg, .original] { await export([d], to: folder) { ($0.format, $0.suffix) = (f, "/../2024/\(f)") } }
        XCTAssertEqual(files(folder), ["a-..-2024-jpeg.jpg", "a-..-2024-original.jpg"])
    }

    /// 导出到原文件所在文件夹、以及同名的两张, 都不能覆盖已有文件
    func testExportNeverOverwrites() async throws {
        let a = try await add(photo("one/a.jpg", shade: 0.1)), b = try await add(photo("two/a.jpg", shade: 0.9))
        let folder = a.url.deletingLastPathComponent(), before = try Data(contentsOf: a.url)
        await export([a, b], to: folder)
        await export([b], to: folder) { $0.format = .original }
        XCTAssertEqual(files(folder), ["a-1.jpg", "a-2.jpg", "a-3.jpg", "a.jpg"])
        XCTAssertEqual(try Data(contentsOf: a.url), before)
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: "a-3.jpg")), try Data(contentsOf: b.url), "原始文件逐字节相同")
        let reds = try ["a-1", "a-2"].map { try center(XCTUnwrap(ImageSupport.thumbnail(folder.appending(path: "\($0).jpg"), pixel: 60)))[0] }
        XCTAssertLessThan(reds[0], reds[1], "两张各是各的")
    }

    func testQualityChangesFileSize() async throws {
        let d = try await add(TestData.small("burst-1.jpg")), folder = try out()
        for f in [ExportOptions.Format.jpeg, .heif] {
            var sizes: [Int] = []
            for q in [0.2, 0.6, 0.95] {
                await export([d], to: folder) { ($0.format, $0.quality, $0.longEdge, $0.suffix) = (f, q, 800, "-\(q)") }
                sizes.append(try XCTUnwrap(fm.attributesOfItem(atPath: folder.appending(path: "burst-1-\(q).\(f.ext)").path)[.size] as? Int))
            }
            XCTAssertLessThan(sizes[0], sizes[1], "\(f) \(sizes)")
            XCTAssertLessThan(sizes[1], sizes[2], "\(f) \(sizes)")
        }
    }

    func testCancelledExportLeavesOnlyWholeFiles() async throws {
        var all: [AssetDetail] = []
        for i in 0..<4 { all.append(try await add(photo("\(i).jpg", shade: 0.3, size: CGSize(width: 1200, height: 800)))) }
        let folder = try out(), list = all.map(\.id)
        let task = Task { await Exporter.shared.export(list, options: .init(), to: folder) { i, _ in
            if i == 2 { withUnsafeCurrentTask { $0?.cancel() } }
        } }
        let bad = await task.value
        XCTAssertEqual(bad, [], "用户取消不算失败")
        XCTAssertEqual(files(folder), ["0.jpg", "1.jpg"], "没有隐藏的临时文件")
        for f in files(folder) { XCTAssertEqual(try size(folder.appending(path: f)), [1200, 800]) }
    }

    /// 写入的色彩配置正确, 且按它读出来颜色不变
    func testColorProfileMatchesPixels() async throws {
        let u = try photo("a.jpg", shade: 0.8, size: CGSize(width: 64, height: 64)), d = try await add(u), folder = try out()
        let want = try center(XCTUnwrap(ImageSupport.thumbnail(u, pixel: 64)))
        for f in [ExportOptions.Format.jpeg, .heif, .tiff16, .png] {
            var raw: [[Int]] = []
            for (space, profile) in [(ExportOptions.Space.sRGB, "sRGB"), (.displayP3, "Display P3")] {
                await export([d], to: folder) { ($0.format, $0.colorSpace, $0.suffix) = (f, space, "-\(space)") }
                let file = folder.appending(path: "a-\(space).\(f.ext)")
                let name = try properties(file)["ProfileName"] as? String
                XCTAssertTrue(name?.hasPrefix(profile) == true, "\(f) \(space): \(name ?? "没有色彩配置")")
                let s = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil)), im = try XCTUnwrap(CGImageSourceCreateImageAtIndex(s, 0, nil))
                let got = try center(im)
                XCTAssertTrue(close(got, want, 5), "\(f) \(space): \(got), 应为 \(want)")
                // 按文件自己的色彩空间读 = 不转换的原始数值
                raw.append(try center(im, in: space.cg))
            }
            XCTAssertGreaterThan(raw[0][0], raw[1][0] + 5, "\(f): 同一颜色在 P3 里红色数值更小")
        }
    }
}
