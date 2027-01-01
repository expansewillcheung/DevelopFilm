@testable import DevelopFilm
import CoreImage
import ImageIO
import Metal
import MetalPerformanceShaders
import TestHarness
import XCTest

/// 关键操作的耗时。由 scripts/bench.sh 用发布版编译、多轮交替运行; 单独跑一次的数字不能当结论。
/// 会被原样叠加到旧版本上做对照, 所以只能用各版本都有的接口, 新功能的基准请另建文件。
/// 图片全部现场生成, 不依赖下载; 有 NEF 样片时加测 RAW。
@MainActor
final class BenchTests: XCTestCase {
    private static var dir = URL.temporaryDirectory
    private static let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let screen = CGSize(width: 2880, height: 1920)
    private static let out = ProcessInfo.processInfo.environment["DEVELOPFILM_BENCH_OUT"].map { URL(fileURLWithPath: $0) }

    override func setUp() async throws {
        try Harness.prepare()
        #if DEBUG
        throw XCTSkip("调试版的耗时没有意义, 请用 scripts/bench.sh")
        #else
        guard Self.out != nil else { throw XCTSkip("请用 scripts/bench.sh 运行") }
        AnalysisQueue.shared.isPaused = true // 后台分析会抢 CPU 与 GPU
        #endif
    }

    // MARK: 工具

    /// 单位含 ms 的越小越好, 帧/秒越大越好
    private func record(_ name: String, _ samples: [Double], unit: String = "ms") throws {
        XCTAssertFalse(samples.isEmpty, name)
        print("  \(name): " + samples.map { String(format: "%.2f", $0) }.joined(separator: " ") + " \(unit)")
        let line = try JSONSerialization.data(withJSONObject: ["name": name, "unit": unit, "samples": samples], options: .sortedKeys) + Data("\n".utf8)
        let url = try XCTUnwrap(Self.out)
        if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd()
        try h.write(contentsOf: line)
        try h.close()
    }
    private func ms(_ body: () async throws -> Void) async rethrows -> Double {
        let t = ContinuousClock.now
        try await body()
        let d = (ContinuousClock.now - t).components
        return Double(d.seconds) * 1e3 + Double(d.attoseconds) / 1e15
    }
    /// 第一次不计: 含着色器、缓存与页面换入
    private func sample(_ name: String, _ n: Int, before: () async throws -> Void = {}, _ body: (Int) async throws -> Void) async throws {
        var v: [Double] = []
        for i in 0...n {
            try await before()
            let t = try await ms { try await body(i) }
            if i > 0 { v.append(t) }
        }
        try record(name, v)
    }
    private func trim() {
        RawDecoder.shared.trimCaches()
        Renderer.shared.trimCaches()
        ThumbnailService.shared.trimMemory()
    }

    /// 24MP, 有渐变、纹理与噪点, 压缩后约 10 MB, 接近实拍
    private static var made: URL?
    private func photo() throws -> URL {
        if let u = Self.made { return u }
        Self.dir = URL.temporaryDirectory.appending(path: "df-bench-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let (w, h) = (6000, 4000)
        let c = try XCTUnwrap(ImageSupport.bitmap(w, h, ImageSupport.sRGB))
        let p = try XCTUnwrap(c.data).assumingMemoryBound(to: UInt8.self), row = c.bytesPerRow
        DispatchQueue.concurrentPerform(iterations: h) { y in
            var seed = UInt32(truncatingIfNeeded: y &* 7919 &+ 1)
            for x in 0..<w {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let n = Int(seed >> 28) - 8, wave = ((x / 40) ^ (y / 40)) & 1 == 0 ? 14 : -14, q = p + y * row + x * 4
                q[0] = UInt8(clamping: 40 + x * 170 / w + n + wave)
                q[1] = UInt8(clamping: 60 + y * 130 / h + n + wave)
                q[2] = UInt8(clamping: 180 - x * 120 / w + n)
                q[3] = 255
            }
        }
        let u = Self.dir.appending(path: "bench.jpg")
        let to = try XCTUnwrap(CGImageDestinationCreateWithURL(u as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(to, try XCTUnwrap(c.makeImage()), [kCGImageDestinationLossyCompressionQuality: 0.92, kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:05:01 10:00:00"]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(to))
        Self.made = u
        return u
    }
    private func imported(_ u: URL) async throws -> Int64 {
        _ = try await Importer.shared.importItems([u], mode: .reference) { _ in }
        var f = AssetFilter()
        f.pairs = false
        for c in try await Catalog.shared.cells(f) {
            if let d = try await Catalog.shared.detail(c.id), d.url.resolvingSymlinksInPath() == u.resolvingSymlinksInPath() { return c.id }
        }
        throw CatalogError(message: "导入后找不到 \(u.lastPathComponent)")
    }
    private func nef() -> URL? {
        let u = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DEVELOPFILM_BENCH_RAW"] ?? "")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
    private var film: Edit { var e = Edit.neutral; (e.film, e.shadows) = (.init(), 30); return e }

    // MARK: 参照: 与应用代码无关, 只反映机器当时忙不忙

    func test00Reference() async throws { try await reference("参照") }
    func test98Reference() async throws { try await reference("参照(结束时)") }
    private func reference(_ name: String) async throws {
        try await sample(name + "-CPU", 5) { _ in
            var x: UInt64 = 1
            for i in 0..<60_000_000 as Range<UInt64> { x = (x ^ i) &* 6_364_136_223_846_793_005 }
            XCTAssertNotEqual(x, 0)
        }
        let device = Renderer.shared.device, queue = try XCTUnwrap(device.makeCommandQueue())
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 3000, height: 2000, mipmapped: false)
        (d.usage, d.storageMode) = ([.shaderRead, .shaderWrite], .private)
        let a = try XCTUnwrap(device.makeTexture(descriptor: d)), b = try XCTUnwrap(device.makeTexture(descriptor: d))
        var v: [Double] = []
        for i in 0...5 {
            let cb = try XCTUnwrap(queue.makeCommandBuffer())
            for _ in 0..<4 { MPSImageGaussianBlur(device: device, sigma: 12).encode(commandBuffer: cb, sourceTexture: a, destinationTexture: b) }
            cb.commit()
            await cb.completed()
            if i > 0 { v.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) }
        }
        try record(name + "-GPU", v)
    }

    // MARK: 导入与图库

    func test10Import() async throws {
        let one = try photo(), fm = FileManager.default
        var folders: [URL] = []
        for k in 0...3 {
            let d = Self.dir.appending(path: "import-\(k)", directoryHint: .isDirectory)
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            for i in 0..<100 { try fm.copyItem(at: one, to: d.appending(path: "\(k)-\(i).jpg")) } // APFS 克隆, 不占空间
            folders.append(d)
        }
        try await sample("导入 100 张 24MP JPEG (引用)", 3) { i in
            let r = try await Importer.shared.importItems([folders[i]], mode: .reference) { _ in }
            XCTAssertEqual(r.added, 100)
        }
    }

    func test11Library() async throws {
        let c = try Catalog(url: Self.dir.appending(path: "big-\(UUID().uuidString).db"))
        let items = (0..<50_000).map { n -> [String: Any] in
            ["path": "/none/\(n / 500)/\(n).jpg", "name": "\(n).jpg", "size": n, "mtime": 0, "taken": Double(n * 7), "width": 6000, "height": 4000, "raw": false]
        }
        try record("写入 5 万条记录", [try await ms { _ = try await c.importItems(items) }])
        try await sample("载入 5 万张", 8) { _ in
            let n = try await c.cells(AssetFilter()).count
            XCTAssertEqual(n, 50_000)
        }
        try await sample("搜索 5 万张", 8) { _ in var f = AssetFilter(); f.text = "1234"; _ = try await c.cells(f) }
        try await sample("侧栏计数 5 万张", 8) { _ in _ = try await c.counts() }
        let ids = try await c.cells(AssetFilter()).prefix(1000).map(\.id)
        try await sample("标记 1000 张", 8) { i in try await c.mark(ids, rating: i % 5) }
        try await sample("备份 5 万张", 3) { i in try await c.backup(to: Self.dir.appending(path: "b\(i)-\(UUID().uuidString).db")) }
        // 每人 20 张脸, 共 1200 张
        for (n, id) in try await c.cells(AssetFilter()).prefix(1200).map(\.id).enumerated() {
            var v = [Float](repeating: 0.02, count: 512)
            v[n / 20] = 1
            v[100 + n % 400] += 0.1
            let e = v.withUnsafeBytes { Data($0).base64EncodedString() }
            try await c.saveAnalysis(["id": id, "metrics": ["sharp": 0.7], "tags": [], "print": e,
                                      "faces": [["rect": [0.1, 0.1, 0.2, 0.2], "quality": 0.5, "eyes_open": 1.0, "gaze": 1.0, "sharp": 0.7, "embedding": e]]])
        }
        try await sample("选片评判 1200 张", 4) { i in try await c.judge(strictness: i % 2 == 0 ? 0.3 : 0.7) }
        try await sample("人脸归类 1200 张脸", 4) { _ in try await c.recluster() }
    }

    // MARK: 缩略图

    func test20Thumbnails() async throws {
        let one = try photo(), d = Self.dir.appending(path: "thumbs-src", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        for i in 0..<24 { try FileManager.default.copyItem(at: one, to: d.appending(path: "t\(i).jpg")) }
        _ = try await Importer.shared.importItems([d], mode: .reference) { _ in }
        var f = AssetFilter()
        f.sort = .added
        let ids = try await Catalog.shared.cells(f).prefix(24).map(\.id)
        let t = ThumbnailService.shared
        func grid(_ edited: Bool = false, _ version: UInt32 = 0) async {
            await withTaskGroup(of: Bool.self) { g in
                for id in ids { g.addTask { await t.image(id: id, version: version, isEdited: edited, pixel: 512) != nil } }
                for await ok in g { XCTAssertTrue(ok) }
            }
        }
        try await sample("缩略图 24 张: 首次生成", 4, before: { _ = await t.clear() }) { _ in await grid() }
        await grid()
        try await sample("缩略图 24 张: 从磁盘读", 6, before: { _ = await t.usage(); t.trimMemory() }) { _ in await grid() }
        try await Catalog.shared.saveEdit(film, for: ids)
        try await sample("缩略图 24 张: 套胶片", 3, before: { _ = await t.clear(); RawDecoder.shared.trimCaches() }) { _ in await grid(true, 1) }
    }

    // MARK: 解码与渲染

    func test30Decode() async throws {
        let u = try photo()
        for (name, px) in [("屏幕尺寸", 2560), ("全尺寸", nil)] as [(String, CGFloat?)] {
            try await sample("解码 24MP JPEG \(name)", 4, before: trim) { _ in _ = try await RawDecoder.shared.source(id: -10, path: u.path, edit: .neutral, maxPixel: px) }
            if let raw = nef() {
                try await sample("解码 RAW \(name)", 4, before: trim) { _ in _ = try await RawDecoder.shared.source(id: -11, path: raw.path, edit: .neutral, maxPixel: px) }
            }
        }
    }

    func test31Render() async throws {
        let u = try photo()
        let s = try await RawDecoder.shared.source(id: -12, path: u.path, edit: .neutral, maxPixel: 3840)
        func run(_ name: String, _ change: (inout Edit, Float) -> Void) async throws {
            var gpu: [Double] = [], wall: [Double] = []
            for i in 0...30 {
                var e = Edit.neutral
                change(&e, Float(i))
                let t = try await ms { let o = try await Renderer.shared.render(s, edit: e, viewport: Self.full, size: Self.screen, showFrame: false, histogram: true); gpu.append(o.gpuMilliseconds) }
                wall.append(t)
            }
            try record("渲染 \(name)", Array(wall.dropFirst(5)))
            try record("渲染 \(name) (仅 GPU)", Array(gpu.dropFirst(5)))
        }
        try await run("影调") { $0.exposure = $1 * 0.03; $0.shadows = 30 }
        try await run("裁剪与影调") { $0.crop.angle = $1 * 0.3; $0.shadows = 30 }
        try await run("胶片") { $0.exposure = $1 * 0.03; $0.film = .init() }
        try await run("质感") { $0.clarity = $1 + 10; $0.texture = 40; $0.dehaze = 20; $0.glow = 30 }
        let films = FilmCatalog.films.filter { !$0.positive }
        try await sample("换胶片到出图", 8) { i in
            var e = Edit.neutral
            e.film = EditSession.defaultLook(films[i % films.count])
            _ = try await Renderer.shared.render(s, edit: e, viewport: Self.full, size: Self.screen, showFrame: false, histogram: true)
        }
        try await sample("自动调整分析", 5) { _ in _ = try await AutoAdjust.analyze(s, id: -12) }
    }

    /// 走真实编辑会话 (不建窗口): 每 8 ms 动一次滑块, 与界面拖动一致
    func test40Slider() async throws {
        let id = try await imported(photo())
        for (name, base) in [("影调", Edit.neutral), ("胶片", film)] {
            try await Catalog.shared.saveEdit(base.isNeutral ? nil : base, for: [id])
            trim()
            let s = EditSession(assetID: id)
            s.resize(CGSize(width: Self.screen.width / 2, height: Self.screen.height / 2), scale: 2)
            s.isEditing = true
            let first = try await ms {
                s.open()
                try await until("首帧") { s.hasFrame }
            }
            try record("打开照片到首帧 (\(name))", [first])
            try await until("解码完成") { !s.isDecoding }
            try? await Task.sleep(for: .milliseconds(500))

            var latency: [Double] = [], worst = 0.0, beat = CACurrentMediaTime()
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: .milliseconds(2))
            timer.setEventHandler { MainActor.assumeIsolated { let now = CACurrentMediaTime(); worst = max(worst, now - beat); beat = now } }
            timer.resume()
            var last = s.renderedFrames
            let (from, start) = (s.renderedFrames, CACurrentMediaTime())
            for i in 0..<240 {
                s.update("bench") { $0.exposure = sin(Float(i) / 20) + 0.001 }
                try await Task.sleep(for: .milliseconds(8))
                if s.renderedFrames != last { last = s.renderedFrames; latency.append(s.renderMilliseconds) }
            }
            let fps = Double(s.renderedFrames - from) / (CACurrentMediaTime() - start)
            timer.cancel()
            s.endGesture()
            try record("拖动滑块 \(name)", [fps], unit: "帧/秒")
            try record("拖动滑块 \(name): 单帧延迟", latency)
            try record("拖动滑块 \(name): 主线程最长停顿", [worst * 1000])
            await s.flush()?.value
            s.close()
        }
        try await Catalog.shared.saveEdit(nil, for: [id])
    }
    private func until(_ what: String, _ ok: () -> Bool) async throws {
        let end = Date.now.addingTimeInterval(30)
        while !ok() {
            guard Date.now < end else { throw CatalogError(message: "等待超时: \(what)") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    // MARK: 导出

    func test50Export() async throws {
        let id = try await imported(photo()), folder = Self.dir.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func run(_ name: String, _ id: Int64, _ e: Edit?, _ o: ExportOptions = .init()) async throws {
            try await Catalog.shared.saveEdit(e, for: [id])
            try await sample("导出 \(name)", 3, before: trim) { _ in
                let bad = await Exporter.shared.export([id], options: o, to: folder) { _, _ in }
                XCTAssertEqual(bad, [])
            }
            try await Catalog.shared.saveEdit(nil, for: [id])
        }
        try await run("24MP JPEG, 未编辑", id, nil)
        try await run("24MP JPEG, 套胶片", id, film)
        try await run("24MP HEIF, 套胶片", id, film, { var o = ExportOptions(); o.format = .heif; return o }())
        try await run("缩到 2048, 套胶片", id, film, { var o = ExportOptions(); o.longEdge = 2048; return o }())
        if let raw = nef() {
            let to = Self.dir.appending(path: "raw.NEF")
            try? FileManager.default.copyItem(at: raw, to: to)
            try await run("RAW, 套胶片", try await imported(to), film)
        }
    }

    // MARK: 分析

    func test60Analysis() async throws {
        let image = try XCTUnwrap(ImageSupport.thumbnail(photo(), pixel: 1600))
        try await sample("后台分析 (每张, 无人脸)", 5) { _ in _ = await PhotoAnalyzer.analyze(image, id: -1) }
        if let p = ProcessInfo.processInfo.environment["DEVELOPFILM_BENCH_FACE"], let face = ImageSupport.thumbnail(URL(fileURLWithPath: p), pixel: 1600) {
            try await sample("后台分析 (每张, 人像)", 5) { _ in _ = await PhotoAnalyzer.analyze(face, id: -1) }
        }
    }

    func test99Memory() throws {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
        XCTAssertEqual(ok, 0)
        try record("全程内存峰值", [Double(info.ri_lifetime_max_phys_footprint) / 1_048_576], unit: "MB")
        try? FileManager.default.removeItem(at: Self.dir)
    }
}
