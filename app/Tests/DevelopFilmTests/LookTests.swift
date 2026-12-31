@testable import DevelopFilm
import simd
import XCTest

/// 追色与用户 LUT
@MainActor
final class LookTests: LibraryTestCase {
    private typealias Pixels = [SIMD4<Float>]

    private func render(_ s: RenderSource, _ e: Edit = .neutral, size: CGSize? = nil) async throws -> Pixels {
        let o = Geometry(source: s.fullSize, crop: e.crop).output
        let k = min(1, 256 / max(o.width, o.height))
        let out = try await Renderer.shared.render(s, edit: e, viewport: fullFrame, size: size ?? CGSize(width: (o.width * k).rounded(), height: (o.height * k).rounded()), showFrame: false, histogram: false)
        return try await Renderer.shared.pixels(of: out.texture)
    }
    private func source(_ u: URL) async throws -> RenderSource {
        try await RawDecoder.shared.source(id: -7, path: u.path, edit: .neutral, maxPixel: nil)
    }

    private static func encode(_ v: Float) -> Float {
        let x = min(max(v, 0), 1)
        return x <= 0.0031308 ? x * 12.92 : 1.055 * pow(x, 1 / 2.4) - 0.055
    }
    private static func decode(_ x: Float) -> Float { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
    private static func each(_ c: SIMD3<Float>, _ f: (Float) -> Float) -> SIMD3<Float> { SIMD3(f(c.x), f(c.y), f(c.z)) }

    /// 画面统计: 平均亮度 (显示编码, 0...1) 与冷暖 (红蓝之差, 正为暖)
    private struct Feel { var light: Float; var warm: Float }
    private func feel(_ p: Pixels) -> Feel {
        var f = Feel(light: 0, warm: 0)
        for c in p {
            let e = Self.each(SIMD3(c.x, c.y, c.z), Self.encode)
            f.light += (e * SIMD3(0.229, 0.6917, 0.0793)).sum()
            f.warm += e.x - e.z
        }
        return Feel(light: f.light / Float(p.count), warm: f.warm / Float(p.count))
    }

    // MARK: 厂商标定

    /// 拍一张正弦条纹, 量成片里还剩多少反差 (相对很粗的条纹), 应接近厂商公布的 MTF。
    /// 135 画幅 6000 像素宽, 每像素 6 µm。
    func testSharpnessFollowsTheDatasheet() async throws {
        XCTAssertEqual(Set(FilmCalibration.table.keys), Set(FilmCatalog.films.map(\.id)), "每款胶片都要有标定")
        func contrast(_ film: String, _ cyclesPerMM: Float) async throws -> SIMD3<Float> {
            let w = 6000, h = 8, k = 2 * Float.pi * cyclesPerMM * 0.006
            var px = [Float](repeating: 1, count: w * h * 4)
            for i in 0..<w * h { for c in 0..<3 { px[i * 4 + c] = 0.184 * (1 + 0.1 * sin(k * Float(i % w))) } }
            let s = RenderSource(texture: try makeTable(Renderer.shared.device, px, w, h), fullSize: CGSize(width: w, height: h), isRaw: true)
            var e = Edit.neutral
            var look = EditSession.defaultLook(try XCTUnwrap(FilmCatalog.profile(film)))
            look.grain = 0
            e.film = look
            let p = try await render(s, e, size: CGSize(width: w, height: h))
            var (a, b, m) = (SIMD3<Double>.zero, SIMD3<Double>.zero, SIMD3<Double>.zero)
            for x in 1000..<5000 {
                let q = p[4 * w + x], v = SIMD3(Double(q.x), Double(q.y), Double(q.z)), t = Double(k) * Double(x)
                a += v * sin(t); b += v * cos(t); m += v
            }
            return SIMD3<Float>((a * a + b * b).squareRoot() / m)
        }
        // 公布值: 30 与 50 线对/毫米, R/G/B, 从数据表曲线读图; 只公布一条曲线的三层相同
        let published: [String: (SIMD3<Float>, SIMD3<Float>)] = [
            "fujifilm_c200": ([82, 82, 82], [58, 58, 58]),
            "fujifilm_pro_400h": ([74, 74, 74], [51, 51, 51]),
            "fujifilm_provia_100f": ([68, 68, 68], [34.5, 34.5, 34.5]),
            "fujifilm_velvia_100": ([65, 65, 65], [45, 45, 45]),
            "fujifilm_xtra_400": ([82, 82, 82], [58, 58, 58]),
            "kodak_ektachrome_100": ([45, 62, 70], [23, 37, 46]),
            "kodak_ektar_100": ([62, 82, 74], [29, 54, 54]),
            "kodak_kodachrome_64": ([65, 65, 65], [30, 30, 30]),
            "kodak_portra_160": ([59, 90.5, 75], [31, 67, 55]),
            "kodak_portra_400": ([65, 88, 88], [39, 61, 64]),
            "kodak_portra_800": ([56, 88, 88], [30.5, 57, 67]),
            "kodak_verita_200d": ([54, 78, 66], [26, 45, 38.5]),
            "kodak_vision3_200t": ([66, 86, 93.5], [34, 55, 67]),
            "kodak_vision3_250d": ([57, 76, 84], [31, 53, 62]),
            "kodak_vision3_500t": ([57.5, 79, 86.5], [32.5, 52.5, 59]),
            "kodak_vision3_50d": ([57, 69, 61], [31, 42, 39]),
        ]
        var errors: [Float] = []
        for (film, (at30, at50)) in published.sorted(by: { $0.key < $1.key }) {
            let base = try await contrast(film, 0.5)
            for (f, want) in [(Float(30), at30), (50, at50)] {
                let got = try await contrast(film, f) / base * 100
                print("MTF \(film) \(f): 公布 \(want) 实测 \(got)")
                for c in 0..<3 { XCTAssertEqual(got[c] / want[c], 1, accuracy: 0.21, "\(film) \(f) 通道 \(c)"); errors.append(abs(got[c] / want[c] - 1)) }
            }
        }
        XCTAssertLessThan(errors.reduce(0, +) / Float(errors.count), 0.08, "平均误差")
    }

    /// 颗粒强度按 FilmCalibration 缩放: 均匀灰上新旧两种标定的噪点之比就是标定系数
    func testGrainFollowsTheCalibration() async throws {
        func noise(_ film: String, _ emulsion: Int) async throws -> Float {
            let n = 256
            let s = RenderSource(texture: try makeTable(Renderer.shared.device, [Float](repeating: 0.184, count: n * n * 4), n, n), fullSize: CGSize(width: n, height: n), isRaw: true)
            var e = Edit.neutral
            var look = EditSession.defaultLook(try XCTUnwrap(FilmCatalog.profile(film)))
            (look.emulsion, look.format) = (emulsion, 3) // 约 12 µm/像素
            e.film = look
            let p = try await render(s, e, size: CGSize(width: n, height: n)).map { log(max($0.y, 1e-5)) }
            let m = p.reduce(0, +) / Float(p.count)
            return (p.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Float(p.count)).squareRoot()
        }
        for film in ["fujifilm_xtra_400", "kodak_kodachrome_64", "kodak_portra_800", "kodak_ektar_100"] {
            let (new, old) = (try await noise(film, 2), try await noise(film, 1))
            print("颗粒 \(film): \(new / old), 标定 \(FilmCalibration.of(film).grain.y)")
            XCTAssertEqual(new / old / FilmCalibration.of(film).grain.y, 1, accuracy: 0.06, film)
        }
    }

    // MARK: 冲洗与成片方式

    /// 拍一块均匀的灰 (无颗粒), 返回成片中央的颜色, 显示编码 0...1
    private func patch(_ level: Float, _ film: String, _ change: (inout Edit.FilmLook) -> Void) async throws -> SIMD3<Float> {
        let n = 64
        let px = (0..<n * n).flatMap { _ -> [Float] in [level, level, level, 1] }
        let s = RenderSource(texture: try makeTable(Renderer.shared.device, px, n, n), fullSize: CGSize(width: n, height: n), isRaw: true)
        var look = EditSession.defaultLook(try XCTUnwrap(FilmCatalog.profile(film)))
        look.grain = 0
        change(&look)
        var e = Edit.neutral
        e.film = look
        let c = try await render(s, e, size: CGSize(width: n, height: n))[n * n / 2 + n / 2]
        return Self.each(SIMD3(c.x, c.y, c.z), Self.encode)
    }
    private static let negatives = FilmCatalog.films.filter { !$0.positive }.map(\.id)

    func testScannedGrayIsNeutral() async throws {
        for film in Self.negatives {
            for scanner in FilmCatalog.scanners {
                let c = try await patch(0.184, film) { ($0.output, $0.scanner) = (.scan, scanner.id) }
                print("扫描中灰 \(film) \(scanner.id): \(c)")
                XCTAssertLessThan(c.max() - c.min(), 0.03, "\(film) \(scanner.id) 偏色")
                XCTAssertTrue((0.3...0.65).contains(c.y), "\(film) \(scanner.id) 亮度 \(c.y)")
            }
        }
    }

    func testLightboxShowsTheNegative() async throws {
        for film in Self.negatives {
            let dark = try await patch(0.03, film) { $0.output = .lightbox }, bright = try await patch(0.7, film) { $0.output = .lightbox }
            for c in 0..<3 { XCTAssertLessThan(bright[c], dark[c], "\(film) 通道 \(c): 场景越亮, 底片越深") }
        }
    }

    func testPushRaisesContrast() async throws {
        for film in Self.negatives where (FilmCatalog.profile(film)?.pushRange.upperBound ?? 0) >= 1 {
            func gap(_ push: Float) async throws -> Float {
                let (a, b) = (try await patch(0.12, film) { $0.push = push }, try await patch(0.28, film) { $0.push = push })
                return b.y - a.y
            }
            let (normal, pushed) = (try await gap(0), try await gap(1))
            print("推冲 \(film): 两级灰之差 \(normal) → \(pushed)")
            XCTAssertGreaterThan(pushed, normal * 1.05, film)
        }
    }

    func testZeroAmountScanIsTheOriginal() async throws {
        // 有明暗边缘才能看出扫描仪的模糊是否也关掉了
        let n = 256
        let px = (0..<n * n).flatMap { i -> [Float] in (i % n) / 8 % 2 == 0 ? [0.05, 0.1, 0.2, 1] : [0.6, 0.5, 0.3, 1] }
        let s = RenderSource(texture: try makeTable(Renderer.shared.device, px, n, n), fullSize: CGSize(width: n, height: n), isRaw: true)
        let base = try await render(s, .neutral)
        for scanner in FilmCatalog.scanners {
            var e = Edit.neutral
            e.film = .init(format: 0.5, amount: 0, output: .scan, scanner: scanner.id) // 约 2 µm/像素
            let d = difference(try await render(s, e), base)
            XCTAssertLessThan(d.max, 1.5, scanner.id)
        }
    }

    /// 扫描仪的光学模糊: 拍正弦条纹, 与没有模糊的理论值相比, 反差应按高斯衰减
    func testScannerBlurHasTheRightWidth() async throws {
        let w = 3000, h = 8, um: Float = 2, frequency: Float = 0.05 // 50 线对/毫米
        /// 细条纹相对粗条纹的反差
        func response(_ look: Edit.FilmLook) async throws -> Float {
            var out: [Float] = []
            for f in [frequency, 0.0005] as [Float] {
                let k = 2 * Float.pi * f * um
                var px = [Float](repeating: 1, count: w * h * 4)
                for i in 0..<w * h { for c in 0..<3 { px[i * 4 + c] = 0.184 * (1 + 0.1 * sin(k * Float(i % w))) } }
                let s = RenderSource(texture: try makeTable(Renderer.shared.device, px, w, h), fullSize: CGSize(width: w, height: h), isRaw: true)
                var e = Edit.neutral
                e.film = look
                let p = try await render(s, e, size: CGSize(width: w, height: h))
                var (a, b, m) = (0.0, 0.0, 0.0)
                for x in 500..<2500 {
                    let v = Double(p[4 * w + x].y), t = Double(k) * Double(x)
                    a += v * sin(t); b += v * cos(t); m += v
                }
                out.append(Float((a * a + b * b).squareRoot() / m))
            }
            return out[0] / out[1]
        }
        var tested = 0
        for scanner in FilmCatalog.scanners {
            var look = Edit.FilmLook()
            (look.grain, look.format) = (0, um * Float(w) / 1000)
            let plain = try await response(look)
            (look.output, look.scanner) = (.scan, scanner.id)
            let sigma = try FilmTables(.init(look), device: Renderer.shared.device).scanSigma(format: look.format)
            guard sigma / um >= 0.3 else { continue }
            tested += 1
            let got = try await response(look) / plain, want = exp(-2 * pow(.pi * sigma * frequency, 2))
            print("扫描仪模糊 \(scanner.id): σ \(sigma) µm, 应为 \(want) 实测 \(got)")
            XCTAssertEqual(got, want, accuracy: 0.06, scanner.id)
        }
        if tested == 0 { throw XCTSkip("没有带光学模糊的扫描仪") }
    }

    // MARK: 追色

    private func ramp(_ name: String, _ tint: SIMD3<Float>, _ lo: Float, _ hi: Float) throws -> URL {
        try png(name, 256, 128) { x, _ in tint * (lo + (hi - lo) * x) }
    }
    private func match(_ s: EditSession, _ u: URL) async {
        s.matchLook(to: u)
        XCTAssertNotNil(s.busy)
        await eventually("追色结束") { s.busy == nil }
    }
    /// 追色前后与参考图的距离, 亮度与冷暖都要明显缩小
    private func assertCloser(_ s: EditSession, _ u: URL, _ limit: Float, _ text: String, line: UInt = #line) async throws {
        let src = try XCTUnwrap(s.source)
        let goal = feel(try await render(try await source(u))), before = feel(try await render(src))
        await match(s, u)
        XCTAssertNil(store.errorMessage, text, line: line)
        let after = feel(try await render(src, s.edit))
        print("  \(text): 亮度 \(before.light) → \(after.light) 参考 \(goal.light); 冷暖 \(before.warm) → \(after.warm) 参考 \(goal.warm)")
        XCTAssertLessThan(abs(after.light - goal.light), abs(before.light - goal.light) * limit, "\(text): 亮度", line: line)
        XCTAssertLessThan(abs(after.warm - goal.warm), abs(before.warm - goal.warm) * limit, "\(text): 冷暖", line: line)
        s.undo()
        XCTAssertTrue(s.edit.isNeutral, "\(text): 一步撤销", line: line)
    }

    func testMatchMovesTowardReference() async throws {
        let ids = try await library([try ramp("gray.png", SIMD3(1, 1, 1), 0.1, 0.85)])
        let s = await open(ids[0], editing: true)
        try await assertCloser(s, try ramp("warm.png", SIMD3(0.65, 0.5, 0.35), 0.15, 1), 0.6, "暖而暗")
        try await assertCloser(s, try ramp("cool.png", SIMD3(0.75, 0.88, 1), 0.35, 0.95), 0.6, "冷而亮")
    }

    func testMatchRealPhotos() async throws {
        let photos = ["beach-daylight.jpg", "coffee.png"], refs = [["sunset.jpg", "coffee.png"], ["ice.jpg", "beach-daylight.jpg"]]
        let from = try photos.map { n in
            let to = dir.appending(path: n)
            try FileManager.default.copyItem(at: TestData.photo("photos/" + n), to: to)
            return to
        }
        let ids = try await library(from)
        for (i, id) in ids.enumerated() {
            let s = await open(id, editing: true)
            for r in refs[i] { try await assertCloser(s, TestData.photo("photos/" + r), 0.75, "\(photos[i]) → \(r)") }
            s.close()
        }
    }

    func testMatchingItselfChangesAlmostNothing() async throws {
        let u = dir.appending(path: "burst-3.jpg")
        try FileManager.default.copyItem(at: TestData.small("burst-3.jpg"), to: u)
        let ids = try await library([u])
        let s = await open(ids[0], editing: true)
        await match(s, u)
        XCTAssertNil(store.errorMessage)
        let src = try XCTUnwrap(s.source)
        let d = difference(try await render(src, s.edit), try await render(src))
        XCTAssertLessThan(d.mean, 2, "与自己匹配不应改变画面 (1/255)")
    }

    func testMatchKeepsCropFilmAndIsOneStep() async throws {
        let ids = try await library([try ramp("gray.png", SIMD3(1, 1, 1), 0.1, 0.85)])
        var before = Edit.neutral
        before.crop = .init(x: 0.1, y: 0.2, w: 0.5, h: 0.5, angle: 3, turns: 1, flipped: true)
        before.film = .init(film: "kodak_ektar_100", paper: "kodak_supra_endura", filmEV: 0.5, grain: 2)
        before.lut = .init(name: "某个 LUT", amount: 30)
        before.beauty.smooth = 20
        before.masks = [.init(kind: .radial, exposure: 1)]
        before.strokes = [.init(tool: .bloat, points: [0.5, 0.5])]
        try await save(before, ids[0])
        let s = await open(ids[0], editing: true)
        await eventually("识别人物结束") { s.busy == nil && s.isPeopleReady }
        await match(s, try ramp("warm.png", SIMD3(0.65, 0.5, 0.35), 0.15, 1))
        let e = s.edit
        XCTAssertNotEqual(e.exposure, 0)
        XCTAssertGreaterThan(e.temp, 0)
        XCTAssertEqual(e.crop, before.crop)
        XCTAssertEqual(e.film, before.film)
        XCTAssertEqual(e.lut, before.lut)
        XCTAssertEqual(e.beauty, before.beauty)
        XCTAssertEqual(e.masks, before.masks)
        XCTAssertEqual(e.strokes, before.strokes)
        s.undo()
        XCTAssertEqual(s.edit, before)
        XCTAssertFalse(s.canUndo, "只占一步")
        s.redo()
        XCTAssertEqual(s.edit, e)
    }

    /// 高光染橙、阴影染青的参考图: 分离色调要染成同样的颜色
    func testMatchedSplitToneHasTheRightHue() async throws {
        let gray = try await source(try ramp("gray.png", SIMD3(1, 1, 1), 0.1, 0.95))
        let ref = try await source(try png("split.png", 256, 128) { x, _ in
            SIMD3(repeating: 0.1 + 0.8 * x) + (x < 0.5 ? SIMD3(-0.05, 0.02, 0.05) : SIMD3(0.06, 0, -0.07))
        })
        var e = Edit.neutral
        e.merge(try await AutoAdjust.match(gray, to: ref).filter { $0.key.hasPrefix("grade") })
        let (got, want) = (try await render(gray, e), try await render(ref))
        /// 画面一侧的平均 OkLab 色相 (度)
        func hue(_ p: Pixels, _ side: Range<Int>) -> Float {
            var sum = SIMD2<Float>.zero
            for (i, c) in p.enumerated() where side.contains(i % 256) {
                let v = Self.p3to709 * SIMD3(c.x, c.y, c.z)
                let l = cbrt(0.4122214708 * v.x + 0.5363325363 * v.y + 0.0514459929 * v.z)
                let m = cbrt(0.2119034982 * v.x + 0.6806995451 * v.y + 0.1073969566 * v.z)
                let s = cbrt(0.0883024619 * v.x + 0.2817188376 * v.y + 0.6299787005 * v.z)
                sum += SIMD2(1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
            }
            return atan2(sum.y, sum.x) * 180 / .pi
        }
        func gap(_ side: Range<Int>) -> Float { abs(remainder(hue(got, side) - hue(want, side), 360)) }
        let (high, low) = (gap(200..<250), gap(10..<60))
        print("  色相差: 高光 \(high)°, 阴影 \(low)°")
        XCTAssertLessThan(high, 15, "高光色相")
        XCTAssertLessThan(low, 15, "阴影色相")
    }

    func testBrokenReferenceIsReported() async throws {
        let ids = try await library([try ramp("gray.png", SIMD3(1, 1, 1), 0.1, 0.85)])
        var before = Edit.neutral
        before.exposure = 0.3
        try await save(before, ids[0])
        let s = await open(ids[0], editing: true)
        let text = dir.appending(path: "text.jpg"), empty = dir.appending(path: "empty.png")
        try Data("这不是照片".utf8).write(to: text)
        try Data().write(to: empty)
        for u in [text, empty, dir.appending(path: "没有这个文件.jpg"), try TestData.small("edge-1x1.png")] {
            store.errorMessage = nil
            await match(s, u)
            XCTAssertNotNil(store.errorMessage, "\(u.lastPathComponent) 应有提示")
            XCTAssertEqual(s.edit, before, u.lastPathComponent)
            XCTAssertFalse(s.canUndo, "\(u.lastPathComponent) 不应多出一步撤销")
        }
        store.errorMessage = nil
        await match(s, try ramp("warm.png", SIMD3(0.65, 0.5, 0.35), 0.15, 1))
        XCTAssertNil(store.errorMessage)
        XCTAssertNotEqual(s.edit, before, "失败后仍能再用")
    }

    func testExtremeReferencesStayFinite() async throws {
        let black = try png("black.png") { _, _ in .zero }, white = try png("white.png") { _, _ in SIMD3(1, 1, 1) }
        let color = try ramp("color.png", SIMD3(1, 0.5, 0.2), 0.05, 1)
        let refs = [black, white, color, try TestData.small("edge-gray.jpg"), try TestData.small("under.jpg")]
        for a in [color, black] {
            let s = try await source(a)
            for u in refs {
                var e = Edit.neutral
                e.merge(try await AutoAdjust.match(s, to: try await source(u)))
                let name = "\(a.lastPathComponent) → \(u.lastPathComponent)"
                XCTAssertTrue([e.exposure, e.contrast, e.temp, e.tint, e.saturation, e.gradeShadows.hue, e.gradeShadows.amount, e.gradeHighlights.hue, e.gradeHighlights.amount].allSatisfy(\.isFinite), name)
                XCTAssertEqual(Edit(json: e.json), e, "\(name) 能存能读")
                let shown = try await render(s, e)
                XCTAssertTrue(shown.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, "\(name) 渲染出 NaN")
            }
        }
        let s = try await source(color)
        for u in [black, try TestData.small("edge-gray.jpg")] {
            let m = try await AutoAdjust.match(s, to: try await source(u))
            XCTAssertLessThan(try XCTUnwrap(m["saturation"] as? Double), -20, "没有颜色的参考图应降低饱和度")
        }
    }

    // MARK: LUT

    private static let folder = Catalog.supportDirectory.appending(path: "LUTs", directoryHint: .isDirectory)
    private static func file(_ name: String) -> URL { folder.appending(path: name + ".cube") }
    private static let p3to709 = simd_float3x3(rows: [SIMD3(1.22494018, -0.22494018, 0), SIMD3(-0.04205695, 1.04205695, 0), SIMD3(-0.01963755, -0.07863605, 1.09827360)])

    /// 格点文本, 红变化最快; `f` 的输入是格点位置 0...1
    private func grid(_ n: Int, _ f: (SIMD3<Float>) -> SIMD3<Float>) -> String {
        var out = ""
        let k = 1 / Float(n - 1)
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let c = f(SIMD3(Float(r), Float(g), Float(b)) * k)
            out += "\(c.x) \(c.y) \(c.z)\n"
        } } }
        return out
    }
    private func cube(_ n: Int, _ header: String = "", _ f: (SIMD3<Float>) -> SIMD3<Float>) -> String { "LUT_3D_SIZE \(n)\n\(header)\n" + grid(n, f) }

    @discardableResult
    private func install(_ name: String, _ text: String) throws -> String {
        try install(name, Data(text.utf8))
    }
    @discardableResult
    private func install(_ name: String, _ data: Data) throws -> String {
        let u = dir.appending(path: name + ".cube")
        try data.write(to: u)
        addTeardownBlock { try? FileManager.default.removeItem(at: Self.file(name)) }
        return try Renderer.importLUT(u)
    }

    /// 16×16×16 种 sRGB 颜色
    private func palette() async throws -> RenderSource {
        try await source(try png("palette.png", 64, 64) { x, y in
            let i = Int((x * 63).rounded()) + Int((y * 63).rounded()) * 64
            return SIMD3(Float(i % 16), Float(i / 16 % 16), Float(i / 256)) / 15
        })
    }
    private func shot(_ s: RenderSource, _ name: String?, _ amount: Float = 100) async throws -> Pixels {
        var e = Edit.neutral
        e.lut = name.map { .init(name: $0, amount: amount) }
        return try await render(s, e, size: s.fullSize)
    }
    /// 逐像素误差, 显示编码后的 1/255
    private func difference(_ a: Pixels, _ b: Pixels) -> (max: Float, mean: Float) {
        XCTAssertEqual(a.count, b.count)
        var (top, sum) = (Float(0), Float(0))
        for (x, y) in zip(a, b) {
            for c in 0..<3 {
                let d = abs(Self.encode(x[c]) - Self.encode(y[c])) * 255
                (top, sum) = (max(top, d), sum + d)
            }
        }
        return (top, sum / Float(a.count * 3))
    }
    /// LUT 的数学定义: 输入输出都是 sRGB 编码值
    private func ideal(_ base: Pixels, _ f: (SIMD3<Float>) -> SIMD3<Float>) -> Pixels {
        base.map { c in
            let e = Self.each(Self.p3to709 * SIMD3(c.x, c.y, c.z), Self.encode)
            let o = Self.p3to709.inverse * Self.each(f(e), Self.decode)
            return SIMD4(o, 1)
        }
    }
    private func assertIdeal(_ s: RenderSource, _ name: String, _ text: String, line: UInt = #line, _ f: (SIMD3<Float>) -> SIMD3<Float>) async throws {
        let d = difference(try await shot(s, name), ideal(try await shot(s, nil), f))
        XCTAssertLessThan(d.max, 2, "\(text): 最大误差 (1/255)", line: line)
        XCTAssertLessThan(d.mean, 0.4, "\(text): 平均误差 (1/255)", line: line)
    }
    private static func invert(_ c: SIMD3<Float>) -> SIMD3<Float> { SIMD3(repeating: 1) - c }
    /// 三个通道互不相同, 能查出通道或轴序弄反
    private static func twist(_ c: SIMD3<Float>) -> SIMD3<Float> { SIMD3(c.z, c.x * c.x, 0.2 + 0.6 * c.y) }

    func testIdentityAndSizes() async throws {
        let s = try await palette()
        for n in [2, 17, 33, 65] {
            try await assertIdeal(s, try install("t-identity-\(n)", cube(n) { $0 }), "恒等 \(n)") { $0 }
            let d = difference(try await shot(s, "t-identity-\(n)"), try await shot(s, nil))
            XCTAssertLessThan(d.max, 2, "恒等 \(n) 不应改变画面")
            try await assertIdeal(s, try install("t-invert-\(n)", cube(n, "", Self.invert)), "反相 \(n)", Self.invert)
            if n > 2 { try await assertIdeal(s, try install("t-twist-\(n)", cube(n, "", Self.twist)), "换通道 \(n)", Self.twist) }
        }
    }

    func testAmount() async throws {
        let s = try await palette(), name = try install("t-amount", cube(17, "", Self.invert))
        let none = try await shot(s, nil), full = try await shot(s, name, 100), half = try await shot(s, name, 50)
        let zero = try await shot(s, name, 0)
        XCTAssertEqual(zero, none, "强度 0 等于不用 LUT")
        XCTAssertGreaterThan(difference(full, none).mean, 40)
        for (i, h) in half.enumerated() {
            for c in 0..<3 {
                let (a, b) = (min(none[i][c], full[i][c]), max(none[i][c], full[i][c]))
                guard h[c] >= a - 0.002, h[c] <= b + 0.002 else { return XCTFail("强度 50 应落在两端之间: \(h[c]) 不在 \(a)...\(b)") }
                if b - a > 0.2, h[c] - a < (b - a) * 0.2 || b - h[c] < (b - a) * 0.2 { return XCTFail("强度 50 应离两端都远") }
            }
        }
    }

    func testDomain() async throws {
        let s = try await palette()
        // 每通道范围不同; 范围外取边缘的值
        let lo = SIMD3<Float>(0.25, 0, -0.5), hi = SIMD3<Float>(0.75, 1, 1.5)
        func inside(_ c: SIMD3<Float>) -> SIMD3<Float> { simd_clamp((c - lo) / (hi - lo), .zero, SIMD3(repeating: 1)) }
        let domain = "DOMAIN_MIN 0.25 0 -0.5\nDOMAIN_MAX 0.75 1 1.5"
        try await assertIdeal(s, try install("t-domain", cube(33, domain, Self.invert)), "DOMAIN") { Self.invert(inside($0)) }
        let range = try install("t-range", cube(17, "LUT_3D_INPUT_RANGE 0 2") { $0 * 2 })
        try await assertIdeal(s, range, "INPUT_RANGE 0–2 恒等") { $0 }
        // 一维 LUT, 每通道各自一条曲线
        let line = (0...64).map { i in let x = Float(i) / 64; return "\(x) \(1 - x) \(x * 0.5)" }.joined(separator: "\n")
        let one = try install("t-1d", "LUT_1D_SIZE 65\nLUT_1D_INPUT_RANGE 0.25 0.75\n" + line)
        try await assertIdeal(s, one, "一维") { c in
            let v = simd_clamp((c - 0.25) / 0.5, .zero, SIMD3(repeating: 1))
            return SIMD3(v.x, 1 - v.y, v.z * 0.5)
        }
    }

    func testTextVariants() async throws {
        let s = try await palette(), body = grid(9, Self.invert)
        let head = "# 由某软件导出\nTITLE \"夜 景 #3\"\n\nLUT_3D_SIZE 9\n"
        let variants: [(String, String)] = [
            ("注释与标题", head + "# 中间的注释\n" + body + "\n\n# 结尾"),
            ("CRLF", (head + body).replacingOccurrences(of: "\n", with: "\r\n")),
            ("制表符与多余空格", head + body.replacingOccurrences(of: " ", with: " \t ").replacingOccurrences(of: "\n", with: "  \n")),
            ("行尾注释", head.replacingOccurrences(of: "SIZE 9", with: "SIZE 9 # 边长") + body),
            ("结尾没有换行", head + body.trimmingCharacters(in: .newlines)),
        ]
        for (i, v) in variants.enumerated() {
            try await assertIdeal(s, try install("t-text-\(i)", v.1), v.0, Self.invert)
        }
    }

    /// Windows 记事本等保存的 UTF-8 常带 BOM
    func testByteOrderMark() async throws {
        let s = try await palette()
        let data = Data([0xEF, 0xBB, 0xBF]) + Data(("TITLE \"x\"\r\n" + cube(9, "", Self.invert).replacingOccurrences(of: "\n", with: "\r\n")).utf8)
        try await assertIdeal(s, try install("t-bom", data), "BOM", Self.invert)
    }

    func testBrokenFilesLeaveExistingLUTAlone() async throws {
        let s = try await palette(), good = cube(5, "", Self.invert)
        try install("t-keep", good)
        let before = try await shot(s, "t-keep"), names = Renderer.loadUserLUTs()
        let bad: [(String, Data)] = [
            ("空文件", Data()),
            ("乱码", Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 73) })),
            ("缺行", Data(good.split(separator: "\n").dropLast(3).joined(separator: "\n").utf8)),
            ("多行", Data((good + "0 0 0\n").utf8)),
            ("尺寸不符", Data(good.replacingOccurrences(of: "SIZE 5", with: "SIZE 6").utf8)),
            ("尺寸过大", Data("LUT_3D_SIZE 99999999\n0 0 0\n".utf8)),
            ("没有尺寸", Data(grid(5, Self.invert).utf8)),
            ("少一列", Data((good.split(separator: "\n").dropLast().joined(separator: "\n") + "\n0 0\n").utf8)),
            ("范围颠倒", Data(cube(5, "DOMAIN_MIN 1 1 1\nDOMAIN_MAX 0 0 0", Self.invert).utf8)),
            ("无穷大", Data((good.split(separator: "\n").dropLast().joined(separator: "\n") + "\n0 0 1e99\n").utf8)),
        ]
        for (text, data) in bad {
            for name in ["t-keep", "t-new"] {
                XCTAssertThrowsError(try install(name, data), text) { XCTAssertFalse($0.localizedDescription.isEmpty) }
            }
        }
        XCTAssertEqual(try String(contentsOf: Self.file("t-keep"), encoding: .utf8), good, "原文件不变")
        XCTAssertEqual(Renderer.loadUserLUTs(), names, "坏文件不进列表")
        let kept = try await shot(s, "t-keep")
        XCTAssertEqual(kept, before)
        Renderer.shared.trimCaches()
        let reloaded = try await shot(s, "t-keep")
        XCTAssertEqual(reloaded, before, "重新从磁盘读也一样")
    }

    func testReimportSameNameReplaces() async throws {
        let s = try await palette()
        try install("t-same", cube(5, "", Self.invert))
        try await assertIdeal(s, "t-same", "第一版", Self.invert)
        try install("t-same", cube(17, "", Self.twist))
        try await assertIdeal(s, "t-same", "第二版", Self.twist)
        XCTAssertEqual(Renderer.loadUserLUTs().count { $0 == "t-same" }, 1)
    }

    /// 编辑时重新导入正在用的 LUT, 步骤与 AdjustPanel 的导入按钮相同
    func testCanvasFollowsReimportedLUT() async throws {
        let ids = try await library([try ramp("gray.png", SIMD3(1, 1, 1), 0.7, 0.95)])
        let s = await open(ids[0], editing: true)
        s.resize(CGSize(width: 300, height: 200), scale: 1)
        func pick(_ text: String) throws {
            let n = try install("t-canvas", text)
            s.update("lut") { $0.lut = .init(name: n, amount: $0.lut?.amount ?? 100) }
            s.endGesture()
        }
        func light() async throws -> Float {
            guard let f = s.frame else { return -1 }
            return feel(try await Renderer.shared.pixels(of: f.texture)).light
        }
        try pick(cube(2) { $0 })
        try await eventually("恒等 LUT 上屏") { try await light() > 0.6 }
        try pick(cube(2, "", Self.invert))
        try await eventually("新 LUT 上屏", seconds: 1) { try await light() < 0.4 }
    }

    func testDeletedLUTStillRenders() async throws {
        let s = try await palette(), text = cube(5, "", Self.invert)
        try install("t-gone", text)
        let with = try await shot(s, "t-gone"), without = try await shot(s, nil)
        try FileManager.default.removeItem(at: Self.file("t-gone"))
        Renderer.shared.trimCaches() // 相当于下次启动
        let gone = try await shot(s, "t-gone")
        XCTAssertEqual(gone, without, "找不到 LUT 时按没有 LUT 显示")
        XCTAssertFalse(Renderer.loadUserLUTs().contains("t-gone"))
        try install("t-gone", text)
        let restored = try await shot(s, "t-gone")
        XCTAssertEqual(restored, with, "补回文件后恢复")
    }

    func testNamesAndList() async throws {
        let s = try await palette()
        let names = ["t 柯达 暖调 #1", "t 50%20灰?&=+", "t.v1.2", "t「夜」🌙", "t:冒号", "t-10", "t-9"]
        for n in names {
            XCTAssertEqual(try install(n, cube(3, "", Self.invert)), n)
            var e = Edit.neutral
            e.lut = .init(name: n)
            XCTAssertEqual(Edit(json: e.json).lut?.name, n)
            try await assertIdeal(s, n, n, Self.invert)
        }
        let upper = dir.appending(path: "t-upper.CUBE")
        try Data(cube(3) { $0 }.utf8).write(to: upper)
        addTeardownBlock { try? FileManager.default.removeItem(at: Self.file("t-upper")) }
        XCTAssertEqual(try Renderer.importLUT(upper), "t-upper")
        let other = Self.folder.appending(path: "t-说明.txt")
        try Data("x".utf8).write(to: other)
        defer { try? FileManager.default.removeItem(at: other) }
        let list = Renderer.loadUserLUTs()
        XCTAssertTrue(Set(names + ["t-upper"]).isSubset(of: list), "\(list)")
        XCTAssertFalse(list.contains("t-说明"))
        XCTAssertLessThan(try XCTUnwrap(list.firstIndex(of: "t-9")), try XCTUnwrap(list.firstIndex(of: "t-10")), "数字按大小排")
    }

    func testExportMatchesPreview() async throws {
        let ids = try await library([try png("photo.png", 300, 200) { x, y in SIMD3(x, 0.2 + 0.6 * y, 1 - x) }])
        var e = Edit.neutral
        (e.exposure, e.contrast, e.crop.w) = (0.3, 20, 0.8)
        e.lut = .init(name: try install("t-export", cube(17, "", Self.twist)), amount: 70)
        try await save(e, ids[0])
        let s = await open(ids[0], editing: false)
        let src = try XCTUnwrap(s.source)
        let preview = try await render(src, e, size: CGSize(width: 240, height: 200))
        for (format, ext) in [(ExportOptions.Format.png, "png"), (.tiff16, "tif")] {
            var o = ExportOptions()
            (o.format, o.suffix) = (format, "-导出")
            let bad = await Exporter.shared.export(ids, options: o, to: dir) { _, _ in }
            XCTAssertEqual(bad, [])
            let out = try await source(dir.appending(path: "photo-导出.\(ext)"))
            XCTAssertEqual(out.fullSize, CGSize(width: 240, height: 200))
            let d = difference(try await render(out, size: out.fullSize), preview)
            XCTAssertLessThan(d.max, 3, "\(ext) 与预览的最大误差 (1/255)")
            XCTAssertLessThan(d.mean, 0.5, "\(ext) 与预览的平均误差 (1/255)")
        }
        var plain = e
        plain.lut = nil
        let bare = try await render(src, plain, size: CGSize(width: 240, height: 200))
        XCTAssertGreaterThan(difference(bare, preview).mean, 10, "LUT 确实起了作用")
    }
}
