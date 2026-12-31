import CDFCore
import CoreImage
import Foundation
import Metal
import MetalPerformanceShaders
import os
import simd

/// GPU 渲染器。阶段: warp → 底层/皮肤频段 → develop → 打光 → 柔光 → 胶片 → finish。
/// 编码在一条串行队列上进行 (不到 1 ms), GPU 工作异步完成。
final class Renderer: @unchecked Sendable {
    static let shared = Renderer()

    let device: MTLDevice
    let queue: MTLCommandQueue
    let ciContext: CIContext

    struct Output: @unchecked Sendable {
        /// rgba16Float, extended linear Display P3
        let texture: MTLTexture
        /// 4×256: R, G, B, L, 显示伽马
        let histogram: [UInt32]?
        let gpuMilliseconds: Double
    }

    /// 不同用途各用一套中间纹理: 后台缩略图和导出不会冲掉正在编辑的照片。
    private final class Lane {
        let limit: Int
        var caches: [StageCache] = []
        let scratch = TextureSet()
        /// 胶片前两步 (曝光与光晕、偶联剂抑制) 的结果留在 scratch 里, 这里记着它们属于哪次输入。
        /// 颗粒、相纸曝光、滤色、反差、成片方式、强度只影响最后一步, 拖动时不必重算前面的模糊。
        var light: (key: AnyHashable, raw: MTLTexture)?
        var coupled: (key: AnyHashable, near: MTLTexture, far: MTLTexture)?
        init(limit: Int) { self.limit = limit }

        func cache(for source: RenderSource) -> StageCache {
            caches.removeAll { $0.source == nil }
            if let i = caches.firstIndex(where: { $0.source === source }) {
                let c = caches.remove(at: i)
                caches.append(c)
                return c
            }
            let c = StageCache(source)
            caches.append(c)
            if caches.count > limit { caches.removeFirst() }
            return c
        }
        func clear() {
            caches.removeAll()
            scratch.removeAll()
            (light, coupled) = (nil, nil)
        }
    }

    private let pipelines: [String: MTLComputePipelineState]
    private let encodeQueue = DispatchQueue(label: "DevelopFilm.render", qos: .userInteractive)
    private let main = Lane(limit: 2), small = Lane(limit: 1), export = Lane(limit: 1)
    private var films: [(key: FilmTables.Key, tables: FilmTables)] = []
    private var luts: [String: LUT] = [:]
    private let noise, blank, neutralGuide, impulse: MTLTexture
    /// 小半径模糊的权重表宽度, 够放 σ < 4
    private static let kernelWidth = 33
    private let blankLUT, blankShadow: MTLTexture
    private static let log = Logger(subsystem: "DevelopFilm", category: "Renderer")

    private static let kernels = ["liquifyStamp", "warp", "resample", "guidePrep", "guideCoefficients", "skinPrep", "develop", "warpRelief", "lightShadow", "relight", "glowMix",
                                  "filmExpose", "filmScatterRow", "filmScatterColumn", "filmScatter", "filmSpreadRow", "filmSpreadColumn", "filmHalation", "filmInhibit", "filmDevelop", "noiseFill",
                                  "finish", "histogram", "sharpnessStats"]

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            fatalError("此 Mac 没有可用的 Metal GPU")
        }
        guard let library = device.makeDefaultLibrary() else {
            fatalError("找不到 default.metallib。请用 scripts/build.sh 构建, 并从 DevelopFilm.app 内运行")
        }
        self.device = device
        self.queue = queue
        ciContext = CIContext(mtlCommandQueue: queue, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!,
            .workingFormat: CIFormat.RGBAh.rawValue,
            .cacheIntermediates: false,
        ])
        do {
            var states: [String: MTLComputePipelineState] = [:]
            for name in Self.kernels {
                guard let f = library.makeFunction(name: name) else { fatalError("default.metallib 缺少着色器 \(name)") }
                states[name] = try device.makeComputePipelineState(function: f)
            }
            pipelines = states
            blank = try device.workTexture(1, 1, .rgba16Float, storage: .shared)
            neutralGuide = try device.workTexture(1, 1, .rgba16Float, storage: .shared)
            impulse = try device.workTexture(Self.kernelWidth, 1, .r32Float, storage: .shared)
            impulse.replace(region: MTLRegionMake2D(0, 0, Self.kernelWidth, 1), mipmapLevel: 0,
                            withBytes: (0..<Self.kernelWidth).map { $0 == Self.kernelWidth / 2 ? Float(1) : 0 }, bytesPerRow: Self.kernelWidth * 4)
            blankLUT = try makeTable(device, [Float](repeating: 0, count: 32), 2, 2, 2)
            blankShadow = try device.shadowTexture(1, 1)
            let texel = MTLRegionMake2D(0, 0, 1, 1)
            blank.replace(region: texel, mipmapLevel: 0, withBytes: [Float16](repeating: 0, count: 4), bytesPerRow: 8)
            // a = 1, b = 0: 底层等于原值
            neutralGuide.replace(region: texel, mipmapLevel: 0, withBytes: [Float16(1), 0, 0, 0], bytesPerRow: 8)

            // 颗粒噪声: 1024² 高斯噪声, 轻微低通后按像素坐标取用
            let raw = try device.workTexture(1024, 1024, .rgba16Float)
            noise = try device.workTexture(1024, 1024, .rgba16Float)
            guard let cb = queue.makeCommandBuffer() else { throw RendererError.resource("命令缓冲") }
            let pass = Pass(cb, states)
            try pass.run("noiseFill", [raw], width: 1024, height: 1024)
            pass.mps(MPSImageGaussianBlur(device: device, sigma: Self.grainBlur), raw, noise)
            pass.end()
            cb.commit()
        } catch {
            fatalError("渲染器初始化失败: \(error.localizedDescription)")
        }
    }

    private static let filmCapacity = FilmCatalog.films.count + 8
    /// 与 spektrafilm 的 grain.blur 一致。低通会让噪声标准差降到约 0.447, 原模型同样如此, 不补偿
    private static let grainBlur: Float = 0.65

    // MARK: - 渲染

    func render(_ source: RenderSource, edit: Edit, viewport: CGRect, size: CGSize, showFrame: Bool, histogram: Bool) async throws -> Output {
        try Task.checkCancellation()
        let w = max(1, Int(size.width.rounded())), h = max(1, Int(size.height.rounded()))
        return try await withCheckedThrowingContinuation { done in
            encodeQueue.async { [self] in
                do {
                    let lane = max(w, h) <= 1024 ? small : main
                    // 视口左上角在整幅画面中的像素位置: 放大后拖动时颗粒跟着照片走, 与导出一致
                    let origin = SIMD2(Int((viewport.minX / viewport.width * CGFloat(w)).rounded()), Int((viewport.minY / viewport.height * CGFloat(h)).rounded()))
                    let output = try device.workTexture(w, h, .rgba16Float)
                    let bins = histogram ? device.makeBuffer(length: 4 * 256 * 4, options: .storageModeShared) : nil
                    guard let cb = queue.makeCommandBuffer() else { throw RendererError.resource("命令缓冲") }
                    let pass = Pass(cb, pipelines)
                    do {
                        try encode(pass, lane: lane, source: source, edit: edit, viewport: viewport, origin: origin, showFrame: showFrame, output: output)
                        if let bins {
                            memset(bins.contents(), 0, bins.length)
                            try pass.run("histogram", [output], width: max(1, w / 2), height: max(1, h / 2)) { $0.setBuffer(bins, offset: 0, index: 0) }
                        }
                        pass.end()
                    } catch {
                        // 已登记但没执行的阶段不能当作有效缓存
                        pass.end()
                        lane.clear()
                        throw error
                    }
                    cb.addCompletedHandler { [self] cb in
                        if let error = cb.error {
                            encodeQueue.async { lane.clear() }
                            done.resume(throwing: RendererError.gpu(error.localizedDescription))
                            return
                        }
                        let counts = bins.map { Array(UnsafeBufferPointer(start: $0.contents().assumingMemoryBound(to: UInt32.self), count: 1024)) }
                        done.resume(returning: Output(texture: output, histogram: counts, gpuMilliseconds: (cb.gpuEndTime - cb.gpuStartTime) * 1000))
                    }
                    cb.commit()
                } catch {
                    done.resume(throwing: error)
                }
            }
        }
    }

    func renderFull(_ source: RenderSource, edit: Edit, longEdge: CGFloat?, progress: @Sendable (Double) -> Void) async throws -> CIImage {
        let natural = Geometry(source: source.fullSize, crop: edit.crop).output
        let scale = min(1, min(longEdge ?? .infinity, CGFloat(ImageSupport.maxEdge)) / max(natural.width, natural.height))
        let W = max(1, Int((natural.width * scale).rounded())), H = max(1, Int((natural.height * scale).rounded()))
        let result = try device.workTexture(W, H, .rgba16Float)
        defer { encodeQueue.async { [self] in export.clear() } } // 导出块的中间纹理很大, 不常驻

        // 重叠边要盖住最大的模糊核; 坐标对齐到 16, 使各块的低分辨率网格重合, 接缝处结果一致
        let step = 3072
        let margin = Self.tileMargin(edit, longEdge: max(W, H))
        var tiles: [(x: Int, y: Int, w: Int, h: Int)] = []
        for y in stride(from: 0, to: H, by: step) {
            for x in stride(from: 0, to: W, by: step) { tiles.append((x, y, min(step, W - x), min(step, H - y))) }
        }
        for (i, t) in tiles.enumerated() {
            try Task.checkCancellation()
            let x0 = max(0, t.x - margin), y0 = max(0, t.y - margin)
            let x1 = min(W, t.x + t.w + margin), y1 = min(H, t.y + t.h + margin)
            let viewport = CGRect(x: CGFloat(x0) / CGFloat(W), y: CGFloat(y0) / CGFloat(H), width: CGFloat(x1 - x0) / CGFloat(W), height: CGFloat(y1 - y0) / CGFloat(H))
            try await submit { [self] pass in
                do {
                    let tile = try export.scratch.get("tile", x1 - x0, y1 - y0, .rgba16Float, device)
                    try encode(pass, lane: export, source: source, edit: edit, viewport: viewport, origin: SIMD2(x0, y0), showFrame: false, output: tile)
                    try pass.blit {
                        $0.copy(from: tile, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: t.x - x0, y: t.y - y0, z: 0),
                                sourceSize: MTLSize(width: t.w, height: t.h, depth: 1),
                                to: result, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: t.x, y: t.y, z: 0))
                    }
                } catch {
                    export.clear()
                    throw error
                }
            }
            progress(Double(i + 1) / Double(tiles.count))
        }
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        guard let image = CIImage(mtlTexture: result, options: [.colorSpace: space]) else { throw RendererError.resource("导出图像") }
        // Core Image 以左下为原点, 纹理以左上为原点
        return image.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(H)))
    }

    private static func tileMargin(_ e: Edit, longEdge: Int) -> Int {
        let L = Float(longEdge)
        var m: Float = 32
        if Uniforms.usesGuide(e) { m = max(m, L * guideRadius * 2.2) }
        if e.glow > 0 { m = max(m, L * glowOuter * 2.5) }
        if Uniforms.usesSkinBands(e.beauty) { m = max(m, L * 0.05) }
        if let f = e.film {
            let um = f.format * 1000 / L
            m = max(m, 200 / um * 2)
            if f.halation > 0 { m = max(m, 65 * 1.732 * 2.5 / um) }
        }
        return (Int(min(m, 640)) + 15) / 16 * 16
    }

    func analysisPixels(_ source: RenderSource, longEdge: Int) async throws -> (pixels: [Float], width: Int, height: Int) {
        let src = source.texture
        let k = min(1, Double(longEdge) / Double(max(src.width, src.height)))
        let w = max(1, Int((Double(src.width) * k).rounded())), h = max(1, Int((Double(src.height) * k).rounded()))
        let small = try device.workTexture(w, h, .rgba32Float)
        try await submit { pass in
            try pass.run("resample", [src, small], width: w, height: h) { $0.set(UInt32(min(8, max(1, (0.5 / k).rounded(.up)))), 0) }
        }
        return (try await read(small, channels: 4), w, h)
    }

    /// 读回 rgba32Float 纹理
    private func read(_ t: MTLTexture, channels: Int) async throws -> [Float] {
        let row = t.width * channels * 4
        guard let buffer = device.makeBuffer(length: row * t.height, options: .storageModeShared) else { throw RendererError.resource("回读缓冲") }
        try await submit { pass in
            try pass.blit {
                $0.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                        sourceSize: MTLSize(width: t.width, height: t.height, depth: 1),
                        to: buffer, destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * t.height)
            }
        }
        return Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: Float.self), count: t.width * t.height * channels))
    }

    /// 任意工作纹理读回为 RGBA float (自检用)
    func pixels(of t: MTLTexture) async throws -> [SIMD4<Float>] {
        let copy = try device.workTexture(t.width, t.height, .rgba32Float)
        try await submit { pass in
            try pass.run("resample", [t, copy], width: t.width, height: t.height) { $0.set(UInt32(1), 0) }
        }
        let f = try await read(copy, channels: 4)
        return stride(from: 0, to: f.count, by: 4).map { SIMD4(f[$0], f[$0 + 1], f[$0 + 2], f[$0 + 3]) }
    }

    func sharpness(of image: CGImage, regions: [CGRect]) async -> [Float] {
        await focus(of: image, regions: regions)?.map { $0 ?? 0 } ?? regions.map { _ in 0 }
    }

    /// 各区域的清晰度; 区域里边缘太少、量不出来时为 nil。整个计算失败时返回 nil
    func focus(of image: CGImage, regions: [CGRect]) async -> [Float?]? {
        let w = image.width, h = image.height
        guard !regions.isEmpty, w > 2, h > 2, w <= 16384, h <= 16384 else { return nil }
        var gray = [UInt8](repeating: 0, count: w * h)
        let drawn = gray.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
                  let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: space,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        let boxes = regions.map { r in
            DFRegion(region: SIMD4(Float(r.minX) * Float(w), Float(r.minY) * Float(h), Float(r.maxX) * Float(w), Float(r.maxY) * Float(h)))
        }
        guard drawn, let texture = try? device.workTexture(w, h, .r8Unorm, storage: .shared),
              let out = device.makeBuffer(length: boxes.count * 12, options: .storageModeShared) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: gray, bytesPerRow: w)
        memset(out.contents(), 0, out.length)
        do {
            try await submit { pass in
                try pass.run("sharpnessStats", [texture], width: w, height: h) {
                    $0.setBuffer(out, offset: 0, index: 0)
                    $0.set(array: boxes, 1)
                    $0.set(UInt32(boxes.count), 2)
                }
            }
        } catch {
            Self.log.error("清晰度计算失败: \(error.localizedDescription)")
            return nil
        }
        let v = UnsafeBufferPointer(start: out.contents().assumingMemoryBound(to: UInt32.self), count: boxes.count * 3)
        return boxes.indices.map { i -> Float? in
            let area = regions[i].width * regions[i].height * CGFloat(w * h)
            // 几乎没有边缘: 要么失焦严重, 要么是纯色, 单看这一尺度分不出来
            guard Double(v[i * 3 + 2]) > max(12, Double(area) * 0.0005), v[i * 3] > 0 else { return nil }
            // 高斯边缘的 拉普拉斯²/梯度² ≈ 1/σ²: σ=4 像素 → 0, σ≈0.8 → 1
            let ratio = Float(v[i * 3 + 1]) / Float(v[i * 3])
            return min(max((log2(max(ratio, 1e-4)) + 4) / 4.6, 0), 1)
        }
    }

    func trimCaches() {
        encodeQueue.async { [self] in
            main.clear()
            small.clear()
            export.clear()
            films.removeAll()
            luts.removeAll()
        }
    }

    /// 在渲染队列上编码并等待 GPU 完成
    private func submit(_ body: @escaping (Pass) throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            encodeQueue.async { [self] in
                guard let cb = queue.makeCommandBuffer() else { return done.resume(throwing: RendererError.resource("命令缓冲")) }
                let pass = Pass(cb, pipelines)
                do {
                    try body(pass)
                    pass.end()
                } catch {
                    pass.end()
                    return done.resume(throwing: error)
                }
                cb.addCompletedHandler { cb in
                    if let error = cb.error {
                        done.resume(throwing: RendererError.gpu(error.localizedDescription))
                    } else {
                        done.resume()
                    }
                }
                cb.commit()
            }
        }
    }

    // MARK: - 编码 (仅在 encodeQueue 上)

    private static let guideRadius: Float = 0.02 // 相对画面长边
    private static let glowInner: Float = 0.004
    private static let glowOuter: Float = 0.02

    private struct WarpKey: Hashable {
        var width, height: Int
        var m: SIMD4<Float>, t: SIMD2<Float>
        var spots: [Edit.Spot]
        var strokes: [Edit.LiquifyStroke]
        var shape: [Float]
        var faces: [FaceGeometry]
        var masks: ObjectIdentifier?
    }
    private struct Dependent<T: Hashable>: Hashable {
        var upstream: [Int]
        var value: T
    }

    private func encode(_ pass: Pass, lane: Lane, source: RenderSource, edit: Edit, viewport: CGRect, origin: SIMD2<Int>, showFrame: Bool, output: MTLTexture) throws {
        let cache = lane.cache(for: source)
        let (w, h) = (output.width, output.height)
        let geometry = Geometry(source: source.fullSize, crop: edit.crop)
        let transform = Uniforms.transform(geometry, viewport: viewport, showFrame: showFrame)
        let aspect = Float(source.fullSize.width / source.fullSize.height)
        let canvas = showFrame ? geometry.frame : geometry.output
        /// 输出像素 / 原图像素
        let pixelScale = Float(CGFloat(w) / (canvas.width * viewport.width))
        let fullLong = Float(max(canvas.width, canvas.height)) * pixelScale
        let faces = Array(source.faces.prefix(Int(DF_MAX_FACES)))
        let masks = source.masks
        func texture(_ name: String, _ format: MTLPixelFormat = .rgba16Float, _ d: Int = 1) throws -> MTLTexture {
            try cache.textures.get(name, (w + d - 1) / d, (h + d - 1) / d, format, device)
        }

        // 1. 几何
        let color = try texture("warp"), mask = try texture("mask", .rgba8Unorm), feature = try texture("feature", .rgba8Unorm)
        let (m, t) = Uniforms.affine(transform)
        let b = edit.beauty
        let key = WarpKey(width: w, height: h, m: m, t: t, spots: edit.spots, strokes: edit.strokes,
                          shape: [b.slim, b.jaw, b.chin, b.eyes, b.nose], faces: faces, masks: masks.map { ObjectIdentifier($0) })
        if cache.needsUpdate("warp", key) {
            var u = DFWarpUniforms()
            (u.m, u.t, u.aspect) = (m, t, aspect)
            (u.slim, u.jaw, u.chin, u.eyes, u.nose) = (b.slim / 100, b.jaw / 100, b.chin / 100, b.eyes / 100, b.nose / 100)
            u.faceCount = UInt32(faces.count)
            u.spotCount = UInt32(edit.spots.count)
            u.isRaw = source.isRaw ? 1 : 0
            u.hasLiquify = edit.strokes.isEmpty ? 0 : 1
            u.hasMasks = masks == nil ? 0 : 1
            // 每个输出像素覆盖多少纹理像素
            let tex = SIMD2(Float(source.texture.width), Float(source.texture.height))
            let foot = max(simd_length(SIMD2(m.x, m.y) * tex) / Float(w), simd_length(SIMD2(m.z, m.w) * tex) / Float(h))
            u.taps = UInt32(min(8, max(1, (foot / 1.5).rounded(.up))))
            let spots = edit.spots.map { s -> DFSpotUniforms in
                var v = DFSpotUniforms()
                (v.center, v.source, v.radius) = (SIMD2(s.x, s.y), SIMD2(s.sourceX, s.sourceY), s.radius * max(aspect, 1))
                return v
            }
            let field = edit.strokes.isEmpty ? blank : try liquify(pass, cache, edit.strokes, aspect: aspect)
            try pass.run("warp", [source.texture, field, masks ?? blank, color, mask, feature], width: w, height: h) {
                $0.set(u, 0)
                $0.set(array: faces.map { Uniforms.face($0, aspect: CGFloat(aspect)) }, 1)
                $0.set(array: spots, 2)
            }
        }
        let warpVersion = cache.version("warp")

        // 2. 自引导滤波底层 (1/4 分辨率, 系数再上采样, 边缘仍由全分辨率亮度决定)
        var guide = neutralGuide
        if Uniforms.usesGuide(edit) {
            guide = try texture("guide", .rg16Float, 4)
            if cache.needsUpdate("guide", Dependent(upstream: [warpVersion], value: fullLong)) {
                let (gw, gh) = (guide.width, guide.height)
                let a = try lane.scratch.get("g0", gw, gh, .rg32Float, device), mean = try lane.scratch.get("g1", gw, gh, .rg32Float, device)
                let raw = try lane.scratch.get("g2", gw, gh, .rg16Float, device)
                let side = max(1, Int(fullLong * Self.guideRadius / 4)) * 2 + 1
                let box = MPSImageBox(device: device, kernelWidth: side, kernelHeight: side)
                try pass.run("guidePrep", [color, a], width: gw, height: gh)
                pass.mps(box, a, mean)
                try pass.run("guideCoefficients", [mean, raw], width: gw, height: gh)
                pass.mps(box, raw, guide)
            }
        }

        // 3. 皮肤频段
        let hasPeople = !faces.isEmpty || masks != nil
        var skinSmall = blank, skinLarge = blank
        if hasPeople, Uniforms.usesSkinBands(b) {
            skinSmall = try texture("skinS", .rgba16Float, 2)
            skinLarge = try texture("skinL", .rgba16Float, 2)
            if cache.needsUpdate("skin", Dependent(upstream: [warpVersion], value: fullLong)) {
                let (sw, sh) = (skinSmall.width, skinSmall.height)
                let prep = try lane.scratch.get("skin", sw, sh, .rgba16Float, device)
                // 以最大的脸为尺度; 没有脸 (只有皮肤蒙版) 时按画面的 1/8 估计
                let sourceHeight = Float(source.fullSize.height) * pixelScale
                let face = faces.map { Float($0.rect.width) * aspect }.max().map { $0 * sourceHeight } ?? fullLong / 8
                try pass.run("skinPrep", [color, mask, feature, prep], width: sw, height: sh)
                pass.mps(MPSImageGaussianBlur(device: device, sigma: max(0.5, face * 0.012 / 2)), prep, skinSmall)
                pass.mps(MPSImageGaussianBlur(device: device, sigma: max(1, face * 0.06 / 2)), prep, skinLarge)
            }
        }

        // 4. 显影 (场景线性全部调整)
        let developed = try texture("develop")
        let du = Uniforms.develop(edit, transform: transform, aspect: aspect, pixelScale: pixelScale, hasPeople: hasPeople)
        let duBytes = withUnsafeBytes(of: du) { Data($0) }
        let developUpstream = [warpVersion, cache.version("guide"), cache.version("skin")]
        if cache.needsUpdate("develop", Dependent(upstream: developUpstream, value: duBytes)) {
            try pass.run("develop", [color, mask, feature, guide, skinSmall, skinLarge, developed], width: w, height: h) { $0.set(du, 0) }
        }
        var scene = developed
        var sceneVersion = [cache.version("develop")]

        // 虚拟打光: 放在胶片之前, 新光线同样经过柔光、颗粒与光晕
        if edit.lighting.isActive {
            let lit = try texture("light")
            try relight(pass, cache, scene, lit, upstream: sceneVersion, source: source, edit: edit, faces: faces, transform: transform, aspect: aspect)
            scene = lit
            sceneVersion += [-1, cache.version("light")] // 加标记, 不与只开柔光时的版本混淆
        }

        // 5. 柔光镜: 在胶片之前, 与真实拍摄一致
        if edit.glow > 0 {
            let glow = try texture("glow")
            if cache.needsUpdate("glow", Dependent(upstream: sceneVersion, value: [edit.glow, fullLong])) {
                let inner = try blur(pass, lane, scene, sigma: fullLong * Self.glowInner, "glowA")
                let outer = try blur(pass, lane, scene, sigma: fullLong * Self.glowOuter, "glowB")
                try pass.run("glowMix", [scene, inner, outer, glow], width: w, height: h) { $0.set(edit.glow / 100, 0) }
            }
            scene = glow
            sceneVersion.append(cache.version("glow"))
        }

        // 6. 胶片
        if let look = edit.film {
            let film = try texture("film")
            struct FilmKey: Hashable { var look: Edit.FilmLook; var origin: SIMD2<Int>; var scale: Float }
            if cache.needsUpdate("film", Dependent(upstream: sceneVersion, value: FilmKey(look: look, origin: origin, scale: pixelScale))) {
                let sourceLong = Float(max(source.fullSize.width, source.fullSize.height)) * pixelScale
                try encodeFilm(pass, lane, scene, film, look: look, micronsPerPixel: look.format * 1000 / sourceLong, origin: origin, scene: [cache.id] + sceneVersion)
            }
            scene = film
        }

        // 7. 输出
        var fu = DFFinishUniforms()
        fu.viewOrigin = SIMD2(Float(viewport.minX), Float(viewport.minY))
        fu.viewSize = SIMD2(Float(viewport.width), Float(viewport.height))
        fu.aspect = Float(canvas.width / canvas.height)
        // 缩小预览时减弱锐化, 与全分辨率观感接近
        fu.sharpen = edit.sharpen / 100 * 1.8 * min(max(pixelScale, 0.35), 1)
        fu.vignette = edit.vignette / 100
        fu.film = edit.film == nil ? 0 : 1
        var curves = blank
        if !(edit.curve.isEmpty && edit.curveR.isEmpty && edit.curveG.isEmpty && edit.curveB.isEmpty) {
            fu.hasCurve = 1
            curves = try curveTexture(edit)
        }
        var lut = blankLUT
        if let look = edit.lut, look.amount > 0, let table = userLUT(look.name) {
            (lut, fu.lutSize, fu.lutAmount) = (table.texture, Float(table.size), look.amount / 100)
            (fu.lutMin, fu.lutScale) = (SIMD4(table.lo, 0), SIMD4(1 / (table.hi - table.lo), 0))
        }
        try pass.run("finish", [scene, curves, lut, output], width: w, height: h) { $0.set(fu, 0) }
    }

    /// 立体信息与投影都在整张原图上计算, 与视口、裁剪、分块无关, 所以预览与导出一致。
    private func relight(_ pass: Pass, _ cache: StageCache, _ scene: MTLTexture, _ out: MTLTexture, upstream: [Int], source: RenderSource, edit: Edit,
                         faces: [FaceGeometry], transform: CGAffineTransform, aspect: Float) throws {
        let u = Uniforms.lighting(edit, transform: transform, aspect: aspect, relief: .source)
        func bytes(_ v: DFLightingUniforms) -> Data { withUnsafeBytes(of: v) { Data($0) } }
        var (relief, shadows) = (blank, blankShadow)
        var versions = upstream
        if u.count > 0, let raw = source.relief {
            // 1. 随瘦脸与液化一起变形
            relief = try cache.textures.get("relief", raw.width, raw.height, .rgba16Float, device)
            struct Key: Hashable { var relief: ObjectIdentifier; var strokes: [Edit.LiquifyStroke]; var shape: [Float]; var faces: [FaceGeometry] }
            let b = edit.beauty
            if cache.needsUpdate("relief", Key(relief: ObjectIdentifier(raw), strokes: edit.strokes, shape: [b.slim, b.jaw, b.chin, b.eyes, b.nose], faces: faces)) {
                var w = DFWarpUniforms()
                (w.m, w.aspect) = (SIMD4(1, 0, 0, 1), aspect)
                (w.slim, w.jaw, w.chin, w.eyes, w.nose) = (b.slim / 100, b.jaw / 100, b.chin / 100, b.eyes / 100, b.nose / 100)
                w.faceCount = UInt32(faces.count)
                w.hasLiquify = edit.strokes.isEmpty ? 0 : 1
                let field = edit.strokes.isEmpty ? blank : try liquify(pass, cache, edit.strokes, aspect: aspect)
                try pass.run("warpRelief", [raw, field, relief], width: relief.width, height: relief.height) {
                    $0.set(w, 0)
                    $0.set(array: faces.map { Uniforms.face($0, aspect: CGFloat(aspect)) }, 1)
                }
            }
            // 2. 投影。只取决于灯的位置与形状, 调强度和色温时不重算
            if edit.lighting.lights.contains(where: { $0.isOn && $0.intensity > 0 && $0.shadow > 0 }) {
                var map = cache.shadows ?? blankShadow
                if map.width != relief.width || map.height != relief.height { map = try device.shadowTexture(relief.width, relief.height) }
                (cache.shadows, shadows) = (map, map)
                var k = u
                (k.m, k.t, k.reliefM, k.reliefT, k.ambient) = (.zero, .zero, .zero, .zero, 0)
                withUnsafeMutableBytes(of: &k.lights) { raw in
                    for i in raw.bindMemory(to: DFLightUniforms.self).indices {
                        let at = i * MemoryLayout<DFLightUniforms>.stride
                        var l = raw.load(fromByteOffset: at, as: DFLightUniforms.self)
                        l.color = SIMD4(0, 0, 0, l.color.w > 0 ? 1 : 0)
                        raw.storeBytes(of: l, toByteOffset: at, as: DFLightUniforms.self)
                    }
                }
                if cache.needsUpdate("shadow", Dependent(upstream: [cache.version("relief")], value: bytes(k))) {
                    try pass.run("lightShadow", [relief, map], width: map.width, height: map.height) { $0.set(k, 0) }
                }
            }
            versions += [cache.version("relief"), cache.version("shadow")]
        } else {
            versions += [-1, -1]
        }
        // 3. 着色
        if cache.needsUpdate("light", Dependent(upstream: versions, value: bytes(u))) {
            try pass.run("relight", [scene, relief, out, shadows], width: out.width, height: out.height) { $0.set(u, 0) }
        }
    }

    /// 高斯模糊。σ 较大时先缩小, 代价与 σ 无关; 结果可能是低分辨率, 由采样器放大。
    /// 对同一张图做多次模糊时传入同一个 `halves`, 缩小只做一次。
    private func blur(_ pass: Pass, _ lane: Lane, _ src: MTLTexture, sigma: Float, _ name: String, halves: inout Set<Int>) throws -> MTLTexture {
        let d = sigma >= 24 ? 8 : sigma >= 10 ? 4 : sigma >= 4 ? 2 : 1
        var input = src
        let (w, h) = ((src.width + d - 1) / d, (src.height + d - 1) / d)
        if d > 1 {
            input = try lane.scratch.get("half\(d)", w, h, .rgba16Float, device)
            if halves.insert(d).inserted {
                try pass.run("resample", [src, input], width: w, height: h) { $0.set(UInt32(d / 2), 0) }
            }
        }
        let out = try lane.scratch.get(name, w, h, .rgba16Float, device)
        pass.mps(MPSImageGaussianBlur(device: device, sigma: max(0.3, sigma / Float(d))), input, out)
        return out
    }

    private func blur(_ pass: Pass, _ lane: Lane, _ src: MTLTexture, sigma: Float, _ name: String) throws -> MTLTexture {
        var halves = Set<Int>()
        return try blur(pass, lane, src, sigma: sigma, name, halves: &halves)
    }

    /// scene: 输入画面的版本; 为空时不含空间效果, 也不复用前几步 (自检用)
    private func encodeFilm(_ pass: Pass, _ lane: Lane, _ src: MTLTexture, _ dst: MTLTexture, look: Edit.FilmLook, micronsPerPixel um: Float, origin: SIMD2<Int>, scene: [Int]?) throws {
        let tables = try filmTables(look)
        var u = tables.uniforms(look, micronsPerPixel: um)
        u.noiseX = UInt32(origin.x % noise.width)
        u.noiseY = UInt32(origin.y % noise.height)
        let spatial = scene != nil
        if !spatial { u.grain = 0 }
        let (w, h) = (src.width, src.height)

        // 1. 胶片曝光、乳剂内散射、光晕
        struct LightKey: Hashable { var scene: [Int]; var width, height: Int; var film: String; var emulsion: Int; var ev, halation, um: Float }
        let lightKey = LightKey(scene: scene ?? [], width: w, height: h, film: look.film, emulsion: look.emulsion, ev: look.filmEV, halation: look.halation, um: um)
        var raw: MTLTexture
        if spatial, let hit = lane.light, hit.key == AnyHashable(lightKey) {
            raw = hit.raw
        } else {
            (lane.light, lane.coupled) = (nil, nil)
            raw = try lane.scratch.get("raw0", w, h, .rgba16Float, device)
            try pass.run("filmExpose", [src, tables.exposureMap, raw], width: w, height: h) { $0.set(u, 0) }
            if spatial, look.emulsion >= 2 {
                let k = FilmCalibration.of(look.film)
                let radius = k.radius(micronsPerPixel: um)
                let core = k.weights(k.core, micronsPerPixel: um, radius: radius), wide = k.weights(k.wide, micronsPerPixel: um, radius: radius)
                let a = try lane.scratch.get("scatterRow", w, h, .rgba16Float, device), b = try lane.scratch.get("scatterRowWide", w, h, .rgba16Float, device)
                let out = try lane.scratch.get("raw1", w, h, .rgba16Float, device)
                try pass.run("filmSpreadRow", [raw, a, b], width: w, height: h) { $0.set(Int32(radius), 0); $0.set(array: core, 1); $0.set(array: wide, 2) }
                try pass.run("filmSpreadColumn", [raw, a, b, out], width: w, height: h) { $0.set(u, 0); $0.set(Int32(radius), 1); $0.set(array: core, 2); $0.set(array: wide, 3) }
                raw = out
            } else if spatial, look.halation > 0, 12 / um > 0.35 {
                let out = try lane.scratch.get("raw1", w, h, .rgba16Float, device)
                let sigma = 12 / um
                if sigma < 4 {
                    // 自己做可分离模糊, 把纵向一遍与混合合并, 比 MPS 加单独混合快。权重取 MPS 对脉冲的响应, 与原来的差别通常不到半级。
                    let radius = Int32((sigma * 3.6).rounded(.up))
                    let weights = try lane.scratch.get("scatterWeights", Self.kernelWidth, 1, .r32Float, device)
                    pass.mps(MPSImageGaussianBlur(device: device, sigma: sigma), impulse, weights)
                    let row = try lane.scratch.get("scatterRow", w, h, .rgba16Float, device)
                    try pass.run("filmScatterRow", [raw, weights, row], width: w, height: h) { $0.set(radius, 0) }
                    try pass.run("filmScatterColumn", [raw, row, weights, out], width: w, height: h) { $0.set(u, 0); $0.set(radius, 1) }
                } else {
                    let soft = try blur(pass, lane, raw, sigma: sigma, "scatter")
                    try pass.run("filmScatter", [raw, soft, out], width: w, height: h) { $0.set(u, 0) }
                }
                raw = out
            }
            // 片基反射光晕, 三次反弹
            if spatial, look.halation > 0 {
                let s = tables.sigmaHalation / um
                var halves = Set<Int>()
                let b1 = try blur(pass, lane, raw, sigma: s, "hal1", halves: &halves)
                let b2 = try blur(pass, lane, raw, sigma: s * 1.4142, "hal2", halves: &halves)
                let b3 = try blur(pass, lane, raw, sigma: s * 1.7321, "hal3", halves: &halves)
                let out = try lane.scratch.get("raw2", w, h, .rgba16Float, device)
                try pass.run("filmHalation", [raw, b1, b2, b3, out], width: w, height: h) { $0.set(u, 0) }
                raw = out
            }
            if spatial { lane.light = (AnyHashable(lightKey), raw) }
        }

        // 2. 偶联剂抑制, 在乳剂中横向扩散 (边缘增强的来源)
        // 推冲改变胶片曲线, 从这一步起才有影响
        struct CoupledKey: Hashable { var light: LightKey; var couplers, push: Float }
        let coupledKey = CoupledKey(light: lightKey, couplers: look.couplers, push: FilmTables.Key(look).push)
        let near, far: MTLTexture
        if spatial, let hit = lane.coupled, hit.key == AnyHashable(coupledKey) {
            (near, far) = (hit.near, hit.far)
        } else {
            lane.coupled = nil
            let inhibit = try lane.scratch.get("inhibit", w, h, .rgba16Float, device)
            try pass.run("filmInhibit", [raw, tables.curves, inhibit], width: w, height: h) { $0.set(u, 0) }
            near = spatial && 20 / um > 0.35 ? try blur(pass, lane, inhibit, sigma: 20 / um, "inhibitA") : inhibit
            far = spatial ? try blur(pass, lane, inhibit, sigma: 200 / um, "inhibitB") : inhibit
            if spatial { lane.coupled = (AnyHashable(coupledKey), near, far) }
        }

        // 3. 显影、颗粒、印相 (或扫描、直接观看)
        // 4. 扫描仪的光学模糊, 连同颗粒一起变软; 随强度减弱, 强度 0 仍是原片
        let soft = spatial && look.output == .scan ? tables.scanSigma(format: look.format) / um * u.amount : 0
        let sharp = soft >= 0.3 ? try lane.scratch.get("filmScan", w, h, .rgba16Float, device) : dst
        try pass.run("filmDevelop", [raw, near, far, tables.curves, tables.lut1, tables.lut2, noise, sharp, src], width: w, height: h) { $0.set(u, 0) }
        if soft >= 0.3 { pass.mps(MPSImageGaussianBlur(device: device, sigma: soft), sharp, dst) }
    }

    /// 只走胶片色彩、不含空间效果的参考通道, 供自检与 CPU 实现对照。
    func evaluateFilm(_ colors: [SIMD4<Float>], look: Edit.FilmLook) async throws -> [SIMD4<Float>] {
        let src = try makeTable(device, colors.flatMap { [$0.x, $0.y, $0.z, $0.w] }, colors.count, 1)
        let dst = try device.workTexture(colors.count, 1, .rgba16Float)
        try await submit { [self] pass in
            try encodeFilm(pass, small, src, dst, look: look, micronsPerPixel: 10, origin: .zero, scene: nil)
        }
        return try await pixels(of: dst)
    }

    private func filmTables(_ look: Edit.FilmLook) throws -> FilmTables {
        let key = FilmTables.Key(look)
        if let i = films.firstIndex(where: { $0.key == key }) {
            let hit = films.remove(at: i)
            films.append(hit)
            return hit.tables
        }
        let tables = try FilmTables(key, device: device)
        films.append((key, tables))
        // 装得下全部胶片: 预览条会依次渲染每一种, 容量不足时每次都要全部重建, 并挤掉正在编辑的那份
        if films.count > Self.filmCapacity { films.removeFirst() }
        return tables
    }

    private func liquify(_ pass: Pass, _ cache: StageCache, _ strokes: [Edit.LiquifyStroke], aspect: Float) throws -> MTLTexture {
        let side: Float = 768
        let w = Int((side * min(aspect, 1)).rounded()), h = Int((side / max(aspect, 1)).rounded())
        let pair = [try cache.textures.get("field0", w, h, .rg16Float, device), try cache.textures.get("field1", w, h, .rg16Float, device)]
        let stamps = Uniforms.stamps(strokes, aspect: aspect)
        // 只在末尾增加时接着上次的位移场算, 拖动画笔的开销与总笔画数无关
        let done = cache.stamps.count
        let extends = done <= stamps.count && done > 0 && zip(cache.stamps, stamps).allSatisfy { a, b in
            a.center == b.center && a.delta == b.delta && a.radius == b.radius && a.strength == b.strength && a.tool == b.tool
        }
        var start = done
        if !extends {
            start = 0
            cache.fieldIndex = 0
            try pass.run("resample", [blank, pair[0]], width: w, height: h) { $0.set(UInt32(1), 0) }
        }
        for s in stamps[start...] {
            let i = cache.fieldIndex
            try pass.run("liquifyStamp", [pair[i], pair[1 - i]], width: w, height: h) { $0.set(s, 0) }
            cache.fieldIndex = 1 - i
        }
        cache.stamps = stamps
        return pair[cache.fieldIndex]
    }

    private func curveTexture(_ e: Edit) throws -> MTLTexture {
        func table(_ points: [Edit.CurvePoint]) -> [Float] {
            var out = [Float](repeating: 0, count: 256)
            let flat = points.flatMap { [$0.x, $0.y] }
            df_curve(flat, UInt32(points.count), &out, 256)
            return out
        }
        let master = table(e.curve), channels = [e.curveR, e.curveG, e.curveB].map(table)
        var rgba = [Float](repeating: 1, count: 1024)
        for i in 0..<256 {
            let x = min(max(master[i], 0), 1) * 255
            let j = min(Int(x), 254)
            for c in 0..<3 { rgba[i * 4 + c] = channels[c][j] + (channels[c][j + 1] - channels[c][j]) * (x - Float(j)) }
        }
        return try makeTable(device, rgba, 256, 1)
    }

    // MARK: - 用户 LUT

    private struct LUT { let texture: MTLTexture; let size: Int; let lo, hi: SIMD3<Float> }
    private static let lutDirectory = Catalog.supportDirectory.appending(path: "LUTs", directoryHint: .isDirectory)

    static func loadUserLUTs() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: lutDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "cube" }.map { $0.deletingPathExtension().lastPathComponent }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// 校验后复制进应用目录, 返回名字。同名覆盖。
    static func importLUT(_ url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        _ = try parseCube(data)
        try FileManager.default.createDirectory(at: lutDirectory, withIntermediateDirectories: true)
        let name = url.deletingPathExtension().lastPathComponent
        try data.write(to: lutDirectory.appending(path: name + ".cube"), options: .atomic)
        shared.encodeQueue.async {
            shared.luts[name] = nil
            // 同名重新导入时, 正打开的照片要换上新的
            Task { @MainActor in EditSession.current?.lutChanged(name) }
            // 排在换掉旧表之后, 重新生成的缩略图才是新效果
            Task {
                do { try await Catalog.shared.lutReplaced(name) } catch { log.error("LUT \(name, privacy: .public) 的缩略图未能更新: \(error.localizedDescription, privacy: .public)") }
            }
        }
        return name
    }

    private static func parseCube(_ data: Data) throws -> (values: [Float], size: Int, lo: SIMD3<Float>, hi: SIMD3<Float>) {
        var size: UInt32 = 0
        var d = [Float](repeating: 0, count: 6)
        var message: UnsafeMutablePointer<CChar>?
        guard let p = df_cube_parse(String(decoding: data, as: UTF8.self), &size, &d, &message) else {
            defer { df_string_free(message) }
            throw RendererError.resource("LUT — " + (message.map { String(cString: $0) } ?? "格式无法识别"))
        }
        let count = Int(size) * Int(size) * Int(size) * 4
        defer { df_floats_free(p, UInt64(count)) }
        return (Array(UnsafeBufferPointer(start: p, count: count)), Int(size), SIMD3(d[0], d[1], d[2]), SIMD3(d[3], d[4], d[5]))
    }

    private func userLUT(_ name: String) -> LUT? {
        if let hit = luts[name] { return hit }
        do {
            let cube = try Self.parseCube(Data(contentsOf: Self.lutDirectory.appending(path: name + ".cube")))
            let entry = LUT(texture: try makeTable(device, cube.values, cube.size, cube.size, cube.size), size: cube.size, lo: cube.lo, hi: cube.hi)
            luts[name] = entry
            return entry
        } catch {
            // LUT 文件被删时照片仍要能显示
            Self.log.error("LUT \(name, privacy: .public) 不可用: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
