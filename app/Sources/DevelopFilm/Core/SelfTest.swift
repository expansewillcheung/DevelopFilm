import CDFCore
import CoreImage
import Foundation
import Metal
import simd

/// 命令行 `--self-test`: 数值对照、每个编辑字段是否生效、分块导出一致性与性能。
enum SelfTest {
    static func run() async -> Int32 {
        let t = Runner()
        print("DevelopFilm 自检 — \(Renderer.shared.device.name)")
        do {
            try await t.film()
            let source = try t.portrait(width: 1536, height: 1024)
            try await t.neutral(source)
            try await t.fields(source)
            try await t.lighting()
            try await t.tiles()
            try await t.sharpness()
            try await t.scenes()
            try await t.search()
            try await t.library()
            try await t.people()
            try await t.recovery()
            try await t.huge()
            try await CanonSelfTest.run(t.check)
            try await t.timings()
        } catch {
            t.check(false, "运行中断: \(error.localizedDescription)")
        }
        print(t.failures == 0 ? "\n全部通过" : "\n\(t.failures) 项失败")
        return t.failures == 0 ? 0 : 1
    }

    private final class Runner {
        let r = Renderer.shared
        private(set) var failures = 0

        func check(_ ok: Bool, _ text: String) {
            print(ok ? "  ✓ \(text)" : "  ✗ \(text)")
            if !ok { failures += 1 }
        }

        static func encoded(_ v: Float) -> Float {
            let x = min(max(v, 0), 1)
            return x <= 0.0031308 ? x * 12.92 : 1.055 * pow(x, 1 / 2.4) - 0.055
        }
        /// 显示编码后的逐像素差异 (单位 1/255)
        static func difference(_ a: [SIMD4<Float>], _ b: [SIMD4<Float>]) -> (max: Float, mean: Float) {
            var top: Float = 0, sum: Float = 0
            for (x, y) in zip(a, b) {
                for c in 0..<3 {
                    let d = abs(encoded(x[c]) - encoded(y[c])) * 255
                    top = max(top, d)
                    sum += d
                }
            }
            return (top, sum / Float(max(a.count, 1) * 3))
        }

        func film() async throws {
            print("\n胶片: GPU 与 Rust 参考实现")
            var colors: [SIMD4<Float>] = []
            for r in [0.002, 0.03, 0.184, 0.7, 3] as [Float] {
                for g in [0.002, 0.03, 0.184, 0.7, 3] as [Float] {
                    for b in [0.002, 0.03, 0.184, 0.7, 3] as [Float] { colors.append(SIMD4(r, g, b, 1)) }
                }
            }
            check(!FilmCatalog.films.isEmpty && !FilmCatalog.scanners.isEmpty, "\(FilmCatalog.films.count) 种胶片, \(FilmCatalog.papers.count) 种相纸, \(FilmCatalog.scanners.count) 种扫描仪")
            for profile in FilmCatalog.films {
                var look = Edit.FilmLook()
                look.film = profile.id
                look.paper = profile.positive ? nil : profile.targetPrint
                look.filmEV = 0.5
                look.printEV = profile.positive ? 0 : 0.2
                let modes: [(String, (inout Edit.FilmLook) -> Void)] = [
                    ("", { _ in }), (" 扫描", { $0.output = .scan; $0.scanner = FilmCatalog.scanners.first?.id ?? "" }),
                    (" 观片台", { $0.output = .lightbox }), (" 推冲", { $0.push = profile.pushRange.upperBound }),
                ]
                for (mode, change) in modes where !(mode == " 推冲" && profile.pushRange.upperBound == 0) {
                    var look = look
                    change(&look)
                    let tables = try FilmTables(FilmTables.Key(look), device: r.device)
                    let expected = colors.map { c -> SIMD4<Float> in
                        var v = [c.x, c.y, c.z]
                        df_film_eval(tables.handle, &v, look.filmEV, look.printEV)
                        return SIMD4(v[0], v[1], v[2], 1)
                    }
                    let d = Self.difference(try await r.evaluateFilm(colors, look: look), expected)
                    check(d.max < 2 && d.mean < 0.4, String(format: "%@%@  最大 %.2f/255, 平均 %.3f/255", profile.name, mode, d.max, d.mean))
                }
            }
        }

        /// 合成人像: 渐变天空、纹理背景、带斑点和五官的脸
        func portrait(width w: Int, height h: Int) throws -> RenderSource {
            var px = [Float](repeating: 1, count: w * h * 4)
            var mask = [UInt8](repeating: 0, count: w * h * 4)
            var seed: UInt32 = 7
            func noise() -> Float {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return Float(seed >> 8) / 16_777_216 - 0.5
            }
            let aspect = Float(w) / Float(h)
            func inside(_ x: Float, _ y: Float, _ cx: Float, _ cy: Float, _ rx: Float, _ ry: Float) -> Bool {
                let dx = (x - cx) * aspect / rx, dy = (y - cy) / ry
                return dx * dx + dy * dy < 1
            }
            for j in 0..<h {
                for i in 0..<w {
                    let x = (Float(i) + 0.5) / Float(w), y = (Float(j) + 0.5) / Float(h)
                    var c = y < 0.35 ? SIMD3<Float>(0.18, 0.32, 0.75) * (1.2 - y) : SIMD3<Float>(0.10, 0.22, 0.05) * (0.4 + x * 2)
                    c *= 1 + noise() * 0.15
                    if x > 0.92 { c = SIMD3(6, 5, 4) } // 高光
                    if x < 0.05 { c = SIMD3(0.004, 0.005, 0.007) } // 暗部
                    let k = (j * w + i) * 4
                    if inside(x, y, 0.5, 0.5, 0.22, 0.30) {
                        c = SIMD3(0.52, 0.34, 0.24) * (0.75 + 0.5 * x) * (1 + 0.12 * sin(x * 160) * sin(y * 110) + noise() * 0.06)
                        if inside(x, y, 0.44, 0.52, 0.05, 0.02) || inside(x, y, 0.56, 0.52, 0.05, 0.02) { c *= 0.6 }
                        if inside(x, y, 0.44, 0.45, 0.035, 0.02) || inside(x, y, 0.56, 0.45, 0.035, 0.02) { c = SIMD3(0.5, 0.48, 0.45) }
                        if inside(x, y, 0.44, 0.45, 0.014, 0.014) || inside(x, y, 0.56, 0.45, 0.014, 0.014) { c = SIMD3(0.02, 0.015, 0.01) }
                        if inside(x, y, 0.5, 0.65, 0.07, 0.03) { c = SIMD3(0.42, 0.13, 0.11) }
                        if inside(x, y, 0.5, 0.65, 0.05, 0.01) { c = SIMD3(0.60, 0.52, 0.36) }
                        (mask[k], mask[k + 1]) = (255, 255)
                    }
                    if y < 0.35 { mask[k + 3] = 255 }
                    (px[k], px[k + 1], px[k + 2]) = (c.x, c.y, c.z)
                }
            }
            let texture = try makeTable(r.device, px, w, h)
            let masks = try r.device.workTexture(w, h, .rgba8Unorm, storage: .shared)
            masks.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: mask, bytesPerRow: w * 4)
            let jaw = (0...16).map { i -> CGPoint in
                let a = Double.pi * (1 - Double(i) / 16)
                return CGPoint(x: 0.5 + cos(a) * 0.22 / Double(aspect), y: 0.5 + sin(a) * 0.30)
            }
            let half = 0.22 / CGFloat(aspect)
            let face = FaceGeometry(rect: CGRect(x: 0.5 - half, y: 0.2, width: half * 2, height: 0.6),
                                    leftEye: CGPoint(x: 0.44, y: 0.45), rightEye: CGPoint(x: 0.56, y: 0.45),
                                    nose: CGPoint(x: 0.5, y: 0.55), mouth: CGPoint(x: 0.5, y: 0.65), chin: CGPoint(x: 0.5, y: 0.8),
                                    eyeRadius: 0.035, mouthSize: CGSize(width: 0.14 / CGFloat(aspect), height: 0.06), jaw: jaw, roll: 0)
            return RenderSource(texture: texture, fullSize: CGSize(width: w, height: h), isRaw: true, faces: [face], masks: masks)
        }

        func render(_ s: RenderSource, _ e: Edit, frame: Bool = false) async throws -> [SIMD4<Float>] {
            let out = try await r.render(s, edit: e, viewport: CGRect(x: 0, y: 0, width: 1, height: 1),
                                         size: CGSize(width: 1152, height: 768), showFrame: frame, histogram: false)
            return try await r.pixels(of: out.texture)
        }

        /// JPEG 不做任何编辑时必须原样输出
        func neutral(_ s: RenderSource) async throws {
            print("\n往返")
            let w = 256, h = 64
            var px = [Float](repeating: 1, count: w * h * 4)
            for i in 0..<(w * h) {
                let v = Float(i % w) / 255, y = Float(i / w) / 63
                let c = SIMD3<Float>(v, v * (1 - 0.3 * y), v * (1 - 0.5 * y)) // Rec.2020 内、P3 内
                (px[i * 4], px[i * 4 + 1], px[i * 4 + 2]) = (c.x * c.x, c.y * c.y, c.z * c.z)
            }
            let jpeg = RenderSource(texture: try makeTable(r.device, px, w, h), fullSize: CGSize(width: w, height: h), isRaw: false)
            let out = try await r.render(jpeg, edit: .neutral, viewport: CGRect(x: 0, y: 0, width: 1, height: 1), size: jpeg.fullSize, showFrame: false, histogram: true)
            let toP3 = simd_float3x3(rows: [SIMD3(1.34357825, -0.28217967, -0.06139858), SIMD3(-0.06529745, 1.07578792, -0.01049046), SIMD3(0.00282179, -0.01959849, 1.01677671)])
            let expected = (0..<(w * h)).map { i -> SIMD4<Float> in
                let c = toP3 * SIMD3(px[i * 4], px[i * 4 + 1], px[i * 4 + 2])
                return SIMD4(c.x, c.y, c.z, 1)
            }
            // 只比较色域内的像素
            let got = try await r.pixels(of: out.texture)
            let keep = expected.indices.filter { i in (0..<3).allSatisfy { expected[i][$0] >= 0 && expected[i][$0] <= 0.99 } }
            let d = Self.difference(keep.map { got[$0] }, keep.map { expected[$0] })
            check(d.max < 1.5, String(format: "未编辑 JPEG 往返, 最大 %.2f/255", d.max))
            let total = out.histogram?[768..<1024].reduce(0, +) ?? 0
            check(total == UInt32(w * h / 4), "直方图计数 \(total)")
        }

        func fields(_ s: RenderSource) async throws {
            print("\n编辑字段")
            var broken = Edit.neutral
            (broken.exposure, broken.contrast) = (.nan, 20)
            let saved = Edit(json: broken.json)
            check(saved.exposure == 0 && saved.contrast == 20, "混进 NaN 只损失该字段")
            let base = try await render(s, .neutral)
            check(base.allSatisfy { v in (0..<4).allSatisfy { v[$0].isFinite } }, "输出无 NaN/Inf")
            typealias P = Edit.CurvePoint
            let bend = [P(x: 0, y: 0), P(x: 0.5, y: 0.65), P(x: 1, y: 1)]
            var cases: [(String, (inout Edit) -> Void)] = [
                ("曝光", { $0.exposure = 0.5 }), ("对比度", { $0.contrast = 40 }), ("高光", { $0.highlights = -60 }), ("阴影", { $0.shadows = 60 }),
                ("白色", { $0.whites = 50 }), ("黑色", { $0.blacks = 60 }), ("色温", { $0.temp = 40 }), ("色调", { $0.tint = 40 }),
                ("自然饱和度", { $0.vibrance = 60 }), ("饱和度", { $0.saturation = 40 }), ("纹理", { $0.texture = 80 }), ("清晰度", { $0.clarity = 80 }),
                ("去朦胧", { $0.dehaze = 60 }), ("锐化", { $0.sharpen = 80 }), ("暗角", { $0.vignette = -60 }), ("柔光", { $0.glow = 60 }),
                ("曲线", { $0.curve = bend }), ("红曲线", { $0.curveR = bend }), ("绿曲线", { $0.curveG = bend }), ("蓝曲线", { $0.curveB = bend }),
                ("HSL 色相", { $0.hsl[5].h = 60 }), ("HSL 饱和", { $0.hsl[5].s = -60 }), ("HSL 明度", { $0.hsl[5].l = -60 }),
                ("阴影分级", { $0.gradeShadows = .init(hue: 200, amount: 60) }), ("中间调分级", { $0.gradeMidtones = .init(hue: 30, amount: 60) }),
                ("高光分级", { $0.gradeHighlights = .init(hue: 40, amount: 60) }), ("黑白", { $0.monochrome = true }),
                ("磨皮", { $0.beauty.smooth = 80 }), ("匀肤", { $0.beauty.even = 100; $0.beauty.smooth = 1 }), ("美白", { $0.beauty.whiten = 60 }),
                ("瘦脸", { $0.beauty.slim = 80 }), ("下颌", { $0.beauty.jaw = 80 }), ("下巴", { $0.beauty.chin = 80 }), ("大眼", { $0.beauty.eyes = 80 }),
                ("瘦鼻", { $0.beauty.nose = 80 }), ("亮眼", { $0.beauty.eyeBright = 80 }), ("白牙", { $0.beauty.teeth = 80 }),
                ("黑眼圈", { $0.beauty.darkCircles = 80 }), ("唇色", { $0.beauty.lips = 80 }),
                ("祛瑕", { $0.spots = [.init(x: 0.3, y: 0.6, radius: 0.02, sourceX: 0.7, sourceY: 0.4)] }),
                ("裁剪", { $0.crop.w = 0.5; $0.crop.h = 0.5 }), ("拉直", { $0.crop.angle = 5 }), ("翻转", { $0.crop.flipped = true }), ("旋转", { $0.crop.turns = 1 }),
            ]
            for tool in Edit.LiquifyStroke.Tool.allCases where tool != .restore {
                cases.append(("液化 \(tool)", { $0.strokes = [.init(tool: tool, radius: 0.08, strength: 1, points: [0.4, 0.5, 0.45, 0.5, 0.5, 0.52])] }))
            }
            for kind in Edit.LocalMask.Kind.allCases {
                cases.append(("局部 \(kind)", { $0.masks = [.init(kind: kind, exposure: 1)] }))
            }
            cases.append(("胶片", { $0.film = .init() }))
            for (name, change) in cases {
                var e = Edit.neutral
                change(&e)
                let d = Self.difference(try await render(s, e), base)
                check(d.max > 2 && d.mean.isFinite, String(format: "%@  最大 %.1f 平均 %.2f", name, d.max, d.mean))
            }

            // 只在胶片或磨皮打开后才有意义的参数, 与各自的基准比较
            var film = Edit.neutral
            film.film = .init()
            let filmBase = try await render(s, film)
            let looks: [(String, (inout Edit.FilmLook) -> Void)] = [
                ("胶片曝光", { $0.filmEV = 1 }), ("相纸曝光", { $0.printEV = 0.5 }), ("品红滤色", { $0.magenta = 20 }), ("黄滤色", { $0.yellow = 20 }),
                ("相纸反差", { $0.contrast = 1.4 }), ("偶联剂", { $0.couplers = 0 }), ("颗粒", { $0.grain = 0 }), ("光晕", { $0.halation = 4 }),
                ("画幅", { $0.format = 84 }), ("胶片强度", { $0.amount = 50 }), ("相纸", { $0.paper = "kodak_supra_endura" }),
                ("推冲", { $0.push = 1 }), ("减冲", { $0.push = -1 }), ("观片台", { $0.output = .lightbox }), ("扫描", { $0.output = .scan }),
                // 画幅取小, 让扫描仪的光学模糊大到会执行
                ("扫描仪", { $0.output = .scan; $0.scanner = FilmCatalog.scanners.last?.id ?? ""; $0.format = 3 }),
            ]
            for (name, change) in looks {
                var e = film
                change(&e.film!)
                let d = Self.difference(try await render(s, e), filmBase)
                check(d.max > 2, String(format: "%@  最大 %.1f 平均 %.2f", name, d.max, d.mean))
            }
            var scans: [[SIMD4<Float>]] = []
            for scanner in FilmCatalog.scanners {
                var e = film
                (e.film!.output, e.film!.scanner) = (.scan, scanner.id)
                scans.append(try await render(s, e))
            }
            for (scanner, image) in zip(FilmCatalog.scanners, scans).dropFirst() {
                let d = Self.difference(image, scans[0])
                check(d.max > 2, String(format: "扫描仪 %@ 与%@不同  最大 %.1f 平均 %.2f", scanner.name, FilmCatalog.scanners[0].name, d.max, d.mean))
            }
            // 滑块只重算受影响的步骤, 结果必须与清空缓存后从头计算逐位相同
            let other = try portrait(width: 768, height: 512)
            var stale: [String] = []
            for (name, change) in looks + [("曝光", { _ in })] {
                var e = film
                change(&e.film!)
                if name == "曝光" { e.exposure = 0.5 }
                _ = try await render(s, film)
                let reused = try await render(s, e)
                _ = try await render(other, e) // 另一张照片占用同一组中间纹理
                let back = try await render(s, e)
                r.trimCaches()
                if try await render(s, e) != reused || back != reused { stale.append(name) }
            }
            // 放大后拖动: 颗粒必须跟着照片走, 局部渲染与整幅的对应部分相同
            var grainy = film
            (grainy.film!.grain, grainy.film!.halation) = (3, 0)
            let full = try await render(s, grainy)
            let part = try await r.pixels(of: r.render(s, edit: grainy, viewport: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), size: CGSize(width: 576, height: 384), showFrame: false, histogram: false).texture)
            var (a, b): ([SIMD4<Float>], [SIMD4<Float>]) = ([], [])
            for y in 64..<320 { for x in 64..<512 { a.append(part[y * 576 + x]); b.append(full[(y + 192) * 1152 + x + 288]) } }
            let moved = Self.difference(a, b)
            check(moved.mean < 0.3, String(format: "放大后颗粒跟随照片  平均 %.3f", moved.mean))
            check(stale.isEmpty, "胶片中间结果复用与重新计算一致 \(stale.joined(separator: ", "))")

            film.film?.amount = 0
            let none = Self.difference(try await render(s, film), base)
            check(none.max <= 1.5, String(format: "胶片强度 0 等于原片  最大 %.1f", none.max))
            var smooth = Edit.neutral
            smooth.beauty.smooth = 80
            var bare = smooth
            bare.beauty.pores = 0
            let d = Self.difference(try await render(s, smooth), try await render(s, bare))
            check(d.max > 1, String(format: "纹理保留  最大 %.1f", d.max))

            var push = Edit.neutral
            push.strokes = [.init(tool: .push, radius: 0.08, strength: 1, points: [0.4, 0.5, 0.5, 0.5])]
            var undo = push
            undo.strokes.append(.init(tool: .restore, radius: 0.2, strength: 1, points: Array(repeating: [0.45, 0.5], count: 12).flatMap { $0 }))
            let pushed = Self.difference(try await render(s, push), base), restored = Self.difference(try await render(s, undo), base)
            check(restored.mean < pushed.mean * 0.5, String(format: "液化还原  %.3f → %.3f", pushed.mean, restored.mean))
        }

        /// 虚拟打光
        func lighting() async throws {
            print("\n虚拟打光")
            let s = try portrait(width: 1536, height: 1024)
            s.relief = try await ReliefBuilder.make(s, url: nil)
            let base = try await render(s, .neutral)
            var lit = Edit.neutral
            lit.lighting.lights = [.init()]
            let one = try await render(s, lit)
            check(one.allSatisfy { v in (0..<4).allSatisfy { v[$0].isFinite } }, "输出无 NaN/Inf")
            check(Self.difference(one, base).max > 10, String(format: "默认灯光可见  最大 %.1f", Self.difference(one, base).max))
            check(zip(one, base).allSatisfy { $0.x >= $1.x - 0.002 && $0.y >= $1.y - 0.002 }, "灯光只增亮, 投影不会比原片更暗")
            for (name, change) in [("关闭", { $0.isOn = false }), ("强度 0", { $0.intensity = 0 })] as [(String, (inout Edit.Light) -> Void)] {
                var e = lit
                change(&e.lighting.lights[0])
                check(try await render(s, e) == base, "\(name)的灯不改变画面")
            }
            let fields: [(String, (inout Edit) -> Void)] = [
                ("压暗原有光线", { $0.lighting.ambient = -40 }), ("立体感", { $0.lighting.relief = 0 }), ("平行光", { $0.lighting.lights[0].kind = .directional }),
                ("只照主体", { $0.lighting.lights[0].target = .subject }), ("只照背景", { $0.lighting.lights[0].target = .background }),
                ("位置", { $0.lighting.lights[0].x = 0.7 }), ("前后距离", { $0.lighting.lights[0].height = -60 }), ("强度", { $0.lighting.lights[0].intensity = 80 }),
                ("色温", { $0.lighting.lights[0].kelvin = 3000 }), ("柔和度", { $0.lighting.lights[0].softness = 0 }), ("照射范围", { $0.lighting.lights[0].range = 90 }),
                ("投影", { $0.lighting.lights[0].shadow = 0 }), ("第二盏灯", { $0.lighting.lights.append(.init(x: 0.8)) }),
            ]
            // 改动后与清空缓存重算逐位相同, 带胶片时同样如此
            var stale: [String] = []
            for (name, change) in fields {
                var e = lit
                change(&e)
                let d = Self.difference(try await render(s, e), one)
                check(d.max > 2, String(format: "%@  最大 %.1f 平均 %.2f", name, d.max, d.mean))
                var from = lit
                (from.film, e.film) = (.init(), .init())
                let before = try await render(s, from), reused = try await render(s, e)
                r.trimCaches()
                if try await render(s, e) != reused || reused == before { stale.append(name) }
            }
            check(stale.isEmpty, "调灯后胶片画面随之更新, 且与重新计算一致 \(stale.joined(separator: ", "))")
            // 版本号恰好相同时也不能沿用旧胶片
            r.trimCaches()
            var glow = Edit.neutral, a = lit
            (glow.glow, glow.film, a.film) = (60, .init(), .init())
            _ = try await render(s, a)
            let swapped = try await render(s, glow)
            r.trimCaches()
            check(try await render(s, glow) == swapped, "关灯同时开柔光: 胶片不沿用旧画面")

            var mono = lit
            mono.monochrome = true
            mono.lighting.lights[0].kelvin = 2500
            check(try await render(s, mono).allSatisfy { abs($0.x - $0.y) < 0.003 && abs($0.y - $0.z) < 0.003 }, "黑白画面里灯光没有颜色")

            // 放大查看与整幅同一处一致
            var pair = lit
            pair.lighting.lights.append(.init(kind: .directional, x: 0.95, y: 0.2, kelvin: 3200, shadow: 80))
            let whole = try await render(s, pair)
            let part = try await r.pixels(of: r.render(s, edit: pair, viewport: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), size: CGSize(width: 576, height: 384), showFrame: false, histogram: false).texture)
            let same = (0..<384).flatMap { y in (0..<576).map { whole[(y + 192) * 1152 + $0 + 288] } }
            let zoom = Self.difference(part, same)
            check(zoom.max < 1, String(format: "局部视口与整幅一致  最大 %.2f/255", zoom.max))
            var flip = pair
            flip.crop.flipped = true
            let mirrored = try await render(s, flip)
            let back = (0..<768).flatMap { y in (0..<1152).map { mirrored[y * 1152 + 1151 - $0] } }
            check(Self.difference(back, whole).max < 1.5, String(format: "翻转后光影跟随照片  最大 %.2f/255", Self.difference(back, whole).max))

            // 编辑的存取与同步
            check(Edit(json: pair.json) == pair, "灯光随编辑存取")
            check(Edit(json: "{\"exposure\":1}").lighting == .neutral, "旧编辑没有灯光字段时取默认值")
            var other = Edit.neutral
            other.crop.turns = 1
            let synced = other.applyingLook(of: pair)
            check(synced.lighting == pair.lighting && synced.crop == other.crop, "同步带上灯光, 保留各自裁剪")
            // 没有立体信息时按平面照亮, 不出错
            let flat = try portrait(width: 768, height: 512)
            let plain = try await render(flat, .neutral)
            check(Self.difference(try await render(flat, lit), plain).max > 10, "没有立体信息时仍可打光")
        }

        /// 分块导出与整幅渲染一致, 接缝不可见
        func tiles() async throws {
            print("\n分块导出")
            let s = try portrait(width: 3600, height: 2400)
            var e = Edit.neutral
            (e.clarity, e.shadows, e.vignette, e.sharpen) = (30, 40, -30, 30)
            e.beauty.smooth = 50
            e.film = .init()
            s.relief = try await ReliefBuilder.make(s, url: nil)
            e.lighting.ambient = -30
            e.lighting.lights = [.init(shadow: 90), .init(kind: .directional, x: 0.95, y: 0.2, kelvin: 3200, shadow: 80)]
            let image = try await r.renderFull(s, edit: e, longEdge: nil) { _ in }
            check(image.extent == CGRect(x: 0, y: 0, width: 3600, height: 2400), "尺寸 \(Int(image.extent.width))×\(Int(image.extent.height))")
            let whole = try await r.render(s, edit: e, viewport: CGRect(x: 0, y: 0, width: 1, height: 1), size: s.fullSize, showFrame: false, histogram: false)
            let expected = try await r.pixels(of: whole.texture)
            var got = [Float](repeating: 0, count: 3600 * 2400 * 4)
            r.ciContext.render(image, toBitmap: &got, rowBytes: 3600 * 16, bounds: image.extent, format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)
            let pixels = (0..<(3600 * 2400)).map { SIMD4(got[$0 * 4], got[$0 * 4 + 1], got[$0 * 4 + 2], 1) }
            let d = Self.difference(pixels, expected)
            check(d.mean < 0.3, String(format: "与整幅渲染相差 最大 %.1f 平均 %.3f (1/255)", d.max, d.mean))
        }

        func sharpness() async throws {
            print("\n清晰度")
            func edge(blur: CGFloat) -> CGImage? {
                let a = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512))
                let b = CIImage(color: .white).cropped(to: CGRect(x: 128, y: 128, width: 256, height: 256))
                let image = b.composited(over: a).clampedToExtent().applyingGaussianBlur(sigma: blur).cropped(to: a.extent)
                return r.ciContext.createCGImage(image, from: a.extent)
            }
            guard let sharp = edge(blur: 0.6), let soft = edge(blur: 4) else { return check(false, "无法生成测试图") }
            let all = [CGRect(x: 0, y: 0, width: 1, height: 1)]
            let a = await r.sharpness(of: sharp, regions: all)[0], b = await r.sharpness(of: soft, regions: all)[0]
            check(a > 0.7 && b < 0.3, String(format: "清晰 %.2f, 模糊 %.2f", a, b))
        }

        /// 从生成的图一路走到建议: 细节太少的不能当成失焦, 真正的糊片仍要查出来
        func scenes() async throws {
            print("\n细节太少与失焦")
            let w = 1600, h = 1067
            var seed: UInt32 = 11
            func random() -> Float {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return Float(seed >> 8) / 16_777_216
            }
            /// 近似高斯噪声, 标准差以 1/255 计
            func grain(_ s: Float) -> Float { s == 0 ? 0 : (random() + random() + random() + random() - 2) * 1.732 * s / 255 }
            func make(noise: Float = 0, _ f: (Float, Float) -> SIMD3<Float>) -> CGImage? {
                guard let c = ImageSupport.bitmap(w, h, ImageSupport.sRGB), let p = c.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
                for y in 0..<h {
                    for x in 0..<w {
                        let v = f(Float(x) / Float(w), Float(y) / Float(h)) + grain(noise), q = p + y * c.bytesPerRow + x * 4
                        for k in 0..<3 { q[k] = UInt8(min(max(v[k], 0), 1) * 255 + 0.5) }
                    }
                }
                return c.makeImage()
            }
            func blurred(_ i: CGImage?, _ sigma: CGFloat) -> CGImage? {
                guard let i else { return nil }
                let c = CIImage(cgImage: i)
                return r.ciContext.createCGImage(c.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: c.extent), from: c.extent)
            }
            func noisy(_ i: CGImage?, _ s: Float) -> CGImage? {
                guard let i, let c = ImageSupport.bitmap(w, h, ImageSupport.sRGB), let p = c.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
                c.draw(i, in: CGRect(x: 0, y: 0, width: w, height: h))
                for y in 0..<h {
                    for x in 0..<w {
                        let n = grain(s) * 255, q = p + y * c.bytesPerRow + x * 4
                        for k in 0..<3 { q[k] = UInt8(min(max(Float(q[k]) + n, 0), 255)) }
                    }
                }
                return c.makeImage()
            }
            let blocks = (0..<220).map { _ in (SIMD2(random(), random()), SIMD2(random(), random()) * 0.09 + 0.01, SIMD3(random(), random(), random())) }
            /// 大小不一的色块; contrast 为相对中灰的反差
            func texture(_ contrast: Float) -> CGImage? {
                make { x, y in
                    let b = blocks.last { abs(x - $0.0.x) < $0.1.x && abs(y - $0.0.y) < $0.1.y }?.2 ?? SIMD3(repeating: 0.5)
                    return 0.5 + (b - 0.5) * contrast
                }
            }
            func ridge(_ x: Float, _ y: Float, _ base: Float, _ soft: Float) -> Float { 1 / (1 + exp(-(y - base - 0.05 * sin(x * 9 + base * 20)) / soft)) }
            let sharp = texture(0.9), faint = texture(0.25)
            enum Want { case unknown, blur, clear, any }
            let cases: [(String, CGImage?, Want)] = [
                ("纯色", make { _, _ in SIMD3(0.35, 0.55, 0.85) }, .unknown),
                ("晴空渐变", make { _, y in SIMD3(0.25, 0.45, 0.8) + y * 0.35 }, .unknown),
                ("晴空渐变加噪点", make(noise: 2) { _, y in SIMD3(0.25, 0.45, 0.8) + y * 0.35 }, .unknown),
                ("雾", make(noise: 1.5) { x, y in SIMD3(repeating: 0.78 - 0.06 * ridge(x, y, 0.45, 0.02) - 0.08 * ridge(x, y, 0.7, 0.015)) }, .unknown),
                ("柔和的云", make { x, y in SIMD3(0.45, 0.6, 0.85) + 0.25 * (0.5 + 0.5 * sin(x * 14 + 3 * sin(y * 7)) * cos(y * 11)) }, .any),
                ("夜空小月亮", make { x, y in SIMD3(repeating: hypot((x - 0.5) * 1.5, y - 0.4) < 0.008 ? 0.95 : 0.03) }, .any),
                ("清晰", sharp, .clear),
                ("清晰但反差低", faint, .clear),
                ("清晰但反差很低 0.15", texture(0.15), .clear),
                ("清晰但反差很低 0.10", texture(0.10), .clear),
                ("清晰但反差很低 0.06", texture(0.06), .clear),
                ("雾中清晰的山脊", make(noise: 1.5) { x, y in SIMD3(repeating: 0.78 - 0.07 * ridge(x, y, 0.45, 0.0005) - 0.07 * ridge(x, y, 0.7, 0.0005)) }, .clear),
                ("晴空里失焦的小物", blurred(make { x, y in hypot((x - 0.5) * 1.5, y - 0.4) < 0.02 ? SIMD3(repeating: 0.1) : SIMD3(0.35, 0.55, 0.85) }, 10), .any),
                ("模糊 σ4", blurred(sharp, 4), .blur),
                ("模糊 σ10", blurred(sharp, 10), .blur),
                ("模糊 σ25", blurred(sharp, 25), .blur),
                ("模糊 σ60", blurred(sharp, 60), .any),
                ("低反差模糊 σ4", blurred(faint, 4), .blur),
                ("低反差模糊 σ10", blurred(faint, 10), .any),
                ("低反差模糊 σ25", blurred(faint, 25), .any),
                ("模糊 σ10 加噪点 2", noisy(blurred(sharp, 10), 2), .any),
                ("模糊 σ10 加噪点 8", noisy(blurred(sharp, 10), 8), .any),
            ]
            let dir = URL.temporaryDirectory.appending(path: "df-scenes-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let c = try Catalog(url: dir.appending(path: "Library.db"))
            // 间隔一小时, 各自单独评判, 不归为连拍
            _ = try await c.importItems(cases.indices.map { ["path": "/x/\($0).jpg", "name": "\($0).jpg", "taken": Double($0) * 3600] })
            var aesthetic: [Double] = []
            for (i, k) in cases.enumerated() {
                guard let image = k.1 else { return check(false, "无法生成测试图") }
                var a = await PhotoAnalyzer.analyze(image, id: Int64(i + 1))
                var m = a["metrics"] as? [String: Any] ?? [:]
                aesthetic.append(m["aesthetic"] as? Double ?? 0)
                // 只考察清晰度: 系统模型对合成图的判断不作数, 美学分取最低
                (m["aesthetic"], m["utility"], m["smudge"]) = (-1.0, false, 0.0)
                (a["metrics"], a["faces"]) = (m, [])
                try await c.saveAnalysis(a)
            }
            for strictness in [0.5, 1] as [Float] {
                try await c.judge(strictness: strictness)
                for cell in try await c.cells(AssetFilter()).sorted(by: { $0.id < $1.id }) {
                    let k = cases[Int(cell.id) - 1], blur = cell.issues.contains(.blur)
                    let text = String(format: "%@  评分 %.2f 模糊 %@ 建议 %d (严格度 %.1f, 美学原值 %.2f)", k.0, cell.score, blur ? "是" : "否", Int(cell.suggestion.rawValue), strictness, aesthetic[Int(cell.id) - 1])
                    switch k.2 {
                    case .unknown: check(!blur && cell.suggestion != .reject, text)
                    case .blur: check(blur && cell.suggestion == .reject, text)
                    case .clear: check(!blur, text)
                    case .any: print("    \(text)")
                    }
                }
            }
        }

        /// 主题在库里是英文标识符, 中英文都要能搜到
        func search() async throws {
            print("\n搜索主题")
            let dir = URL.temporaryDirectory.appending(path: "df-search-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let c = try Catalog(url: dir.appending(path: "Library.db"))
            _ = try await c.importItems([
                ["path": "/x/1.jpg", "name": "DSC_1.jpg", "camera": "ILCE-7M4"], ["path": "/x/2.jpg", "name": "DSC_2.jpg", "camera": "ILCE-7M4"],
                ["path": "/x/3.jpg", "name": "海边.jpg", "camera": "X100VI"],
            ])
            for (id, tags) in [(1, ["blue_sky", "mountain"]), (2, ["sunset_sunrise", "ocean"]), (3, ["people"])] {
                try await c.saveAnalysis(["id": id, "metrics": [:] as [String: Any], "faces": [] as [Any], "tags": tags.map { [$0, 0.9] as [Any] }, "print": ""])
            }
            for (text, want) in [("蓝天", [1]), ("日落", [2]), ("天", [1]), ("山 蓝", [1]), ("山　7m4", [1]), ("蓝天 日落", []), ("海", [2, 3]), ("海 X100", [3]), ("人物", [3]),
                                 ("sky", [1]), ("BLUE", [1]), ("sunset", [2]), ("dsc_1", [1]), ("%", []), ("_", [1, 2]), ("蓝%", []), ("火箭", [])] as [(String, [Int64])] {
                var f = AssetFilter()
                f.text = text
                let got = try await c.cells(f).map(\.id).sorted()
                check(got == want, "「\(text)」 → \(got)")
            }
        }

        /// 人脸模型的提示, 以及人物操作的撤销与重做
        func people() async throws {
            print("\n人物")
            let fm = FileManager.default, dir = URL.temporaryDirectory.appending(path: "df-people-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: dir) }
            func fill(_ c: Catalog) async throws -> [Int64] {
                _ = try await c.importItems((1...2).map { ["path": "/people-test/\($0).jpg", "name": "\($0).jpg"] })
                let ids = try await c.cells(AssetFilter()).map(\.id).sorted()
                for (i, id) in ids.enumerated() {
                    let face: [String: Any] = ["rect": [0.1, 0.1, 0.2, 0.2], "quality": 0.9, "embedding": [Float(1 - i), Float(i)].base64]
                    try await c.saveAnalysis(["id": id, "metrics": [String: Any](), "faces": [face], "tags": [Any](), "print": ""])
                    try await c.assignFaces([try await c.detail(id)!.faces[0].id], name: i == 0 ? "甲" : "乙")
                }
                return ids
            }
            // 系统的人脸模型曾把所有点放在脸外同一处, 不能当成闭眼
            let box = CGRect(x: 100, y: 100, width: 100, height: 100)
            func eye(_ x: Double, _ w: Double) -> [CGPoint] { [0, 0.3, 0.7, 1, 0.7, 0.3].enumerated().map { CGPoint(x: x + $1 * w, y: 140 + ($0 > 3 ? 5.0 : 0)) } }
            let stuck = [CGPoint](repeating: CGPoint(x: -850, y: 900), count: 6), inside = [CGPoint](repeating: CGPoint(x: 150, y: 150), count: 6)
            check(FaceAnalyzer.plausible([eye(115, 20), eye(165, 20)], in: box) && FaceAnalyzer.plausible([eye(115, 20), eye(180, 2)], in: box), "正常与侧脸的眼睛位置可信")
            check(!FaceAnalyzer.plausible([stuck, stuck], in: box) && !FaceAnalyzer.plausible([inside, inside], in: box) && !FaceAnalyzer.plausible([eye(-900, 20), eye(-850, 20)], in: box) && !FaceAnalyzer.plausible([[], []], in: box),
                  "重合、落在脸外或缺失的眼睛位置不采用")
            // 载入失败的模型: 有提示, 且新分析的脸会记成需要重新分析
            let bad = dir.appending(path: "FaceEmbedding.mlmodelc")
            try fm.createDirectory(at: bad, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: bad.appending(path: "coremldata.bin"))
            let c = try Catalog(url: dir.appending(path: "Library.db"))
            _ = try await fill(c)
            let broken = FaceEmbedder(directory: dir), system = FaceEmbedder(directory: dir.appending(path: "none"))
            let (text, mark) = (await broken.notice(c), await broken.effectiveModel)
            check(text?.contains("无法载入") == true && mark == -1, "模型载入失败会提示")
            check(broken.modelID == FaceEmbedder(directory: dir).modelID && broken.modelID > 0, "同一模型的编号不变")
            try Data("y".utf8).write(to: bad.appending(path: "coremldata.bin"))
            let changed = FaceEmbedder(directory: dir).modelID, stale = try await c.staleFaces(model: changed), quiet = await system.notice(c)
            check(changed != broken.modelID && stale == 2 && quiet == nil, "换过模型: \(stale) 张需要重新分析")

            // 撤销走界面用的同一套; 只在单独指定的空图库里进行, 不碰用户的图库
            guard ProcessInfo.processInfo.environment["DEVELOPFILM_HOME"] != nil, try await Catalog.shared.counts().all == 0 else { return print("  跳过人物撤销: 需要用 DEVELOPFILM_HOME 指定空图库") }
            let ids = try await fill(.shared)
            func names() async -> [String?] {
                try? await Task.sleep(for: .milliseconds(300))
                var r: [String?] = []
                for id in ids { r.append(try? await Catalog.shared.detail(id)?.faces.first?.name) }
                return r
            }
            let a = try await Catalog.shared.detail(ids[0])!.faces[0].person!, b = try await Catalog.shared.detail(ids[1])!.faces[0].person!
            await MainActor.run { LibraryStore.shared.changePeople("合并人物") { try await Catalog.shared.mergePerson(a, into: b) } }
            var seen = [await names()]
            await MainActor.run { LibraryStore.shared.changePeople("重命名人物") { try await Catalog.shared.renamePerson(b, to: "丙") } }
            seen.append(await names())
            // 连按两次撤销, 再连按两次重做
            await MainActor.run { LibraryStore.shared.undoManager.undo(); LibraryStore.shared.undoManager.undo() }
            seen.append(await names())
            await MainActor.run { LibraryStore.shared.undoManager.redo(); LibraryStore.shared.undoManager.redo() }
            seen.append(await names())
            check(seen == [["乙", "乙"], ["丙", "丙"], ["甲", "乙"], ["丙", "丙"]], "合并与改名可连续撤销、重做")
            try await Catalog.shared.remove(ids, moveFilesToTrash: false)
        }

        /// 图库文件层面的处理, 全部在临时目录里进行
        func library() async throws {
            print("\n图库与文件")
            let fm = FileManager.default, dir = URL.temporaryDirectory.appending(path: "df-selftest-\(UUID().uuidString)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }

            // 数据库中间某一页写坏: 打开时不会报错, 必须主动查出来
            let db = dir.appending(path: "Library.db")
            func damage() async throws {
                try await Task.sleep(for: .milliseconds(300)) // 变更通知会短暂持有图库, 等它关闭
                for tail in ["-wal", "-shm"] { try? fm.removeItem(atPath: db.path + tail) }
                var d = try Data(contentsOf: db)
                let page = d.count / 4096 / 2
                d.replaceSubrange(page * 4096..<(page + 1) * 4096, with: Data(repeating: 0x5a, count: 4096))
                try d.write(to: db)
            }
            do {
                let (c, note) = try LibraryBackup.open(in: dir, cache: dir.appending(path: "cache"))
                _ = try await c.importItems((0..<3000).map { ["path": "/x/\($0).jpg", "name": "\($0).jpg"] })
                try await c.compact()
                check(note == nil, "完好的图库不误报")
            }
            try await damage()
            do {
                let (c, note) = try LibraryBackup.open(in: dir, cache: dir.appending(path: "cache"))
                let works = (try? await c.detail(1)) != nil
                check(note?.contains("没有完好的备份") == true && works, "部分损坏且无备份: 保住能读的内容并提示, 不换成空图库")
            }
            try await Task.sleep(for: .milliseconds(300))
            for tail in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: db.path + tail) }
            do {
                let (c, _) = try LibraryBackup.open(in: dir, cache: dir.appending(path: "cache"))
                _ = try await c.importItems((0..<3000).map { ["path": "/x/\($0).jpg", "name": "\($0).jpg"] })
                try await c.compact()
                try await LibraryBackup.make(c, in: dir)
                // 更新的一份备份是坏的, 应跳过它
                try Data(repeating: 0x5a, count: 8192).write(to: LibraryBackup.folder(in: dir).appending(path: "Library-29990101-000000.db"))
            }
            try await damage()
            do {
                let (c, note) = try LibraryBackup.open(in: dir, cache: dir.appending(path: "cache"))
                let n = try await c.counts().all
                check(n == 3000 && note?.contains("已自动恢复") == true, "中间页损坏: 恢复到完好的备份, \(n) 张")
            }

            try await PickSelfTest.run(in: dir) { check($0, $1) }

            // 找回照片
            func lost(_ id: Int64, _ path: String, mtime: Double = 100, taken: Double = 100) -> Catalog.Located {
                Catalog.Located(id: id, path: path, name: "A.ARW", size: 9, mtime: mtime, taken: taken)
            }
            func at(_ path: String, mtime: Double = 100, taken: Double? = 100) -> Catalog.Candidate { .init(path: path, mtime: mtime, taken: taken) }
            func pair(_ m: [Catalog.Located], _ c: [Catalog.Candidate]) -> ([Int64: String], Int) {
                let r = Catalog.match(m, ["9/a.arw": c])
                return (Dictionary(uniqueKeysWithValues: r.moves), r.unsure)
            }
            check(pair([lost(1, "/old/d1/A.ARW"), lost(2, "/old/d2/A.ARW")], [at("/new/d2/A.ARW"), at("/new/d1/A.ARW")]) == ([1: "/new/d1/A.ARW", 2: "/new/d2/A.ARW"], 0), "同名同大小: 按文件夹各归各位")
            check(pair([lost(1, "/old/d1/A.ARW")], [at("/n/x/A.ARW", mtime: 5, taken: 5), at("/n/y/A.ARW")]) == ([1: "/n/y/A.ARW"], 0), "同名同大小: 按拍摄时间区分")
            check(pair([lost(1, "/old/d1/A.ARW")], [at("/n/x/A.ARW", mtime: 5, taken: 5)]) == ([:], 1), "拍摄时间不符的不认领")
            check(pair([lost(1, "/old/d1/A.ARW")], [at("/n/x/A.ARW"), at("/n/y/A.ARW")]) == ([:], 1), "分不出时不猜")
            check(pair([lost(1, "/old/d1/A.ARW")], [at("/n/x/A.ARW", mtime: 5, taken: nil)]) == ([1: "/n/x/A.ARW"], 0), "唯一且无拍摄时间的照片仍可找回")

            // 复制导入: 同名的一对必须用同一编号, 不同相机的同名照片不能凑成一对
            do {
                let day = Date(timeIntervalSince1970: 1_700_000_000), root = dir.appending(path: "copied")
                func shot(_ folder: String, _ name: String, _ camera: String?, _ time: String?) throws -> URL {
                    let u = dir.appending(path: "\(folder)/\(name)")
                    try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard let im = ImageSupport.bitmap(8, 8, ImageSupport.sRGB)?.makeImage(), let to = CGImageDestinationCreateWithURL(u as CFURL, "public.jpeg" as CFString, 1, nil) else { throw CatalogError(message: "无法生成测试图") }
                    var p: [CFString: Any] = [kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCHeadline: folder + name]] // 内容各不相同
                    if let camera { p[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFModel: camera] }
                    if let time { p[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: time] }
                    CGImageDestinationAddImage(to, im, p as CFDictionary)
                    CGImageDestinationFinalize(to)
                    return u
                }
                func names(_ u: [URL]) throws -> [String] { try Importer.place(u, date: day, in: root).map { try $0.get().lastPathComponent } }
                let t = "2023:11:14 10:00:00"
                let a = try shot("A", "DSC_0001.JPG", "CamA", t)
                let b = [try shot("B", "DSC_0001.NEF", "CamB", t), try shot("B", "DSC_0001.JPG", "CamB", t)]
                check(try names([a]) == ["DSC_0001.JPG"] && names(b) == ["DSC_0001-1.NEF", "DSC_0001-1.JPG"], "复制导入: 另一台相机的同名 RAW+JPEG 整组换编号")
                check(try names(b) == ["DSC_0001-1.NEF", "DSC_0001-1.JPG"] && names([a]) == ["DSC_0001.JPG"], "复制导入: 重复导入同一张卡不产生副本")
                let c = try shot("C", "DSC_0001.NEF", "CamC", t)
                check(try names([c]) == ["DSC_0001-2.NEF"], "复制导入: 单独一张 RAW 不与别人的 JPEG 凑对")
                let (d1, d2) = (try shot("D", "IMG_9.JPG", "CamD", t), try shot("D", "IMG_9.CR3", "CamD", t))
                check(try names([d1]) == ["IMG_9.JPG"] && names([d2]) == ["IMG_9.CR3"], "复制导入: 同一次拍摄分两次导入仍是一对")
                let (e1, e2) = (try shot("E", "X.JPG", nil, nil), try shot("F", "X.DNG", nil, nil))
                check(try names([e1]) == ["X.JPG"] && names([e2]) == ["X-1.DNG"], "复制导入: 无法确认时分开放")
                // 多个文件夹同时导入
                let many = try (0..<12).map { k in [try shot("M\(k)", "P.CR3", "Cam\(k)", t), try shot("M\(k)", "P.JPG", "Cam\(k)", t)] }
                let got = try await withThrowingTaskGroup(of: [String].self) { g in
                    for m in many { g.addTask { try Importer.place(m, date: day, in: root).map { try $0.get().deletingPathExtension().lastPathComponent } } }
                    return try await g.reduce(into: [[String]]()) { $0.append($1) }
                }
                check(got.allSatisfy { $0[0] == $0[1] } && Set(got.map { $0[0] }).count == 12, "复制导入: 12 个文件夹的同名照片并行复制, 各成一对")
            }

            // 关闭「保留拍摄地点」
            let photo = dir.appending(path: "place.jpg")
            guard let bitmap = ImageSupport.bitmap(8, 8, ImageSupport.sRGB)?.makeImage(), let to = CGImageDestinationCreateWithURL(photo as CFURL, "public.jpeg" as CFString, 1, nil) else { return check(false, "无法生成测试图") }
            CGImageDestinationAddImage(to, bitmap, [kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCity: "某市", kCGImagePropertyIPTCSubLocation: "某街", kCGImagePropertyIPTCCountryPrimaryLocationName: "某国", kCGImagePropertyIPTCHeadline: "标题"],
                                                     kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N"]] as CFDictionary)
            CGImageDestinationFinalize(to)
            func text(_ keep: Bool) -> String {
                var o = ExportOptions()
                o.keepLocation = keep
                return "\(Exporter.metadata(photo, o))"
            }
            func has(_ s: String, _ keys: [CFString]) -> [Bool] { keys.map { s.contains($0 as String) } }
            let keys = [kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCCountryPrimaryLocationName, kCGImagePropertyGPSDictionary]
            check(has(text(false), keys) == [false, false, false, false] && has(text(false), [kCGImagePropertyIPTCHeadline]) == [true], "不保留地点: 城市、街道、国家与 GPS 都去掉, 标题保留")
            check(has(text(true), keys) == [true, true, true, true], "保留地点时原样写出")
        }

        /// 备份与恢复: 在每一步模拟断电, 再重新打开。全部在临时目录里进行
        func recovery() async throws {
            print("\n图库备份与恢复")
            let fm = FileManager.default, root = URL.temporaryDirectory.appending(path: "df-recovery-\(UUID().uuidString)")
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            defer { LibraryBackup.onStep = nil; try? fm.removeItem(at: root) }
            var serial = 0
            func fresh() -> URL { serial += 1; return root.appending(path: "\(serial)", directoryHint: .isDirectory) }
            func items(_ r: Range<Int>) -> [[String: Any]] { r.map { ["path": "/x/\($0).jpg", "name": "\($0).jpg"] } }
            func names(_ d: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).sorted() }
            func db(_ d: URL) -> URL { d.appending(path: "Library.db") }
            func count(_ u: URL) async -> Int { (try? await Catalog(url: u).counts().all) ?? -1 }

            // 样板: 备份里 10 张, 当前图库 20 张, 且后 10 张还在日志里 (上次没有正常退出)
            let live = fresh(), base = fresh()
            try fm.createDirectory(at: live, withIntermediateDirectories: true)
            do {
                let (c, _) = try LibraryBackup.open(in: live, cache: live.appending(path: "cache"))
                _ = try await c.importItems(items(0..<10))
                try await LibraryBackup.make(c, in: live)
                try await c.compact()
                _ = try await c.importItems(items(10..<20))
                try fm.copyItem(at: live, to: base)
                try fm.removeItem(atPath: db(base).path + "-shm")
            }
            let backup = LibraryBackup.list(in: base)[0]
            func sample(_ change: (URL) throws -> Void) throws -> URL { let d = fresh(); try fm.copyItem(at: base, to: d); try change(d); return d }
            func ruin(_ d: URL) throws {
                try fm.removeItem(atPath: db(d).path + "-wal")
                try Data(repeating: 0x5a, count: 9000).write(to: db(d))
            }

            /// 正常走一遍, 并把每一步之后的磁盘状态存下来
            func run(_ d: URL) throws -> (states: [URL], note: String?) {
                var states: [URL] = []
                LibraryBackup.onStep = { let s = fresh(); try? fm.copyItem(at: d, to: s); states.append(s) }
                defer { LibraryBackup.onStep = nil }
                let note = try LibraryBackup.open(in: d, cache: d.appending(path: "cache")).note
                return (states, note)
            }
            /// 从任何一步断电的状态重新打开 (恢复途中再断一次也算), 结果都必须正确
            func survives(_ title: String, _ start: URL, _ ok: (URL, String?) async throws -> Bool) async throws {
                func walk(_ d: URL, depth: Int) async throws -> (Int, [String]) {
                    let copy = fresh()
                    try fm.copyItem(at: d, to: copy)
                    let r = try run(copy)
                    var bad: [String] = [], n = 1
                    if try await !ok(copy, r.note) { bad.append("\(names(d)) → \(names(copy)) \(r.note ?? "无提示")") }
                    let rest = names(copy).filter { $0.hasPrefix("restor") || $0.hasPrefix("Library-checking") }
                    if !rest.isEmpty { bad.append("残留 \(rest)") }
                    // 用户接着改动、再次打开: 不会又被恢复一次
                    let before = await count(db(copy))
                    do { _ = try await Catalog(url: db(copy)).importItems(items(9000..<9001)) }
                    let again = try LibraryBackup.open(in: copy, cache: copy.appending(path: "cache"))
                    let after = try await again.catalog.counts().all
                    if after != before + 1 || again.note != nil { bad.append("再次打开后 \(before) → \(after), \(again.note ?? "")") }
                    if depth > 0 { for s in r.states { let x = try await walk(s, depth: depth - 1); n += x.0; bad += x.1 } }
                    return (n, bad)
                }
                let (n, bad) = try await walk(start, depth: 2)
                check(bad.isEmpty && n > 10, "\(title): \(n) 种中断状态都正确" + (bad.first.map { ", 失败 \(bad.count) 处, 如 \($0)" } ?? ""))
            }
            /// 原图库连同日志都另存了
            func keptAll(_ d: URL, _ why: String) async -> Bool {
                for n in names(d) where n.hasPrefix("Library-\(why)") && n.hasSuffix(".db") { if await count(d.appending(path: n)) == 20 { return true } }
                return false
            }
            let wanted = try sample { try LibraryBackup.scheduleRestore($0.appending(path: "Backups/" + backup.lastPathComponent), in: $0) }
            try await survives("恢复到所选备份", wanted) { d, note in
                // 收尾只差删记号时中断, 会再提示一次; 完全做完后没有提示也对
                let n = await count(db(d)), kept = await keptAll(d, "恢复前")
                return n == 10 && kept
            }
            let ruined = try sample(ruin), bytes = try Data(contentsOf: db(ruined))
            try await survives("损坏后自动恢复", ruined) { d, _ in
                let n = await count(db(d))
                return n == 10 && names(d).contains { $0.hasPrefix("Library-损坏") && (try? Data(contentsOf: d.appending(path: $0))) == bytes }
            }
            try await survives("图库文件不见了", try sample { try fm.removeItem(at: db($0)) }) { d, _ in await count(db(d)) == 10 }

            // 没有备份, 只有一部分能读
            let partial = fresh()
            try fm.createDirectory(at: partial, withIntermediateDirectories: true)
            do {
                let c = try Catalog(url: partial.appending(path: "full.db"))
                _ = try await c.importItems(items(0..<3000))
                try await c.saveEdit({ var e = Edit(); e.exposure = 1; return e }(), for: (1...3000).map { Int64($0) })
                try await c.backup(to: db(partial))
            }
            var d = try Data(contentsOf: db(partial)), spoiled = 0
            for p in stride(from: 4096, to: d.count, by: 4096) where d[p] == 0x0d && p / 4096 % 7 == 0 { d.replaceSubrange(p..<p + 4096, with: Data(repeating: 0x5a, count: 4096)); spoiled += 1 }
            try d.write(to: db(partial))
            for n in names(partial) where n.hasPrefix("full") { try fm.removeItem(at: partial.appending(path: n)) }
            try await survives("部分损坏且无备份 (\(spoiled) 页)", partial) { x, _ in
                let c = try Catalog(url: db(x)), n = try await c.counts()
                return n.all == 3000 && n.edited > 2000 && n.edited < 3000 && names(x).contains { $0.hasPrefix("Library-损坏") && (try? Data(contentsOf: x.appending(path: $0)))?.dropFirst(4096).elementsEqual(d.dropFirst(4096)) == true }
            }
            let told = try run(partial).note ?? ""
            check(told.contains("编辑、评分与标记没能读出") && told.contains("保留为"), "抢救后说明: \(told)")

            // 各种异常的起始状态
            func opened(_ title: String, _ change: (URL) throws -> Void, _ ok: (Int, String?, URL) async throws -> Bool) async throws {
                let d = try sample(change)
                defer { for b in LibraryBackup.list(in: d) { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: b.path) } }
                do {
                    let (c, note) = try LibraryBackup.open(in: d, cache: d.appending(path: "cache"))
                    let n = try await c.counts().all
                    check(try await ok(n, note, d), "\(title): \(n) 张, \(note ?? "无提示")")
                } catch { check(try await ok(-1, error.localizedDescription, d), "\(title): \(error.localizedDescription)") }
            }
            func lock(_ d: URL) throws { try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: LibraryBackup.list(in: d)[0].path) }
            func intact(_ d: URL) -> Bool { !names(d).contains { $0.hasPrefix("Library-") || $0.hasPrefix("restor") } }
            try await opened("正常打开", { _ in }) { n, note, _ in n == 20 && note == nil }
            try await opened("旧版本留下的备份", { try ruin($0)
                let old = LibraryBackup.list(in: $0)[0].path
                let p = Process(); (p.executableURL, p.arguments) = (URL(fileURLWithPath: "/usr/bin/sqlite3"), [old, "DROP INDEX i_stem; ALTER TABLE assets DROP COLUMN stem; ALTER TABLE faces DROP COLUMN fixed; ALTER TABLE people DROP COLUMN pinned; PRAGMA user_version=1;"])
                try p.run(); p.waitUntilExit()
                if p.terminationStatus != 0 { throw CatalogError(message: "无法准备旧版备份") }
            }) { n, note, _ in n == 10 && note?.contains("已自动恢复") == true }
            try await opened("空文件", { try fm.removeItem(atPath: db($0).path + "-wal"); try Data().write(to: db($0)) }) { n, note, _ in n == 10 && note?.contains("空文件") == true }
            try await opened("只剩日志", { try fm.removeItem(at: db($0)) }) { n, note, d in n == 10 && note != nil && names(d).contains { $0.hasPrefix("Library-损坏") && $0.hasSuffix("-wal") } }
            try await opened("图库损坏而备份暂时读不到", { try ruin($0); try lock($0) }) { n, note, d in n == -1 && note?.contains("没有改动任何文件") == true && intact(d) }
            try await opened("所选备份暂时读不到", { try LibraryBackup.scheduleRestore(LibraryBackup.list(in: $0)[0], in: $0); try lock($0) }) { n, note, d in n == 20 && note?.contains("没有恢复") == true && note?.contains("已损坏") == false && intact(d) }
            try await opened("所选备份已不在", { try LibraryBackup.scheduleRestore(backup.deletingLastPathComponent().appending(path: "Library-20200101-000000.db"), in: $0) }) { n, note, d in n == 20 && note?.contains("没有恢复") == true && intact(d) }
            try await opened("所在磁盘没接", { try fm.removeItem(at: db($0)); try fm.createSymbolicLink(atPath: db($0).path, withDestinationPath: "/Volumes/没接的磁盘/Library.db") }) { n, note, d in n == -1 && note?.contains("接好磁盘") == true && intact(d) }
            try await opened("跳过空的备份", { try ruin($0); _ = try Catalog(url: LibraryBackup.folder(in: $0).appending(path: "Library-20991231-000000.db")) }) { n, _, _ in n == 10 }
            try await opened("跳过坏的备份", { try ruin($0); try Data(repeating: 0x5a, count: 9000).write(to: LibraryBackup.folder(in: $0).appending(path: "Library-20991231-000000.db")) }) { n, _, _ in n == 10 }
            check(!["磁盘空间不足 (database or disk is full)", "图库正被另一个程序使用 (database is locked)", "数据库错误: malformed JSON", "unable to open database file: /malformed/not a database"].contains(where: LibraryBackup.isDamage), "暂时性错误不当成损坏")

            // 备份的保留与到期
            let format = DateFormatter(); (format.locale, format.dateFormat) = (Locale(identifier: "en_US_POSIX"), "yyyyMMdd-HHmmss")
            let now = format.date(from: "20260630-200000")!
            func b(_ t: Date, _ size: Int = 100) -> (url: URL, size: Int) { (URL(fileURLWithPath: "/b/Library-\(format.string(from: t)).db"), size) }
            var all: [(url: URL, size: Int)] = [], most = 0
            for day in 0..<60 { // 每天自动一份, 按真实顺序逐日清理
                let t = now.addingTimeInterval(Double(day - 59) * 86400)
                all.append(b(t))
                let drop = Set(LibraryBackup.surplus(all, now: t)); all.removeAll { drop.contains($0.url) }
                most = max(most, all.count)
            }
            func ages(_ l: [(url: URL, size: Int)]) -> [Int] { l.compactMap { LibraryBackup.date(of: $0.url).map { Int(now.timeIntervalSince($0) / 86400 + 0.5) } }.sorted() }
            check(Array(ages(all).prefix(4)) == [0, 1, 2, 3] && ages(all).last! >= 14 && most <= 8, "60 天后留下 \(ages(all)) 天前的备份, 最多 \(most) 份")
            let oldest = ages(all)
            for i in 1...6 { all.append(b(now.addingTimeInterval(Double(i) * 60))); let drop = Set(LibraryBackup.surplus(all, now: now.addingTimeInterval(Double(i) * 60))); all.removeAll { drop.contains($0.url) } }
            check(Set(oldest).isSubset(of: Set(ages(all))), "一天内再手动备份 6 次, 旧的一份不少: \(ages(all))")
            let shrunk = [b(now.addingTimeInterval(-90 * 86400), 9000)] + (0..<40).map { b(now.addingTimeInterval(Double(-$0) * 86400), 100) }
            check(!LibraryBackup.surplus(shrunk, now: now).contains(shrunk[0].url), "图库突然变小时留住原来最大的一份")
            let mine = (0..<9).map { (url: URL(fileURLWithPath: "/b/我的\($0).db"), size: 1) } + [(url: URL(fileURLWithPath: "/b/我的-20200101-000000.db"), size: 1)]
            check(LibraryBackup.surplus(mine + all, now: now).allSatisfy { !$0.lastPathComponent.hasPrefix("我的") }, "不清理用户自己放进来的文件")
            let due = fresh(), folder = LibraryBackup.folder(in: due)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            func put(_ n: String) throws { try Data([1]).write(to: folder.appending(path: n)) }
            try put("Library-20990101-000000.db")
            let future = LibraryBackup.isDue(in: due, now: now)
            try put("我的.db"); try put("Library-20260630-190000.db")
            check(future && !LibraryBackup.isDue(in: due, now: now) && LibraryBackup.isDue(in: due, now: now.addingTimeInterval(86400)), "到期判断不受将来日期或其他文件影响")
            // 中途退出留下的半份备份
            let half = LibraryBackup.folder(in: live).appending(path: "Library-20260101-000000.db.part"), busy = LibraryBackup.folder(in: live).appending(path: "Library-20260102-000000.db.part")
            for u in [half, busy] { try Data([1]).write(to: u) }
            try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-2 * 86400)], ofItemAtPath: half.path)
            do { try await LibraryBackup.make(Catalog(url: db(live)), in: live) }
            check(!fm.fileExists(atPath: half.path) && fm.fileExists(atPath: busy.path), "清理残留的半份备份, 不碰正在写的")
        }

        /// 边长超过 GPU 纹理上限的全景图
        func huge() async throws {
            print("\n超大图片")
            let (w, h) = (20000, 1000)
            let url = URL.temporaryDirectory.appending(path: "df-huge-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: url) }
            guard let c = ImageSupport.bitmap(w, h, ImageSupport.sRGB) else { return check(false, "无法生成测试图") }
            for (i, v) in [0.2, 0.4, 0.6, 0.8].enumerated() {
                c.setFillColor(red: v, green: v, blue: v, alpha: 1)
                c.fill(CGRect(x: i * w / 4, y: 0, width: w / 4, height: h))
            }
            guard let image = c.makeImage(), let to = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return check(false, "无法生成测试图") }
            CGImageDestinationAddImage(to, image, nil)
            CGImageDestinationFinalize(to)
            let s = try await RawDecoder.shared.source(id: -1, path: url.path, edit: .neutral, maxPixel: nil)
            check(s.fullSize == CGSize(width: w, height: h) && s.texture.width > 16000 && s.texture.width <= ImageSupport.maxEdge, "\(w)×\(h) 解码为 \(s.texture.width)×\(s.texture.height)")
            let full = try await r.renderFull(s, edit: .neutral, longEdge: nil) { _ in }
            let (fw, fh) = (Int(full.extent.width), Int(full.extent.height))
            check(fw == ImageSupport.maxEdge && abs(fh - fw * h / w) <= 1, "导出尺寸 \(fw)×\(fh)")
            var row = [Float](repeating: 0, count: fw * 4)
            var worst: Float = 0
            for y in [0, fh / 2, fh - 1] {
                r.ciContext.render(full, toBitmap: &row, rowBytes: fw * 16, bounds: CGRect(x: 0, y: y, width: fw, height: 1), format: .RGBAf, colorSpace: ImageSupport.sRGB)
                for (x, v) in [(0, 0.2), (fw / 8, 0.2), (fw * 3 / 8, 0.4), (fw * 5 / 8, 0.6), (fw - 1, 0.8)] as [(Int, Float)] { worst = max(worst, abs(row[x * 4] - v) * 255) }
            }
            check(worst < 2, String(format: "四角与各分区颜色正确, 最大 %.2f/255", worst))
        }

        func timings() async throws {
            print("\n性能 (GPU 毫秒, 2880×1920 输出, 24MP 原图)")
            let s = try portrait(width: 6000, height: 4000)
            let size = CGSize(width: 2880, height: 1920), all = CGRect(x: 0, y: 0, width: 1, height: 1)
            func measure(_ name: String, _ make: (Int) -> Edit) async throws {
                var best = Double.infinity
                for i in 0..<6 {
                    let o = try await r.render(s, edit: make(i), viewport: all, size: size, showFrame: false, histogram: true)
                    if i > 0 { best = min(best, o.gpuMilliseconds) }
                }
                print("  " + name.padding(toLength: 22, withPad: " ", startingAt: 0) + String(format: "%6.2f", best))
            }
            try await measure("仅输出阶段 (暗角)") { i in var e = Edit(); e.vignette = -Float(i); return e }
            try await measure("影调滑块") { i in var e = Edit(); e.exposure = Float(i) * 0.1; e.shadows = 30; return e }
            try await measure("裁剪 + 影调") { i in var e = Edit(); e.crop.angle = Float(i); e.shadows = 30; return e }
            try await measure("磨皮 + 影调") { i in var e = Edit(); e.exposure = Float(i) * 0.1; e.beauty.smooth = 50; return e }
            try await measure("胶片 + 影调") { i in var e = Edit(); e.exposure = Float(i) * 0.1; e.film = .init(); return e }
            s.relief = try await ReliefBuilder.make(s, url: nil)
            for n in [1, 3, 8] {
                try await measure("拖动灯光 (\(n) 盏)") { i in var e = Edit(); e.lighting.lights = (0..<n).map { .init(x: Float(i + $0) * 0.05) }; return e }
            }
            try await measure("灯光强度 (3 盏)") { i in var e = Edit(); e.lighting.lights = (0..<3).map { .init(x: Float($0) * 0.3, intensity: 40 + Float(i)) }; return e }
            try await measure("拖动灯光 + 胶片") { i in var e = Edit(); e.film = .init(); e.lighting.lights = [.init(x: Float(i) * 0.05)]; return e }
            let begin = Date()
            for _ in 0..<5 { _ = try await ReliefBuilder.make(s, url: nil) }
            print(String(format: "  推算立体信息  %.0f ms", Date().timeIntervalSince(begin) * 200))
            var full = Edit()
            full.film = .init()
            full.shadows = 30
            let start = Date()
            _ = try await r.renderFull(s, edit: full, longEdge: nil) { _ in }
            print(String(format: "  24MP 分块导出渲染 (不含解码与编码)  %.0f ms", Date().timeIntervalSince(start) * 1000))
        }
    }
}
