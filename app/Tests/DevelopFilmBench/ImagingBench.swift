@testable import DevelopFilm
import CoreImage
import ImageIO
import Metal
import TestHarness
import UniformTypeIdentifiers
import XCTest

/// 缩略图、打开与翻页、导出的分段耗时。真实 CR3 从 DEVELOPFILM_BENCH_CR3 指向的文件夹只读取用, 没设置就跳过。
@MainActor
final class ImagingBench: XCTestCase {
    override func setUp() async throws {
        try Harness.prepare()
        AnalysisQueue.shared.isPaused = true
    }

    private func ms(_ body: () async throws -> Void) async rethrows -> Double {
        let t = ContinuousClock.now
        try await body()
        return Double((ContinuousClock.now - t).components.attoseconds) / 1e15 + Double((ContinuousClock.now - t).components.seconds) * 1e3
    }
    private func show(_ name: String, _ v: [Double]) {
        let s = v.sorted()
        print("  \(name): 中位 \(String(format: "%.1f", s[s.count / 2])) 最小 \(String(format: "%.1f", s[0])) ms | " + v.map { String(format: "%.0f", $0) }.joined(separator: " "))
    }
    private func files(_ ext: String, _ n: Int) throws -> [URL] {
        guard let p = ProcessInfo.processInfo.environment["DEVELOPFILM_BENCH_CR3"] else { throw XCTSkip("没有设置 DEVELOPFILM_BENCH_CR3") }
        return try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: p), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == ext }.sorted { $0.path < $1.path }.prefix(n).map { $0 }
    }
    private func imported(_ us: [URL]) async throws -> [(id: Int64, url: URL)] {
        _ = try await Importer.shared.importItems(us, mode: .reference) { _ in }
        var f = AssetFilter(); f.pairs = false
        var out: [String: Int64] = [:]
        for c in try await Catalog.shared.cells(f) { if let d = try await Catalog.shared.detail(c.id) { out[d.url.resolvingSymlinksInPath().path] = c.id } }
        return us.compactMap { u in out[u.resolvingSymlinksInPath().path].map { ($0, u) } }
    }
    private func trim() {
        RawDecoder.shared.trimCaches(); Renderer.shared.trimCaches(); ThumbnailService.shared.trimMemory()
    }
    private func until(_ what: String, _ ok: () -> Bool) async throws {
        let end = Date.now.addingTimeInterval(60)
        while !ok() {
            guard Date.now < end else { throw CatalogError(message: "等待超时: \(what)") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func test10Probe() async throws {
        let raws = try files("cr3", 6)
        for (tag, us) in [("CR3", raws), ("NEF", [TestNEF.url, TestNEF.url, TestNEF.url])] {
            var a: [Double] = [], b: [Double] = [], c: [Double] = [], d: [Double] = [], e: [Double] = [], g: [Double] = [], h: [Double] = [], i: [Double] = [], j: [Double] = [], q: [Double] = [], n: [Double] = []
            for u in us {
                var f: CIRAWFilter!, f2: CIRAWFilter!
                a.append(await ms { f = CIRAWFilter(imageURL: u) })
                b.append(await ms { _ = f.supportedDecoderVersions })
                c.append(await ms { _ = f.properties })
                d.append(await ms { f2 = CIRAWFilter(imageURL: u); f2.decoderVersion = .version9; _ = f2.nativeSize })
                n.append(await ms { _ = f2.neutralTemperature })
                e.append(await ms { let s = CGImageSourceCreateWithURL(u as CFURL, nil)!; _ = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) })
                g.append(await ms { _ = CanonRaw(u) })
                h.append(await ms { _ = ImageSupport.thumbnail(u, pixel: 2560) })
                i.append(await ms { _ = ImageSupport.thumbnail(u, pixel: 512) })
                j.append(await ms { _ = ImageSupport.thumbnail(u, pixel: 1600) })
                let im = ImageSupport.thumbnail(u, pixel: 2560)!
                q.append(try await ms { _ = try await ImageSupport.texture(from: CIImage(cgImage: im)) })
            }
            show("\(tag) CIRAWFilter 初始化", a); show("\(tag) supportedVersions", b); show("\(tag) properties", c); show("\(tag) 第二个滤镜+尺寸", d); show("\(tag) 色温", n)
            show("\(tag) ImageIO 元数据", e); show("\(tag) CanonRaw 解析", g); show("\(tag) 预览 2560", h); show("\(tag) 预览 1600", j); show("\(tag) 预览 512", i); show("\(tag) 预览上传纹理", q)
        }
        for (tag, us) in [("CR3", raws), ("NEF", [TestNEF.url, TestNEF.url, TestNEF.url])] {
            for px in [1024, 2560, 3840, nil] as [CGFloat?] {
                var v: [Double] = []
                for (k, u) in us.enumerated() { trim(); v.append(try await ms { _ = try await RawDecoder.shared.source(id: Int64(-k - 1), path: u.path, edit: .neutral, maxPixel: px) }) }
                show("\(tag) 解码 \(px.map { "\(Int($0))" } ?? "全尺寸")", v)
            }
        }
    }

    func test20Open() async throws {
        let items = try await imported(try files("cr3", 6) + (try files("jpg", 4)) + [TestNEF.url])
        var film = Edit.neutral; film.film = .init()
        for (mode, warm) in [("无缩略图", false), ("有缩略图", true)] {
            for (en, e) in [("未编辑", Edit.neutral), ("胶片", film)] {
                var byKind: [String: ([Double], [Double], [Double])] = [:]
                for (id, u) in items {
                    try await Catalog.shared.saveEdit(e.isNeutral ? nil : e, for: [id])
                    _ = await ThumbnailService.shared.clear(); trim()
                    let v = try await Catalog.shared.detail(id)!.version
                    if warm { _ = await ThumbnailService.shared.image(id: id, version: v, isEdited: !e.isNeutral, pixel: 512); RawDecoder.shared.trimCaches() }
                    let s = EditSession(assetID: id)
                    s.resize(CGSize(width: 1440, height: 960), scale: 2)
                    var ph: Double?
                    let t = ContinuousClock.now
                    func now() -> Double { let d = (ContinuousClock.now - t).components; return Double(d.seconds) * 1e3 + Double(d.attoseconds) / 1e15 }
                    s.open()
                    try await until("首帧") { if ph == nil, s.placeholder != nil { ph = now() }; return s.hasFrame }
                    let first = now()
                    try await until("解码") { !s.isDecoding }
                    byKind[u.pathExtension.uppercased(), default: ([], [], [])].0.append(ph ?? first)
                    byKind[u.pathExtension.uppercased()]!.1.append(first)
                    byKind[u.pathExtension.uppercased()]!.2.append(now())
                    s.close()
                }
                for (k, v) in byKind.sorted(by: { $0.key < $1.key }) { show("\(mode) \(en) \(k) 占位", v.0); show("\(mode) \(en) \(k) 首帧", v.1); show("\(mode) \(en) \(k) 解码完", v.2) }
            }
        }
        for (id, _) in items { try await Catalog.shared.saveEdit(nil, for: [id]) }
    }

    /// 每隔一段时间翻一张, 最后停下: 停下后多久看到首帧与成品
    func test30Flip() async throws {
        let items = try await imported(try files("cr3", 24))
        for (i, _) in items { _ = await ThumbnailService.shared.image(id: i, version: 0, isEdited: false, pixel: 512) }
        for gap in [100, 250, 400] {
            var first: [Double] = [], done: [Double] = []
            var seen = 0
            for r in 0..<3 {
                trim()
                var s: EditSession!
                var t = ContinuousClock.now
                for (id, _) in items[(r * 8)..<(r * 8 + 8)] {
                    if s != nil { if s.hasFrame { seen += 1 }; s.close() }
                    s = EditSession(assetID: id)
                    s.resize(CGSize(width: 1440, height: 960), scale: 2)
                    t = .now
                    s.open()
                    if id != items[r * 8 + 7].id { try await Task.sleep(for: .milliseconds(gap)) }
                }
                func now() -> Double { let d = (ContinuousClock.now - t).components; return Double(d.seconds) * 1e3 + Double(d.attoseconds) / 1e15 }
                try await until("首帧") { s.hasFrame }
                first.append(now())
                try await until("解码") { !s.isDecoding && s.source?.isRaw == true }
                done.append(now())
                s.close()
            }
            print("  翻页 \(gap) ms: 途中 21 张里 \(seen) 张出了画面")
            show("翻页 \(gap) ms 停下后首帧", first); show("翻页 \(gap) ms 停下后成品", done)
        }
    }

    func test40Thumbs() async throws {
        let t = ThumbnailService.shared
        for ext in ["cr3", "jpg"] {
            let items = try await imported(try files(ext, 48))
            for px in [512, 2048] {
                var a: [Double] = [], w: [Double] = [], b: [Double] = []
                for _ in 0..<4 {
                    _ = await t.clear()
                    func grid() async { await withTaskGroup(of: Void.self) { g in for i in items { g.addTask { _ = await t.image(id: i.id, version: 0, isEdited: false, pixel: px) } } } }
                    a.append(await ms { await grid() })
                    w.append(await ms { _ = await t.usage() })
                    t.trimMemory()
                    b.append(await ms { await grid() })
                }
                show("\(ext) 48 张 \(px) 生成", a); show("\(ext) 48 张 \(px) 写盘排空", w); show("\(ext) 48 张 \(px) 从磁盘", b)
            }
        }
    }

    func test50Export() async throws {
        let dir = URL.temporaryDirectory.appending(path: "df-img-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let items = try await imported(try files("cr3", 4))
        var film = Edit.neutral; film.film = .init()
        try await Catalog.shared.saveEdit(film, for: items.map(\.id))
        var l: [Double] = [], r: [Double] = [], m: [Double] = []
        var enc: [String: [Double]] = [:]
        for (id, u) in items {
            trim()
            var s: RenderSource!, im: CIImage!
            l.append(try await ms { s = try await RawDecoder.shared.source(id: id, path: u.path, edit: film, maxPixel: nil) })
            r.append(try await ms { im = try await Renderer.shared.renderFull(s, edit: film, longEdge: nil) { _ in } })
            m.append(await ms { _ = Exporter.metadata(u, .init()) })
            let c = Renderer.shared.ciContext, p3 = ImageSupport.displayP3, q = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]
            enc["JPEG", default: []].append(try await ms { try c.writeJPEGRepresentation(of: im, to: dir.appending(path: "a.jpg"), colorSpace: p3, options: q) })
            enc["HEIF10", default: []].append(try await ms { try c.writeHEIF10Representation(of: im, to: dir.appending(path: "a.heic"), colorSpace: p3, options: q) })
            enc["TIFF", default: []].append(try await ms { try c.writeTIFFRepresentation(of: im, to: dir.appending(path: "a.tif"), format: .RGBA16, colorSpace: p3) })
        }
        show("导出 解码", l); show("导出 渲染", r); show("导出 元数据", m)
        for (k, v) in enc { show("导出 编码 \(k)", v) }
        var all: [Double] = []
        for _ in 0..<3 { trim(); all.append(try await ms { let bad = await Exporter.shared.export(items.map(\.id), options: .init(), to: dir) { _, _ in }; XCTAssertEqual(bad, []) }) }
        show("导出 4 张 JPEG", all)
        try await Catalog.shared.saveEdit(nil, for: items.map(\.id))
    }
}

private enum TestNEF { static let url = Harness.root.appending(path: "build/testdata/photos/iss042e297200.NEF") }
