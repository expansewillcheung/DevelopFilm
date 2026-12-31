import CoreML
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import os

/// 限制并发的异步闸门。被取消的等待者会立即放行并由调用方检查取消。
actor Gate {
    private var free: Int
    private var waiters: [(UUID, CheckedContinuation<Void, Never>)] = []
    init(_ n: Int) { free = max(1, n) }

    private func enter(_ id: UUID) async {
        if free > 0 { free -= 1; return }
        await withCheckedContinuation { waiters.append((id, $0)) }
    }
    private func leave() {
        // 后进先出: 快速滚动时先满足当前可见的请求
        if let w = waiters.popLast() { w.1.resume() } else { free += 1 }
    }
    func run<T>(_ body: @Sendable () async throws -> T) async throws -> T {
        await enter(UUID())
        defer { leave() }
        try Task.checkCancellation()
        return try await body()
    }
}

enum ImageSupport {
    static let linear2020 = CGColorSpace(name: CGColorSpace.linearITUR_2020)!
    static let extendedLinear2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// GPU 纹理边长上限
    static let maxEdge = 16384

    /// 超过上限的图缩到能放进一张纹理; 其余原样返回
    static func fit(_ im: CIImage) -> CIImage {
        let long = max(im.extent.width, im.extent.height)
        guard long > CGFloat(maxEdge) else { return im }
        let k = CGFloat(maxEdge - 2) / long
        // 先向外延伸边缘再缩小: 否则最外一圈会混进画面外的透明像素, 略微变暗或变亮
        let small = im.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        let e = im.extent.applying(CGAffineTransform(scaleX: k, y: k))
        return small.cropped(to: CGRect(x: e.minX.rounded(.up), y: e.minY.rounded(.up), width: max(1, e.width.rounded(.down)), height: max(1, e.height.rounded(.down))))
    }

    static func isRaw(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension.lowercased())?.conforms(to: .rawImage) ?? false
    }

    /// ImageIO 解码 (已摆正)。embedded = true 时优先用内嵌预览, 速度快一个数量级。
    static func thumbnail(_ url: URL, pixel: Int, embedded: Bool = true) -> CGImage? {
        if embedded, ["cr3", "cr2"].contains(url.pathExtension.lowercased()), let im = CanonRaw.thumbnail(url, pixel: pixel) { return im }
        return systemThumbnail(url, pixel: pixel, embedded: embedded)
    }

    static func systemThumbnail(_ url: URL, pixel: Int, embedded: Bool = true) -> CGImage? {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(s, CGImageSourceGetPrimaryImageIndex(s), [
            embedded ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: pixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// RAW 9 与部分 Vision 模型只能在神经引擎上运行 (虚拟机里没有)
    static let hasNeuralEngine = MLComputeDevice.allComputeDevices.contains { if case .neuralEngine = $0 { true } else { false } }

    /// CIContext 写入 Metal 纹理时首行对应图像顶部还是底部。实测一次, 不依赖文档含糊之处。
    private static let topDown: Bool = {
        let r = Renderer.shared
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 2, mipmapped: false)
        d.storageMode = .shared
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let t = r.device.makeTexture(descriptor: d) else { return true }
        let top = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 1, width: 1, height: 1))
        let image = top.composited(over: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 2)))
        guard let cb = r.queue.makeCommandBuffer() else { return true }
        r.ciContext.render(image, to: t, commandBuffer: cb, bounds: CGRect(x: 0, y: 0, width: 1, height: 2), colorSpace: linear2020)
        cb.commit()
        cb.waitUntilCompleted()
        var px = [UInt16](repeating: 0, count: 4)
        t.getBytes(&px, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return Float(Float16(bitPattern: px[0])) > 0.5
    }()

    /// 解码专用的 Core Image 上下文。解一张 RAW 会留下几百 MB 的工作缓冲, clearCaches() 不会归还,
    /// 只有释放整个上下文才行; 因此闲置几秒后丢弃, 下次用时重建 (约 1 毫秒)。
    private final class DecodeContext: @unchecked Sendable {
        private let lock = NSLock()
        private var context: CIContext?
        private var users = 0
        private var generation = 0
        private let queue: DispatchQueue
        private let commands: MTLCommandQueue
        init(_ name: String, _ commands: MTLCommandQueue) { queue = DispatchQueue(label: "DevelopFilm.decode." + name); self.commands = commands }

        /// 在自己的线程上编码, 不占 Swift 并发的线程: RAW 9 编码要一秒多, 途中还要等系统在并发线程上完成的工作;
        /// 几个线程都堵在同一个上下文的锁上时, 那份工作排不上, 整个程序会永久卡死。
        /// 同一上下文本来就只能逐个编码, 排队不会变慢; 还没轮到的可以随时取消。
        /// 成功返回后, 调用方等 GPU 完成再 release()。
        func encode(_ body: @escaping (CIContext, MTLCommandBuffer) -> Void) async throws -> MTLCommandBuffer {
            let state = OSAllocatedUnfairLock<CheckedContinuation<MTLCommandBuffer, Error>?>(uncheckedState: nil)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { c in
                    state.withLockUnchecked { $0 = c }
                    // 取消可能发生在登记之前
                    if Task.isCancelled { state.withLockUnchecked { let c = $0; $0 = nil; return c }?.resume(throwing: CancellationError()); return }
                    queue.async { [self] in
                        guard let c = state.withLockUnchecked({ let c = $0; $0 = nil; return c }) else { return }
                        let context = acquire()
                        let r = Result {
                            guard let cb = commands.makeCommandBuffer() else { throw CatalogError(message: "Metal 命令缓冲不可用") }
                            autoreleasepool { body(context, cb) }
                            return cb
                        }
                        if case .failure = r { release() }
                        c.resume(with: r)
                    }
                }
            } onCancel: {
                state.withLockUnchecked { let c = $0; $0 = nil; return c }?.resume(throwing: CancellationError())
            }
        }

        private func acquire() -> CIContext {
            lock.withLock {
                users += 1
                generation += 1
                if let context { return context }
                let c = CIContext(mtlCommandQueue: commands, options: [
                    .workingColorSpace: extendedLinear2020, .workingFormat: CIFormat.RGBAh.rawValue, .cacheIntermediates: false, .name: "decode",
                ])
                context = c
                return c
            }
        }
        func release(after delay: Double = 4) {
            let g = lock.withLock { users -= 1; return generation }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [self] in
                lock.withLock { if users == 0, generation == g { context = nil } }
            }
        }
        func drop() { lock.withLock { if users == 0 { context = nil } } }
    }
    /// RAW 用单独的命令队列: 同一队列按提交顺序执行, 解码要等神经网络, 会把画面渲染一起堵住半秒以上
    private static let rawDecoding = DecodeContext("raw", Renderer.shared.device.makeCommandQueue() ?? Renderer.shared.queue)
    /// 内嵌预览与普通图片另用一个上下文, 不必排在 RAW 后面等
    private static let imageDecoding = DecodeContext("image", Renderer.shared.queue)
    static func dropDecodeContext() { rawDecoding.drop(); imageDecoding.drop() }

    /// 渲染成线性 Rec.2020 的私有纹理, 首行 = 图像顶部。
    static func texture(from image: CIImage, raw: Bool = false) async throws -> MTLTexture {
        let r = Renderer.shared
        let e = image.extent.integral
        guard e.width >= 1, e.height >= 1, Int(max(e.width, e.height)) <= maxEdge else { throw CatalogError(message: "图像尺寸无效或超过 \(maxEdge) 像素") }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: Int(e.width), height: Int(e.height), mipmapped: false)
        d.storageMode = .private
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let t = r.device.makeTexture(descriptor: d) else { throw CatalogError(message: "显存不足") }
        let decoding = raw ? rawDecoding : imageDecoding
        let cb = try await decoding.encode { context, cb in
            var im = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            if !topDown { im = im.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: e.height)) }
            context.render(im, to: t, commandBuffer: cb, bounds: CGRect(origin: .zero, size: e.size), colorSpace: extendedLinear2020)
        }
        defer { decoding.release() }
        try await finish(cb)
        return t
    }

    static func finish(_ cb: MTLCommandBuffer) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            cb.addCompletedHandler { b in
                if let e = b.error { c.resume(throwing: e) } else { c.resume() }
            }
            cb.commit()
        }
    }

    /// 渲染结果 (rgba16Float, 线性 Display P3, 首行为顶) → 8 位 Display P3 CGImage。
    static func cgImage(displayP3 t: MTLTexture) async throws -> CGImage {
        let r = Renderer.shared
        let row = (t.width * 8 + 255) & ~255
        guard let buf = r.device.makeBuffer(length: row * t.height, options: .storageModeShared), let cb = r.queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else {
            throw CatalogError(message: "显存不足")
        }
        blit.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: t.width, height: t.height, depth: 1),
                  to: buf, destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * t.height)
        blit.endEncoding()
        try await finish(cb)
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        guard let provider = CGDataProvider(data: Data(bytes: buf.contents(), count: buf.length) as CFData),
              let wide = CGImage(width: t.width, height: t.height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: row,
                                 space: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let out = resized(wide, to: CGSize(width: t.width, height: t.height)) else { throw CatalogError(message: "无法生成预览图") }
        return out
    }

    static func resized(_ image: CGImage, to size: CGSize, space: CGColorSpace? = nil) -> CGImage? {
        guard let c = bitmap(Int(size.width), Int(size.height), space ?? displayP3) else { return nil }
        c.interpolationQuality = .high
        c.draw(image, in: CGRect(origin: .zero, size: size))
        return c.makeImage()
    }

    static func bitmap(_ w: Int, _ h: Int, _ space: CGColorSpace) -> CGContext? {
        CGContext(data: nil, width: max(1, w), height: max(1, h), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    /// 供 Vision 使用的 sRGB 图。直接取自解码纹理, 因此坐标与渲染画面严格一致。
    static func visionImage(_ s: RenderSource, longEdge: Int) async throws -> CGImage {
        let a = try await Renderer.shared.analysisPixels(s, longEdge: longEdge)
        var bytes = [UInt8](repeating: 255, count: a.width * a.height * 4)
        // Rec.2020 → sRGB 原色
        let m: [Float] = [1.6605, -0.5876, -0.0728, -0.1246, 1.1329, -0.0083, -0.0182, -0.1006, 1.1187]
        let gamma = (0...4096).map { i -> UInt8 in UInt8((pow(Float(i) / 4096, 1 / 2.2) * 255).rounded()) }
        let raw = s.isRaw
        for i in 0..<(a.width * a.height) {
            let r = a.pixels[i * 4], g = a.pixels[i * 4 + 1], b = a.pixels[i * 4 + 2]
            for c in 0..<3 {
                var v = max(0, m[c * 3] * r + m[c * 3 + 1] * g + m[c * 3 + 2] * b)
                // 识别用图压一点黑位: 灰雾会让暗处的小脸漏检; 成片不受影响
                if raw { v = max(0, v - 0.0037); v = v * 1.3 / (v + 0.3) } // 简单压高光, 避免亮部人脸溢出
                bytes[i * 4 + c] = gamma[Int(min(1, v.isFinite ? v : 0) * 4096)]
            }
        }
        let made: CGImage? = bytes.withUnsafeMutableBytes { p in
            CGContext(data: p.baseAddress, width: a.width, height: a.height, bitsPerComponent: 8, bytesPerRow: a.width * 4, space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }
        guard let made else { throw CatalogError(message: "无法生成分析图") }
        return made
    }
}
