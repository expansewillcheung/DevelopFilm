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
            try await t.tiles()
            try await t.sharpness()
            try await t.library()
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
            check(!FilmCatalog.films.isEmpty, "\(FilmCatalog.films.count) 种胶片, \(FilmCatalog.papers.count) 种相纸")
            for profile in FilmCatalog.films {
                var look = Edit.FilmLook()
                look.film = profile.id
                look.paper = profile.positive ? nil : profile.targetPrint
                look.filmEV = 0.5
                look.printEV = profile.positive ? 0 : 0.2
                let tables = try FilmTables(FilmTables.Key(look), device: r.device)
                let expected = colors.map { c -> SIMD4<Float> in
                    var v = [c.x, c.y, c.z]
                    df_film_eval(tables.handle, &v, look.filmEV, look.printEV)
                    return SIMD4(v[0], v[1], v[2], 1)
                }
                let d = Self.difference(try await r.evaluateFilm(colors, look: look), expected)
                check(d.max < 2 && d.mean < 0.4, String(format: "%@  最大 %.2f/255, 平均 %.3f/255", profile.name, d.max, d.mean))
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
            ]
            for (name, change) in looks {
                var e = film
                change(&e.film!)
                let d = Self.difference(try await render(s, e), filmBase)
                check(d.max > 2, String(format: "%@  最大 %.1f 平均 %.2f", name, d.max, d.mean))
            }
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

        /// 分块导出与整幅渲染一致, 接缝不可见
        func tiles() async throws {
            print("\n分块导出")
            let s = try portrait(width: 3600, height: 2400)
            var e = Edit.neutral
            (e.clarity, e.shadows, e.vignette, e.sharpen) = (30, 40, -30, 30)
            e.beauty.smooth = 50
            e.film = .init()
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
                check(note?.contains("没有完好的备份") == true && works, "部分损坏且无备份: 继续使用并提示, 不换成空图库")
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
            var full = Edit()
            full.film = .init()
            full.shadows = 30
            let start = Date()
            _ = try await r.renderFull(s, edit: full, longEdge: nil) { _ in }
            print(String(format: "  24MP 分块导出渲染 (不含解码与编码)  %.0f ms", Date().timeIntervalSince(start) * 1000))
        }
    }
}
