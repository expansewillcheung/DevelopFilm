@testable import DevelopFilm
import ImageIO
import XCTest

/// 导入 → 解码 → 渲染 → 导出, 用真实文件
final class ImagingTests: TestCase {
    private func render(_ s: RenderSource, _ e: Edit, long: CGFloat = 256) async throws -> (pixels: [SIMD4<Float>], w: Int, h: Int) {
        let k = long / max(s.fullSize.width, s.fullSize.height)
        let size = CGSize(width: max(1, (s.fullSize.width * k).rounded()), height: max(1, (s.fullSize.height * k).rounded()))
        let o = try await Renderer.shared.render(s, edit: e, viewport: fullFrame, size: size, showFrame: false, histogram: false)
        return (try await Renderer.shared.pixels(of: o.texture), o.texture.width, o.texture.height)
    }

    func testSelfTest() async {
        let code = await SelfTest.run(timings: false)
        XCTAssertEqual(code, 0, "自检有失败项, 详见控制台里的 ✗")
    }

    func testEdgeFilesImportAndDecode() async throws {
        let sizes = ["edge-gray.jpg": (900, 587), "edge-cmyk.jpg": (900, 587), "edge-alpha.png": (300, 196), "edge-1x1.png": (1, 1), "edge-panorama.jpg": (6000, 120), "edge-orientation-6.jpg": (900, 587)]
        for (name, size) in sizes.sorted(by: { $0.key < $1.key }) {
            let d = try await importOne(TestData.small(name))
            XCTAssertEqual(d.width, size.0, name)
            XCTAssertEqual(d.height, size.1, name)
            let s = try await RawDecoder.shared.source(id: d.id, path: d.path, edit: .neutral, maxPixel: nil)
            XCTAssertEqual(s.fullSize, CGSize(width: size.0, height: size.1), name)
            let r = try await render(s, .neutral)
            XCTAssertTrue(r.pixels.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, "\(name) 渲染出 NaN")
        }
    }

    /// 样片左上角有一块红; EXIF 方向处理错时会跑到别的角
    func testOrientationIsApplied() async throws {
        let d = try await importOne(TestData.small("edge-orientation-6.jpg"))
        for limit in [nil, 512] as [CGFloat?] {
            let s = try await RawDecoder.shared.source(id: d.id, path: d.path, edit: .neutral, maxPixel: limit)
            let r = try await render(s, .neutral, long: 300)
            func red(_ x: Int, _ y: Int) -> Bool { let p = r.pixels[y * r.w + x]; return p.x > 0.5 && p.y < 0.2 && p.z < 0.2 }
            XCTAssertTrue(red(10, 10), "左上角应为红色")
            XCTAssertFalse(red(r.w - 10, 10) || red(10, r.h - 10) || red(r.w - 10, r.h - 10))
        }
        let t = await ThumbnailService.shared.image(id: d.id, version: 0, isEdited: false, pixel: 256)
        XCTAssertGreaterThan(try XCTUnwrap(t).width, try XCTUnwrap(t).height, "缩略图也要摆正")
    }

    func testBrokenFilesAreRefused() async throws {
        try Data().write(to: dir.appending(path: "empty.jpg"))
        try Data("这不是照片".utf8).write(to: dir.appending(path: "text.jpg"))
        try Data("忽略我".utf8).write(to: dir.appending(path: "notes.txt"))
        let r = try await Importer.shared.importItems([dir], mode: .reference) { _ in }
        XCTAssertEqual(r.added, 0)
        XCTAssertEqual(r.failed.count, 2, "\(r.failed)")
    }

    /// 回归: 关闭「保留拍摄地点」时, GPS 去掉了, 但 IPTC 里的城市、国家文字仍会带出去
    func testExportHidesLocation() async throws {
        let d = try await importOne(TestData.small("edge-location.jpg"))
        let iptc = kCGImagePropertyIPTCDictionary as String, gps = kCGImagePropertyGPSDictionary as String
        let before = try properties(d.url)
        XCTAssertNotNil(before[gps], "样片应带 GPS")
        XCTAssertTrue("\(before[iptc] ?? "")".contains("SecretCity"), "样片应带 IPTC 城市")

        for (keep, folder) in [(false, "off"), (true, "on")] {
            let out = dir.appending(path: folder, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            var o = ExportOptions()
            o.keepLocation = keep
            let bad = await Exporter.shared.export([d.id], options: o, to: out) { _, _ in }
            XCTAssertTrue(bad.isEmpty, "\(bad)")
            let p = try properties(out.appending(path: "edge-location.jpg"))
            XCTAssertEqual(p[gps] != nil, keep, "GPS, 保留=\(keep)")
            let text = "\(p)"
            XCTAssertEqual(text.contains("Secret") && text.contains("SecretCity"), keep, "IPTC 地点, 保留=\(keep)")
            XCTAssertFalse(text.contains("SN-SECRET"), "机身序列号不应导出")
        }
    }

    func testExportFormatsAndSize() async throws {
        let d = try await importOne(TestData.small("burst-1.jpg"))
        for f in ExportOptions.Format.allCases {
            var o = ExportOptions()
            (o.format, o.longEdge, o.suffix) = (f, 640, "-\(f)")
            let bad = await Exporter.shared.export([d.id], options: o, to: dir) { _, _ in }
            XCTAssertTrue(bad.isEmpty, "\(f) \(bad)")
            guard f != .original else { continue }
            let p = try properties(dir.appending(path: "burst-1-\(f).\(f.ext)"))
            XCTAssertEqual(max(p["PixelWidth"] as? Int ?? 0, p["PixelHeight"] as? Int ?? 0), 640, "\(f)")
        }
    }

    /// 每张真实照片: 能导入、能解码、中性与三种胶片都有正常画面
    func testRealPhotosThroughFilm() async throws {
        for u in try TestData.all("photos") {
            let d = try await importOne(u)
            let s = try await RawDecoder.shared.source(id: d.id, path: d.path, edit: .neutral, maxPixel: 1024)
            XCTAssertEqual(s.isRaw, d.isRaw, d.name)
            let base = try await render(s, .neutral)
            for id in ["kodak_portra_400", "fujifilm_velvia_100", "kodak_vision3_500t"] {
                let f = try XCTUnwrap(FilmCatalog.profile(id))
                var e = Edit.neutral
                e.film = await EditSession.defaultLook(f)
                let r = try await render(s, e)
                XCTAssertTrue(r.pixels.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, "\(d.name) \(id) 出现 NaN")
                XCTAssertNotEqual(r.pixels, base.pixels, "\(d.name) \(id) 没有变化")
                let l = r.pixels.map { ($0.x + $0.y + $0.z) / 3 }
                // under.jpg 本来就近乎全黑, 不要求层次
                if d.name != "under.jpg" { XCTAssertGreaterThan((l.max() ?? 0) - (l.min() ?? 0), 0.02, "\(d.name) \(id) 画面是纯色") }
            }
        }
    }

    func testRawMetadataAndDecode() async throws {
        for (name, camera) in [("iss030e122639.NEF", "D3S"), ("iss042e297200.NEF", "D4")] {
            let d = try await importOne(TestData.photo("photos/" + name))
            XCTAssertTrue(d.isRaw)
            XCTAssertTrue(d.camera?.contains(camera) == true, "\(d.camera ?? "无机型")")
            XCTAssertNotNil(d.iso)
            let s = try await RawDecoder.shared.source(id: d.id, path: d.path, edit: .neutral, maxPixel: 2048)
            XCTAssertGreaterThan(max(s.fullSize.width, s.fullSize.height), 4000)
            let info = await RawDecoder.shared.info(path: d.path)
            print("  \(name): \(info.decoder), \(info.kelvin ?? 0) K")
        }
    }

    /// 大图全尺寸导出; 尺寸必须原样
    func testLargePhotosExportFullSize() async throws {
        let folder = dir.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for u in try TestData.all("stress") {
            let d = try await importOne(u)
            let start = Date()
            let bad = await Exporter.shared.export([d.id], options: .init(), to: folder) { _, _ in }
            XCTAssertTrue(bad.isEmpty, "\(u.lastPathComponent) \(bad)")
            let out = folder.appending(path: u.lastPathComponent)
            let p = try properties(out)
            XCTAssertEqual(p["PixelWidth"] as? Int, d.width)
            XCTAssertEqual(p["PixelHeight"] as? Int, d.height)
            print(String(format: "  %@ %d×%d 导出 %.1f 秒", d.name, d.width, d.height, Date().timeIntervalSince(start)))
            RawDecoder.shared.trimCaches()
            Renderer.shared.trimCaches()
        }
    }
}
