@testable import DevelopFilm
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// 导出时的地点、成对文件与写盘失败
final class ExportTests: FileTestCase {
    /// 各处地点文字都带 Secret, 其余带 Keep; 经纬度另查
    private static let xmp = """
    <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
    <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about=""
     xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:tiff="http://ns.adobe.com/tiff/1.0/"
     xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/" xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
     exif:GPSLatitude="31,14.5N" exif:GPSLongitude="121,29.1E" photoshop:City="SecretCity" photoshop:Headline="KeepHeadline" tiff:Make="KeepMake">
     <photoshop:State>SecretState</photoshop:State><photoshop:Country>SecretCountry</photoshop:Country>
     <Iptc4xmpCore:Location>SecretStreet</Iptc4xmpCore:Location><Iptc4xmpCore:CountryCode>SecretCode</Iptc4xmpCore:CountryCode>
     <Iptc4xmpExt:LocationCreated><rdf:Bag><rdf:li rdf:parseType="Resource"><Iptc4xmpExt:City>SecretCreated</Iptc4xmpExt:City></rdf:li></rdf:Bag></Iptc4xmpExt:LocationCreated>
     <Iptc4xmpExt:LocationShown><rdf:Bag><rdf:li rdf:parseType="Resource"><Iptc4xmpExt:Sublocation>SecretShown</Iptc4xmpExt:Sublocation></rdf:li></rdf:Bag></Iptc4xmpExt:LocationShown>
     <dc:rights><rdf:Alt><rdf:li xml:lang="x-default">KeepRights</rdf:li></rdf:Alt></dc:rights>
    </rdf:Description></rdf:RDF></x:xmpmeta>
    <?xpacket end="w"?>
    """
    private static let types: [(String, UTType)] = [("jpg", .jpeg), ("heic", .heic), ("tif", .tiff), ("png", .png)]

    /// 带渐变的小图, EXIF、IPTC、XMP 里都写了地点。type 与扩展名可以不同: 冒充 RAW
    private func located(_ name: String, _ type: UTType) throws -> URL {
        let u = dir.appending(path: name)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        let c = try XCTUnwrap(ImageSupport.bitmap(160, 120, ImageSupport.sRGB))
        for x in 0..<160 { c.setFillColor(CGColor(srgbRed: Double(x) / 160, green: 0.4, blue: 0.7, alpha: 1)); c.fill(CGRect(x: x, y: 0, width: 1, height: x)) }
        let d = try XCTUnwrap(CGImageDestinationCreateWithURL(u as CFURL, type.identifier as CFString, 1, nil))
        let m = try XCTUnwrap(CGImageMetadataCreateFromXMPData(Data(Self.xmp.utf8) as CFData))
        CGImageDestinationAddImageAndMetadata(d, try XCTUnwrap(c.makeImage()), m, nil)
        XCTAssertTrue(CGImageDestinationFinalize(d))
        XCTAssertTrue(try raw(u).contains("SecretCity"), "样片应带地点")
        XCTAssertNotNil(try properties(u)[kCGImagePropertyGPSDictionary as String], "样片应带 GPS")
        return u
    }
    private func raw(_ u: URL) throws -> String { String(decoding: try Data(contentsOf: u), as: UTF8.self) }
    private func pixels(_ u: URL) throws -> Data {
        let s = try XCTUnwrap(CGImageSourceCreateWithURL(u as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(s, 0, nil)?.dataProvider?.data) as Data
    }
    private func add(_ u: URL) async throws -> Int64 {
        let known = Set(try await ids()), r = try await Importer.shared.importItems([u], mode: .reference) { _ in }
        XCTAssertEqual(r.failed, [])
        return try await need(ids().first { !known.contains($0) })
    }
    private func out(_ name: String = "out") throws -> URL {
        let u = dir.appending(path: name, directoryHint: .isDirectory)
        try fm.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private func export(_ ids: [Int64], _ folder: URL, _ change: (inout ExportOptions) -> Void) async -> [ExportFailure] {
        var o = ExportOptions()
        change(&o)
        return await Exporter.shared.export(ids, options: o, to: folder) { _, _ in }
    }

    // MARK: 地点

    /// 没有打开「保留拍摄地点」时, 原始文件里的 GPS、IPTC 与 XMP 地点都要去掉; 其余信息、像素与源文件不变
    func testOriginalDropsLocationByDefault() async throws {
        for (ext, type) in Self.types {
            let u = try located("src/\(ext).\(ext)", type), before = try Data(contentsOf: u), folder = try out()
            let bad = await export([try await add(u)], folder) { $0.format = .original }
            XCTAssertEqual(bad, [], ext)
            let copy = folder.appending(path: "\(ext).\(ext)")
            let p = try properties(copy), text = try raw(copy)
            XCTAssertNil(p[kCGImagePropertyGPSDictionary as String], "\(ext) GPS")
            XCTAssertFalse("\(p)".contains("Secret") || text.contains("Secret") || text.contains("GPSL"), "\(ext) 仍有地点文字")
            XCTAssertTrue("\(p)".contains("KeepHeadline") && "\(p)".contains("KeepMake"), "\(ext) 其余信息应保留: \(p)")
            XCTAssertTrue(text.contains("KeepRights"), "\(ext) 版权应保留")
            XCTAssertEqual(try pixels(copy), try pixels(u), "\(ext) 像素应不变")
            XCTAssertEqual(try Data(contentsOf: u), before, "\(ext) 源文件不能改动")
        }
    }

    /// 没有地点的文件逐字节照抄; 打开开关时带地点的也照抄
    func testOriginalStaysIdenticalWhenNothingToRemove() async throws {
        for u in try ["burst-1.jpg", "edge-alpha.png", "edge-1x1.png", "edge-cmyk.jpg", "iss030e122639.JPG"].map(TestData.small) + ((try? TestData.all("photos")) ?? []).filter({ ["heic", "NEF"].contains($0.pathExtension) }) {
            let folder = try out(UUID().uuidString)
            let bad = await export([try await add(u)], folder) { $0.format = .original }
            XCTAssertEqual(bad, [])
            XCTAssertEqual(try Data(contentsOf: folder.appending(path: u.lastPathComponent)), try Data(contentsOf: u), u.lastPathComponent)
        }
        for (ext, type) in Self.types + [("dng", .tiff)] {
            let u = try located("src/\(ext).\(ext)", type), folder = try out()
            let bad = await export([try await add(u)], folder) { ($0.format, $0.keepLocation) = (.original, true) }
            XCTAssertEqual(bad, [])
            XCTAssertEqual(try Data(contentsOf: folder.appending(path: "\(ext).\(ext)")), try Data(contentsOf: u), ext)
        }
    }

    /// 别的软件写的 JPEG (小端 EXIF), 只读且锁定, 扩展属性里也有地点
    func testOriginalFromOtherSoftware() async throws {
        let u = dir.appending(path: "edge-location.jpg"), folder = try out()
        try fm.copyItem(at: TestData.small("edge-location.jpg"), to: u)
        XCTAssertEqual(setxattr(u.path, "com.apple.assetsd.customLocation", "31", 2, 0, 0), 0)
        let id = try await add(u), old = Date(timeIntervalSince1970: 1_600_000_000)
        try fm.setAttributes([.posixPermissions: 0o444, .modificationDate: old], ofItemAtPath: u.path)
        try fm.setAttributes([.immutable: true], ofItemAtPath: u.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: u.path) }
        let bad = await export([id], folder) { $0.format = .original }
        XCTAssertEqual(bad, [])
        XCTAssertEqual(files(folder), ["edge-location.jpg"])
        let copy = folder.appending(path: "edge-location.jpg")
        XCTAssertFalse(try raw(copy).contains("SecretCity"))
        XCTAssertNil(try properties(copy)[kCGImagePropertyGPSDictionary as String])
        XCTAssertEqual(try pixels(copy), try pixels(u))
        XCTAssertEqual(getxattr(copy.path, "com.apple.assetsd.customLocation", nil, 0, 0, 0), -1)
        XCTAssertEqual(try fm.attributesOfItem(atPath: copy.path)[.modificationDate] as? Date, old)
    }

    /// RAW 不改写: 没有得到确认就跳过并说明, 确认后原样带出
    func testRawWithLocationNeedsConsent() async throws {
        let u = try located("X.dng", .tiff), pair = try located("X.jpg", .jpeg), plain = try photo("Y.jpg", shade: 0.2)
        let r = try await Importer.shared.importItems([u, pair, plain], mode: .reference) { _ in }
        XCTAssertEqual(r.added, 3)
        let shown = try await ids(pairs: true), n = await Exporter.located(shown)
        XCTAssertEqual([shown.count, n.all, n.raw], [2, 1, 1])
        let no = try out("no"), yes = try out("yes")
        let bad = await export(shown, no) { $0.format = .original }
        XCTAssertEqual(bad.map(\.name), ["X.dng"])
        XCTAssertTrue(bad.first?.reason.contains("拍摄地点") == true, "\(bad)")
        XCTAssertEqual(files(no), ["X.jpg", "Y.jpg"], "RAW 不带出, 也不留临时文件")
        XCTAssertFalse(try raw(no.appending(path: "X.jpg")).contains("Secret"))
        let good = await export(shown, yes) { ($0.format, $0.rawWithLocation) = (.original, true) }
        XCTAssertEqual(good, [])
        XCTAssertEqual(try Data(contentsOf: yes.appending(path: "X.dng")), try Data(contentsOf: u))
        XCTAssertFalse(try raw(yes.appending(path: "X.jpg")).contains("Secret"), "确认只针对 RAW")
    }

    /// 动态照片附带的短片; 以及改不了的地方 (分段 XMP、PNG 的文字块): 宁可不导出
    func testLocationInOddPlaces() async throws {
        func be(_ n: Int, _ bytes: Int) -> Data { Data((0..<bytes).reversed().map { UInt8(n >> ($0 * 8) & 255) }) }
        let jpeg = try Data(contentsOf: TestData.small("burst-1.jpg")), png = try Data(contentsOf: TestData.small("edge-1x1.png"))
        let place = "+31.2304+121.4737/", atom = be(12 + place.utf8.count, 4) + Data([0xA9]) + Data("xyz".utf8) + be(place.utf8.count, 2) + be(0x15C7, 2) + Data(place.utf8)
        let extra = Data("http://ns.adobe.com/xmp/extension/\0".utf8) + Data(count: 32) + be(Self.xmp.utf8.count, 4) + be(0, 4) + Data(Self.xmp.utf8)
        let source = try Data(contentsOf: located("exif.jpg", .jpeg)), start = try XCTUnwrap(source.range(of: Data("Exif\0\0".utf8))).upperBound
        let profile = Data("Raw profile type exif\0\nexif\n    2000\n".utf8) + Data(source[start..<start + 2000].map { String(format: "%02x", $0) }.joined().utf8)
        let cases: [(String, Data, Bool)] = [
            ("movie.jpg", jpeg + atom, true),
            ("extended.jpg", jpeg.prefix(2) + Data([0xFF, 0xE1]) + be(extra.count + 2, 2) + extra + jpeg.dropFirst(2), false),
            ("text.png", png.prefix(33) + be(profile.count, 4) + Data("tEXt".utf8) + profile + be(0, 4) + png.dropFirst(33), false),
        ]
        for (name, data, removable) in cases {
            let u = dir.appending(path: name), folder = try out("out-" + name)
            try data.write(to: u)
            let bad = await export([try await add(u)], folder) { $0.format = .original }
            XCTAssertEqual(bad.count, removable ? 0 : 1, "\(name) \(bad)")
            XCTAssertEqual(files(folder), removable ? [name] : [], name)
            if removable { XCTAssertFalse(try raw(folder.appending(path: name)).contains(place), name) }
        }
    }

    /// 预设与记住的选项都不能悄悄打开地点
    func testLocationIsNeverRemembered() throws {
        XCTAssertEqual(ExportOptions.presets.count, 3)
        for p in ExportOptions.presets { XCTAssertFalse(p.options.keepLocation, p.title) }
        var o = ExportOptions()
        (o.format, o.quality, o.keepLocation, o.suffix) = (.heif, 0.5, true, "-web")
        prefer("export.options", try JSONEncoder().encode(o)) // 旧版本记下的
        XCTAssertFalse(ExportOptions.saved.keepLocation)
        XCTAssertEqual([ExportOptions.saved.format.rawValue, ExportOptions.saved.suffix], ["heif", "-web"], "其余选项照旧沿用")
    }

    /// 渲染导出同样查 XMP 与 IPTC 扩展
    func testRenderedDropsEveryLocationField() async throws {
        for (ext, type) in Self.types {
            let id = try await add(try located("src/\(ext).\(ext)", type)), folder = try out(ext)
            for f in [ExportOptions.Format.jpeg, .heif, .tiff16, .png] {
                let bad = await export([id], folder) { $0.format = f }
                XCTAssertEqual(bad, [])
                let copy = folder.appending(path: "\(ext).\(f.ext)"), p = try properties(copy), text = try raw(copy)
                XCTAssertNil(p[kCGImagePropertyGPSDictionary as String], "\(ext) → \(f)")
                XCTAssertFalse("\(p)".contains("Secret") || text.contains("Secret"), "\(ext) → \(f): \(p)")
            }
        }
    }

    // MARK: 缩小

    /// 照片不在当前网格里也要算到
    func testOversizedCountsPhotosOutsideGrid() async throws {
        _ = try await Catalog.shared.importItems([item("/x/pano.jpg").merging(["width": 20000, "height": 1000]) { $1 }, item("/x/ok.jpg").merging(["width": 16384, "height": 100]) { $1 }])
        let list = try await ids()
        for (edge, n) in [(nil, 1), (2048, 0), (18000, 1)] as [(Int?, Int)] {
            var o = ExportOptions()
            o.longEdge = edge
            let got = await Exporter.oversized(list, o)
            XCTAssertEqual(got, n, "长边 \(edge ?? 0)")
        }
    }

    // MARK: 成对与写盘失败

    /// 合并显示时只选得到 RAW, 原始文件要连同名 JPEG 一起导出, 且两个文件仍同名
    func testOriginalTakesHiddenJPEGAlong() async throws {
        for f in ["a/X.dng", "b/X.dng"] { try fm.createDirectory(at: dir.appending(path: f).deletingLastPathComponent(), withIntermediateDirectories: true); try fm.moveItem(at: photo(f + ".jpg", shade: f == "a/X.dng" ? 0.1 : 0.8), to: dir.appending(path: f)) }
        try photo("b/X.jpg", shade: 0.9)
        let r = try await Importer.shared.importItems([dir.appending(path: "a"), dir.appending(path: "b")], mode: .reference) { _ in }
        XCTAssertEqual([r.added, r.failed.count], [3, 0])
        let shown = try await ids(pairs: true), folder = try out()
        XCTAssertEqual(shown.count, 2)
        let bad = await export(shown, folder) { $0.format = .original }
        XCTAssertEqual(bad, [])
        let got = files(folder)
        XCTAssertEqual(got.count, 3, "\(got)")
        let jpeg = try XCTUnwrap(got.first { $0.hasSuffix(".jpg") })
        let mate = folder.appending(path: jpeg).deletingPathExtension().appendingPathExtension("dng")
        XCTAssertEqual(try Data(contentsOf: mate), try Data(contentsOf: dir.appending(path: "b/X.dng")), "JPEG 要与自己的 RAW 同名: \(got)")

        let jpegOnly = try out("jpeg")
        let none = await export(shown, jpegOnly) { $0.format = .jpeg }
        XCTAssertEqual(none, [])
        XCTAssertEqual(files(jpegOnly).count, 2, "渲染导出一张照片只出一个文件")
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

    /// 磁盘满: 每种格式都要报告失败, 不留半个文件
    func testFullDiskIsReportedAndLeavesNothing() async throws {
        let base = try out("disk"), mount = base.appending(path: "m", directoryHint: .isDirectory), image = base.appending(path: "d.dmg")
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        guard try Self.hdiutil("create", "-size", "4m", "-fs", "HFS+", "-volname", "dfexport", image.path) == 0,
              try Self.hdiutil("attach", image.path, "-nobrowse", "-noautoopen", "-mountpoint", mount.path) == 0,
              try fm.attributesOfFileSystem(forPath: mount.path)[.systemNumber] as? Int != fm.attributesOfFileSystem(forPath: dir.path)[.systemNumber] as? Int else { throw XCTSkip("无法建立临时磁盘映像") }
        defer { _ = try? Self.hdiutil("detach", mount.path, "-force") }
        // 随机噪点压不小, 各格式都超过余下的空间
        let c = try XCTUnwrap(ImageSupport.bitmap(1600, 1200, ImageSupport.sRGB)), n = c.bytesPerRow * 1200
        arc4random_buf(try XCTUnwrap(c.data), n)
        let u = dir.appending(path: "noise.png"), d = try XCTUnwrap(CGImageDestinationCreateWithURL(u as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(d, try XCTUnwrap(c.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(d))
        let id = try await add(u)
        let free = try XCTUnwrap(fm.attributesOfFileSystem(forPath: mount.path)[.systemFreeSize] as? Int)
        try Data(count: max(0, free - 200_000)).write(to: mount.appending(path: "filler"))
        for f in ExportOptions.Format.allCases {
            let bad = await export([id], mount) { ($0.format, $0.quality) = (f, 1) }
            XCTAssertEqual(bad.map(\.name), ["noise.png"], "\(f) 写不下却没有报告")
            if f != .original { XCTAssertTrue(bad.first?.reason.contains("磁盘空间") == true, "\(f) 要说明是磁盘满了") }
            print("  \(f): \(bad.first?.reason ?? "没有报告")")
            XCTAssertEqual(files(mount).filter { !$0.hasPrefix(".fseventsd") && !$0.hasPrefix(".Trashes") }, ["filler"], "\(f) 留下了半个文件")
        }
    }
}
