import CoreImage
import Foundation
import ImageIO
import Metal
import ObjectiveC
import UniformTypeIdentifiers
import os

/// RAW / JPEG / HEIF → 线性 Rec.2020 纹理。RAW 显式使用 Apple RAW 9 (Core ML 去马赛克 + 降噪)。
final class RawDecoder: @unchecked Sendable {
    static let shared = RawDecoder()
    private static let log = Logger(subsystem: "DevelopFilm", category: "decode")

    struct Info: Sendable { var decoder: String; var kelvin: Float?; var tint: Float? }
    enum ResourceStatus: Sendable, Equatable { case ready, downloading, unavailable(String), unknown }

    private struct Key: Hashable { let id: Int64; let path: String; let pixel: Int; let denoise: Edit.Denoise; var noise: Float { denoise.noise }; var color: Float { denoise.color } }
    private struct Entry { let source: RenderSource; let decoder: CIRAWDecoderVersion?; let bytes: Int; var used: UInt64 }

    private let lock = NSLock()
    private var cache: [Key: Entry] = [:]
    private final class Job { var task: Task<RenderSource, Error>!; var waiters = 0 }
    private var inflight: [Key: Job] = [:]
    private var infos: [String: Info] = [:]
    private var clock: UInt64 = 0
    private var prefetching: [Int64: Task<Void, Never>] = [:]
    /// 按机型记录 RAW 9 资源的就绪情况 (模型不随系统附带, 需联网下载一次)
    private var resources: [String: Task<Bool, Never>] = [:]
    private var lastFailure: [String: Date] = [:]
    private var status = ResourceStatus.unknown
    /// 交互解码与预取分开排队, 预取不会挡住用户点开的照片
    private let interactive = Gate(2)
    private let background = Gate(1)
    private let budget = min(Int(ProcessInfo.processInfo.physicalMemory / 10), 3 << 30)

    static var rawResourcesStatus: ResourceStatus { shared.lock.withLock { shared.status } }

    // MARK: 公开接口

    func sources(id: Int64, path: String, edit: Edit, maxPixel: CGFloat?) -> AsyncThrowingStream<RenderSource, Error> {
        AsyncThrowingStream { out in
            let task = Task {
                do {
                    let key = self.key(id, path, edit, maxPixel)
                    if let hit = self.lookup(key) {
                        out.yield(hit)
                    } else {
                        self.dropPrefetches(except: id)
                        async let decode = self.source(id: id, path: path, edit: edit, maxPixel: maxPixel)
                        // 编辑过的照片也先给预览: 渲染器会把相机 JPEG 逆映射回场景光再套用编辑
                        if let p = try? await self.preview(URL(fileURLWithPath: path), pixel: min(Int(maxPixel ?? 2560), 2560), jpeg: key.pixel > 2560 && ["jpg", "jpeg"].contains((path as NSString).pathExtension.lowercased())), !Task.isCancelled { out.yield(p) }
                        out.yield(try await decode)
                    }
                    out.finish()
                } catch { out.finish(throwing: error) }
            }
            out.onTermination = { _ in task.cancel() }
        }
    }

    /// yielding: 排到预取的队里, 不占用户点开照片时要用的名额
    func source(id: Int64, path: String, edit: Edit, maxPixel: CGFloat?, yielding: Bool = false) async throws -> RenderSource {
        let s = try await load(key(id, path, edit, maxPixel), gate: yielding ? background : interactive)
        if edit.needsPeople { await prepareRetouch(s, id: id) }
        if edit.lighting.needsRelief { await prepareRelief(s, id: id) }
        return s
    }

    func prefetch(_ items: [(id: Int64, path: String)], maxPixel: CGFloat) {
        let wanted = Set(items.map(\.id))
        // 取消会当场执行 load 里的取消回调, 它也要拿这把锁; 必须放开锁再取消, 否则主线程死锁
        let stale = lock.withLock { () -> [Task<Void, Never>] in
            let old = prefetching.filter { !wanted.contains($0.key) }
            old.keys.forEach { prefetching[$0] = nil }
            return Array(old.values)
        }
        stale.forEach { $0.cancel() }
        lock.withLock {
            for i in items where prefetching[i.id] == nil {
                prefetching[i.id] = Task(priority: .utility) { [self] in
                    let edit = (try? await Catalog.shared.edit(for: i.id)) ?? .neutral
                    if !Task.isCancelled { _ = try? await load(key(i.id, i.path, edit, maxPixel), gate: background) }
                    lock.withLock { prefetching[i.id] = nil }
                }
            }
        }
    }

    /// 解码只能逐张进行: 翻到没预取过的照片时, 其余还在排队的预取要让路, 否则可能多等一整张的时间
    private func dropPrefetches(except id: Int64) {
        let stale = lock.withLock { () -> [Task<Void, Never>] in
            let old = prefetching.filter { $0.key != id }
            old.keys.forEach { prefetching[$0] = nil }
            return Array(old.values)
        }
        stale.forEach { $0.cancel() }
    }

    func info(path: String) async -> (decoder: String, kelvin: Float?, tint: Float?) {
        if let i = lock.withLock({ infos[path] }) { return (i.decoder, i.kelvin, i.tint) }
        let url = URL(fileURLWithPath: path)
        guard ImageSupport.isRaw(url), let f = CIRAWFilter(imageURL: url) else { return ("ImageIO", nil, nil) }
        let v = Self.preferred(f.supportedDecoderVersions).first ?? f.decoderVersion
        return (Self.label(v), f.neutralTemperature, f.neutralTint)
    }

    func trimCaches() {
        let running = lock.withLock { () -> [Task<Void, Never>] in
            cache.removeAll()
            defer { prefetching.removeAll() }
            return Array(prefetching.values)
        }
        running.forEach { $0.cancel() }
        Renderer.shared.ciContext.clearCaches()
        ImageSupport.dropDecodeContext()
    }

    // MARK: 解码

    private func key(_ id: Int64, _ path: String, _ e: Edit, _ maxPixel: CGFloat?) -> Key {
        // 尺寸按 512 分档, 窗口微调不会触发重新解码
        Key(id: id, path: path, pixel: maxPixel.map { Int(($0 / 512).rounded(.up)) * 512 } ?? 0, denoise: e.denoise)
    }

    private func lookup(_ k: Key) -> RenderSource? {
        lock.withLock {
            clock += 1
            // 已有更大的解码可以直接复用, 但不拿全尺寸图来画小预览
            let hit = cache.first { c, _ in
                c.id == k.id && c.path == k.path && c.denoise == k.denoise && (c.pixel == k.pixel || (k.pixel > 0 && c.pixel > k.pixel && c.pixel <= k.pixel * 2))
            }
            guard let hit else { return nil }
            cache[hit.key]?.used = clock
            return hit.value.source
        }
    }

    private func load(_ k: Key, gate: Gate) async throws -> RenderSource {
        if let s = lookup(k) { return s }
        let job = lock.withLock { () -> Job in
            if let j = inflight[k] { j.waiters += 1; return j }
            let j = Job()
            j.waiters = 1
            j.task = Task { [self] in
                defer { lock.withLock { if inflight[k] === j { inflight[k] = nil } } }
                let (s, v) = try await gate.run { try await self.decode(k) }
                let bytes = s.texture.width * s.texture.height * 8
                lock.withLock {
                    clock += 1
                    cache[k] = Entry(source: s, decoder: v, bytes: bytes, used: clock)
                    var total = cache.values.reduce(0) { $0 + $1.bytes }
                    while total > budget, cache.count > 1, let old = cache.min(by: { $0.value.used < $1.value.used }), old.key != k {
                        total -= old.value.bytes
                        cache[old.key] = nil
                    }
                }
                return s
            }
            inflight[k] = j
            return j
        }
        // 没人再等时取消, 快速翻页不会积压过时的解码
        return try await withTaskCancellationHandler { try await job.task.value } onCancel: {
            let last = lock.withLock { () -> Bool in
                job.waiters -= 1
                guard job.waiters == 0 else { return false }
                if inflight[k] === job { inflight[k] = nil }
                return true
            }
            if last { job.task.cancel() }
        }
    }

    private func decode(_ k: Key) async throws -> (RenderSource, CIRAWDecoderVersion?) {
        let url = URL(fileURLWithPath: k.path)
        guard FileManager.default.isReadableFile(atPath: k.path) else { throw CatalogError(message: "找不到原文件: \(k.path)\n\n若照片换了位置, 可用「文件 › 查找丢失的照片…」找回; 若在外接硬盘上, 请先连接硬盘。") }
        guard ImageSupport.isRaw(url) else { return (try await decodeImage(url, k), nil) }
        guard let probe = CIRAWFilter(imageURL: url) else { throw CatalogError(message: "系统不支持此 RAW 格式: \(url.lastPathComponent)") }
        var last: Error = CatalogError(message: "RAW 解码失败: \(url.lastPathComponent)")
        let versions = Self.preferred(probe.supportedDecoderVersions)
        // 依次尝试: RAW 9 资源缺失或显存不足时, 渲染阶段才会失败, 因此回退必须包住实际渲染
        // 神经引擎偶尔一时载入失败 (例如另一个程序正在编译同一模型); 先重试一次, 免得同一批照片混用两代解码器
        var pending = versions.isEmpty ? [probe.decoderVersion] : versions, retried = false
        var spare: CIRAWFilter? = probe // 建一个滤镜要解析整个文件头 (约 40 毫秒), 第一次尝试直接用它
        while !pending.isEmpty {
            let v = pending.removeFirst()
            if Self.isRAW9(v), await !ensureResources(probe, version: v) { spare = nil; continue }
            do {
                let start = ContinuousClock.now
                guard let f = spare ?? CIRAWFilter(imageURL: url) else { throw last }
                spare = nil
                try Task.checkCancellation()
                f.decoderVersion = v
                let native = f.nativeSize
                let scale = min(1, CGFloat(k.pixel > 0 ? k.pixel : ImageSupport.maxEdge - 2) / max(native.width, native.height, 1))
                f.scaleFactor = Float(scale)
                f.isDraftModeEnabled = false
                // 场景线性: 不要苹果的影调曲线与色域映射, 那是后面胶片/显示映射的工作
                f.boostAmount = 0
                f.boostShadowAmount = 0
                // 默认值会在扣除黑电平后再减约 0.004, 约 -5.5 EV 以下全部变成负数并被截成死黑
                f.shadowBias = 0
                f.isGamutMappingEnabled = false
                f.extendedDynamicRangeAmount = 1 // 否则高于 1.0 的高光会被截掉
                if f.isLocalToneMapSupported { f.localToneMapAmount = 0 }
                if f.isLensCorrectionSupported { f.isLensCorrectionEnabled = true }
                if f.isHighlightRecoverySupported { f.isHighlightRecoveryEnabled = true }
                if k.noise > 0, f.isLuminanceNoiseReductionSupported { f.luminanceNoiseReductionAmount = Self.strength(k.noise, k.denoise.noiseScale, from: f.luminanceNoiseReductionAmount) }
                if k.color > 0, f.isColorNoiseReductionSupported { f.colorNoiseReductionAmount = Self.strength(k.color, k.denoise.colorScale, from: f.colorNoiseReductionAmount) }
                guard var image = f.outputImage, !image.extent.isInfinite, !image.extent.isEmpty else { throw last }
                if k.noise > 0, !f.isLuminanceNoiseReductionSupported { image = Self.denoise(image, k.noise) }
                if k.color > 0, !f.isColorNoiseReductionSupported { image = Self.denoiseColor(image, k.color) }
                let t = try await ImageSupport.texture(from: image, raw: true)
                if Self.isRAW9(v), try await Self.isFlat(t) { throw CatalogError(message: "解码模型不可用, 返回了纯色画面") }
                let e = image.extent
                let portrait = (e.width > e.height) != (native.width > native.height)
                let full = portrait ? CGSize(width: native.height, height: native.width) : native
                lock.withLock { infos[k.path] = Info(decoder: Self.label(v), kelvin: f.neutralTemperature, tint: f.neutralTint) }
                Self.log.info("\(url.lastPathComponent, privacy: .private) \(Self.label(v)) \(t.width)x\(t.height) \(ContinuousClock.now - start)")
                return (RenderSource(texture: t, fullSize: full, isRaw: true, faces: [], masks: nil), v)
            } catch {
                try Task.checkCancellation()
                last = error
                if Self.isRAW9(v), !retried {
                    retried = true
                    pending.insert(v, at: 0)
                    Self.log.error("\(Self.label(v)) 失败, 重试: \(error.localizedDescription)")
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                }
                Self.log.error("\(Self.label(v)) 失败, 回退: \(error.localizedDescription)")
            }
        }
        throw last
    }

    private func decodeImage(_ url: URL, _ k: Key) async throws -> RenderSource {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let size = Self.orientedSize(src) else { throw CatalogError(message: "无法读取图片: \(url.lastPathComponent)") }
        var image: CIImage?
        if k.pixel > 0, CGFloat(k.pixel) < max(size.width, size.height) {
            image = ImageSupport.thumbnail(url, pixel: k.pixel, embedded: false).map { CIImage(cgImage: $0) }
        }
        guard var im = image ?? CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { throw CatalogError(message: "无法解码图片: \(url.lastPathComponent)") }
        im = ImageSupport.fit(im)
        if k.noise > 0 { im = Self.denoise(im, k.noise) }
        if k.color > 0 { im = Self.denoiseColor(im, k.color) }
        return RenderSource(texture: try await ImageSupport.texture(from: im), fullSize: size, isRaw: false, faces: [], masks: nil)
    }

    private func preview(_ url: URL, pixel: Int, jpeg: Bool) async throws -> RenderSource? {
        let raw = ImageSupport.isRaw(url)
        // 大 JPEG 按一半尺寸解码快数倍, 先看到画面再换清晰的; 其他格式没有这条捷径
        guard raw || jpeg, let src = CGImageSourceCreateWithURL(url as CFURL, nil), let size = Self.orientedSize(src),
              raw || max(size.width, size.height) >= CGFloat(pixel) * 2,
              let cg = ImageSupport.thumbnail(url, pixel: pixel, embedded: raw), max(cg.width, cg.height) >= 800 else { return nil }
        return RenderSource(texture: try await ImageSupport.texture(from: CIImage(cgImage: cg)), fullSize: size, isRaw: false, faces: [], masks: nil)
    }

    private static func orientedSize(_ s: CGImageSource) -> CGSize? {
        guard let p = CGImageSourceCopyPropertiesAtIndex(s, CGImageSourceGetPrimaryImageIndex(s), nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Double, let h = p[kCGImagePropertyPixelHeight] as? Double, w > 0, h > 0 else { return nil }
        let o = p[kCGImagePropertyOrientation] as? Int ?? 1
        return o >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    /// 滑块为 0 时用的是解码器按感光度给出的默认强度 (ISO 6400 约 0.15), 所以要从它往上加
    static func strength(_ amount: Float, _ scale: Int, from standard: Float) -> Float {
        scale < 2 ? amount / 100 : standard + (1 - standard) * amount / 100
    }

    private static func denoise(_ im: CIImage, _ amount: Float) -> CIImage {
        im.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": amount / 100 * 0.06, "inputSharpness": 0]).cropped(to: im.extent)
    }

    /// 只模糊色度, 亮度细节原样保留: 结果 = 模糊图 - 模糊图亮度 + 原图亮度。
    /// 全程线性、不钳制, 高光与负的色差都能通过。
    private static func denoiseColor(_ im: CIImage, _ amount: Float) -> CIImage {
        let y = (0.2627, 0.6780, 0.0593)
        func matrix(_ i: CIImage, _ r: CIVector, _ g: CIVector, _ b: CIVector) -> CIImage {
            i.applyingFilter("CIColorMatrix", parameters: ["inputRVector": r, "inputGVector": g, "inputBVector": b])
        }
        let row = CIVector(x: y.0, y: y.1, z: y.2, w: 0)
        let radius = Double(amount) / 100 * max(2, max(im.extent.width, im.extent.height) / 700)
        let blurred = im.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: im.extent)
        let chroma = matrix(blurred, CIVector(x: 1 - y.0, y: -y.1, z: -y.2, w: 0), CIVector(x: -y.0, y: 1 - y.1, z: -y.2, w: 0), CIVector(x: -y.0, y: -y.1, z: 1 - y.2, w: 0))
        let half = matrix(im, row, row, row).applyingFilter("CIMix", parameters: [kCIInputBackgroundImageKey: chroma, kCIInputAmountKey: 0.5])
        return matrix(half, CIVector(x: 2, y: 0, z: 0, w: 0), CIVector(x: 0, y: 2, z: 0, w: 0), CIVector(x: 0, y: 0, z: 2, w: 0)).cropped(to: im.extent)
    }

    /// RAW 9 模型无法运行时 Core Image 不报错, 而是填满同一种颜色。真实照片总有噪声, 散布的采样点不可能完全相同。
    private static func isFlat(_ t: MTLTexture) async throws -> Bool {
        let r = Renderer.shared, n = 4
        guard t.width > 64, t.height > 64, let b = r.device.makeBuffer(length: n * n * 16, options: .storageModeShared),
              let cb = r.queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return false }
        for i in 0..<(n * n) {
            blit.copy(from: t, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: t.width * (2 * (i % n) + 1) / (2 * n), y: t.height * (2 * (i / n) + 1) / (2 * n), z: 0),
                      sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: b, destinationOffset: i * 16, destinationBytesPerRow: 16, destinationBytesPerImage: 16)
        }
        blit.endEncoding()
        try await ImageSupport.finish(cb)
        let p = b.contents()
        return (1..<(n * n)).allSatisfy { p.load(fromByteOffset: $0 * 16, as: UInt64.self) == p.load(as: UInt64.self) }
    }

    // MARK: 解码器版本

    private static func preferred(_ supported: [CIRAWDecoderVersion]) -> [CIRAWDecoderVersion] {
        [.version9, .version9DNG, .version8, .version8DNG, .version7, .version7DNG, .version6, .version6DNG]
            .filter { supported.contains($0) && (ImageSupport.hasNeuralEngine || !isRAW9($0)) }
    }
    private static func isRAW9(_ v: CIRAWDecoderVersion) -> Bool { v == .version9 || v == .version9DNG }
    private static func label(_ v: CIRAWDecoderVersion) -> String {
        switch v {
        case .version9: "Apple RAW 9"
        case .version9DNG: "Apple RAW 9 (DNG)"
        case .version8, .version8DNG: "Apple RAW 8"
        case .version7, .version7DNG: "Apple RAW 7"
        case .version6, .version6DNG: "Apple RAW 6"
        default: "Apple RAW (\(v.rawValue))"
        }
    }

    // MARK: RAW 9 资源

    /// 最多等 8 秒; 未就绪则本次用旧解码器, 下载在后台继续, 完成后清缓存, 下次打开即为 RAW 9。
    private func ensureResources(_ f: CIRAWFilter, version: CIRAWDecoderVersion) async -> Bool {
        let tiff = f.properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let model = tiff?[kCGImagePropertyTIFFModel as String] as? String ?? "?"
        let task = lock.withLock { () -> Task<Bool, Never>? in
            if let t = lastFailure[model], Date.now.timeIntervalSince(t) < 600 { return nil } // 离线时不反复等待
            if let t = resources[model] { return t }
            f.decoderVersion = version
            status = .downloading
            let t = Task { [self] in
                let error: Error? = await withCheckedContinuation { c in
                    let once = OSAllocatedUnfairLock(initialState: false)
                    _ = f.downloadResources(timeout: 300) { e in
                        if !once.withLock({ let was = $0; $0 = true; return was }) { c.resume(returning: e) }
                    }
                }
                lock.withLock {
                    if let error {
                        lastFailure[model] = .now
                        resources[model] = nil
                        status = .unavailable(error.localizedDescription)
                    } else {
                        status = .ready
                        cache = cache.filter { $0.value.decoder.map(Self.isRAW9) ?? true }
                    }
                }
                return error == nil
            }
            resources[model] = t
            return t
        }
        guard let task else { return false }
        return await withCheckedContinuation { c in
            let once = OSAllocatedUnfairLock(initialState: false)
            let done: @Sendable (Bool) -> Void = { v in
                if !once.withLock({ let was = $0; $0 = true; return was }) { c.resume(returning: v) }
            }
            Task { done(await task.value) }
            Task { try? await Task.sleep(for: .seconds(8)); done(false) }
        }
    }

    /// 预先下载所有机型的 RAW 9 资源, 便于外出离线使用。
    /// 该类方法从 macOS 27.2 才有, 用运行时查找以便用较早的 27 SDK 也能编译。
    func downloadRawResources(progress: @escaping @Sendable (Double) -> Void) async throws {
        let sel = NSSelectorFromString("downloadAllResourcesWithTimeout:completionHandler:")
        guard let m = class_getClassMethod(CIRAWFilter.self, sel) else {
            throw CatalogError(message: "批量下载需要 macOS 27.2 或更高版本; 当前系统会在首次打开各机型 RAW 时自动下载。")
        }
        typealias Fn = @convention(c) (AnyClass, Selector, TimeInterval, @escaping @convention(block) (NSError?) -> Void) -> Progress?
        let fn = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        lock.withLock { status = .downloading }
        let error: Error? = await withCheckedContinuation { c in
            let watch = OSAllocatedUnfairLock<NSKeyValueObservation?>(uncheckedState: nil)
            let p = fn(CIRAWFilter.self, sel, 1800) { e in
                watch.withLockUnchecked { $0?.invalidate(); $0 = nil }
                c.resume(returning: e)
            }
            if let p { watch.withLockUnchecked { $0 = p.observe(\.fractionCompleted) { p, _ in progress(p.fractionCompleted) } } }
        }
        lock.withLock {
            status = error.map { ResourceStatus.unavailable($0.localizedDescription) } ?? .ready
            if error == nil { lastFailure.removeAll() }
        }
        if let error { throw error }
        progress(1)
    }
}

extension Edit {
    /// 需要人脸几何或分割蒙版才能正确渲染
    var needsPeople: Bool { !beauty.isNeutral || lighting.needsRelief || masks.contains { $0.kind != .linear && $0.kind != .radial } }
}
