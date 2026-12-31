import CDFCore
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import os

/// 缩略图: 内存 → 磁盘 → 生成。文件名含编辑版本号, 编辑后自然失效, 由 LRU 清走。
final class ThumbnailService: @unchecked Sendable {
    static let shared = ThumbnailService()

    private let memory = NSCache<NSString, CGImage>()
    private let gate = Gate(max(2, ProcessInfo.processInfo.activeProcessorCount - 2))
    private let editedGate = Gate(2) // 编辑渲染要走 RAW 解码, 另行限流
    private let io = DispatchQueue(label: "DevelopFilm.thumbs.write", qos: .utility)
    private var writes = 0
    static let backlog = 256 << 20
    static func accepts(_ bytes: Int, pending: Int, isEdited: Bool) -> Bool { isEdited || pending + bytes <= backlog }
    private let pending = OSAllocatedUnfairLock(initialState: 0)
    /// 等待写盘的字节数
    var pendingBytes: Int { pending.withLock { $0 } }
    private let root = Catalog.cacheDirectory.appending(path: "thumbs", directoryHint: .isDirectory)

    init() {
        memory.totalCostLimit = min(Int(ProcessInfo.processInfo.physicalMemory / 16), 1 << 30)
    }

    var budget: UInt64 {
        get { (UserDefaults.standard.object(forKey: "cacheBudget") as? NSNumber)?.uint64Value ?? 5_000_000_000 }
        set {
            UserDefaults.standard.set(NSNumber(value: newValue), forKey: "cacheBudget")
            io.async { [self] in trim() }
        }
    }

    private func key(_ id: Int64, _ v: UInt32, _ px: Int) -> NSString { "\(id)-\(v)-\(px)" as NSString }
    private func file(_ id: Int64, _ v: UInt32, _ px: Int) -> URL { root.appending(path: "\(id & 255)/\(id)-\(v)-\(px).heic") }

    func cached(id: Int64, version: UInt32, pixel: Int) -> CGImage? { memory.object(forKey: key(id, version, pixel)) }

    /// onlyReady: 只取内存或磁盘里已有的, 不现做
    func image(id: Int64, version: UInt32, isEdited: Bool, pixel: Int, onlyReady: Bool = false) async -> CGImage? {
        let k = key(id, version, pixel)
        if let hit = memory.object(forKey: k) { return hit }
        let url = file(id, version, pixel)
        let made = try? await gate.run { () -> CGImage? in
            if let hit = self.memory.object(forKey: k) { return hit }
            return self.load(url)
        }
        if Task.isCancelled { return nil }
        if let hit = made ?? nil { return store(hit, k) }
        if onlyReady { return nil }
        let fresh = try? await (isEdited ? editedGate : gate).run { () -> CGImage? in
            guard let d = try await Catalog.shared.detail(id) else { return nil }
            let im = isEdited ? try await Self.renderEdited(id, d.path, pixel) : try await Self.generate(id, d.url, pixel)
            if let im { self.save(im, url, isEdited: isEdited) }
            return im
        }
        guard let im = fresh ?? nil else { return nil }
        return store(im, k)
    }

    func usage() async -> UInt64 {
        await withCheckedContinuation { c in io.async { c.resume(returning: df_cache_usage(Catalog.cacheDirectory.path(percentEncoded: false))) } }
    }

    /// 清空磁盘与内存缓存, 返回释放的字节数。不影响原片与编辑。
    func clear() async -> UInt64 {
        memory.removeAllObjects()
        return await withCheckedContinuation { c in io.async { c.resume(returning: UInt64(max(0, df_cache_trim(Catalog.cacheDirectory.path(percentEncoded: false), 0)))) } }
    }

    func trimMemory() { memory.removeAllObjects() }

    // MARK: -

    private func store(_ im: CGImage, _ k: NSString) -> CGImage {
        memory.setObject(im, forKey: k, cost: im.bytesPerRow * im.height)
        return im
    }

    private func load(_ url: URL) -> CGImage? {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil),
              let im = CGImageSourceCreateImageAtIndex(s, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        // LRU 按修改时间排序; 一天内用过的不重复写元数据
        if let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m.timeIntervalSinceNow < -86400 {
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: url.path(percentEncoded: false))
        }
        return im
    }

    /// 编码比生成慢十几倍, 在大图库里快速滚动时会越积越多。积压过多就不再写盘, 下次重新生成;
    /// 编辑过的要重新解码 RAW, 总是写
    private func save(_ im: CGImage, _ url: URL, isEdited: Bool) {
        let bytes = im.bytesPerRow * im.height
        guard pending.withLock({ p in
            guard Self.accepts(bytes, pending: p, isEdited: isEdited) else { return false }
            p += bytes
            return true
        }) else { return }
        io.async { [self] in
            defer { pending.withLock { $0 -= bytes } }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(d, im, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            CGImageDestinationFinalize(d)
            writes += 1
            if writes % 200 == 0 { trim() }
        }
    }

    private func trim() { _ = df_cache_trim(Catalog.cacheDirectory.path(percentEncoded: false), budget) }

    private static func generate(_ id: Int64, _ url: URL, _ pixel: Int) async throws -> CGImage? {
        // JPEG 内嵌的 EXIF 小图常带黑边, 直接从主图缩小
        guard ImageSupport.isRaw(url) else { return ImageSupport.thumbnail(url, pixel: pixel, embedded: false).flatMap(normalized) }
        if let im = ImageSupport.thumbnail(url, pixel: pixel), max(im.width, im.height) >= min(pixel, 1024) * 6 / 10 { return normalized(im) }
        // 内嵌预览太小或不存在: 走一次真正的 RAW 解码
        return try await render(try await RawDecoder.shared.source(id: id, path: url.path(percentEncoded: false), edit: .neutral, maxPixel: CGFloat(max(pixel, 1024))), .neutral, pixel)
    }

    private static func renderEdited(_ id: Int64, _ path: String, _ pixel: Int) async throws -> CGImage? {
        let e = try await Catalog.shared.edit(for: id)
        // 裁得很小时提高解码尺寸, 避免缩略图发糊
        let zoom = CGFloat(1 / max(0.25, max(e.crop.w, e.crop.h)))
        return try await render(try await RawDecoder.shared.source(id: id, path: path, edit: e, maxPixel: max(1024, CGFloat(pixel) * zoom)), e, pixel)
    }

    private static func render(_ s: RenderSource, _ e: Edit, _ pixel: Int) async throws -> CGImage? {
        let o = Geometry(source: s.fullSize, crop: e.crop).output
        let k = min(1, CGFloat(pixel) / max(o.width, o.height))
        let size = CGSize(width: max(1, (o.width * k).rounded()), height: max(1, (o.height * k).rounded()))
        let out = try await Renderer.shared.render(s, edit: e, viewport: CGRect(x: 0, y: 0, width: 1, height: 1), size: size, showFrame: false, histogram: false)
        return try await ImageSupport.cgImage(displayP3: out.texture)
    }

    /// 统一成 Display P3 8 位, 网格图层上屏时不再做色彩转换
    private static func normalized(_ im: CGImage) -> CGImage? {
        if im.colorSpace?.name == CGColorSpace.displayP3, im.bitsPerComponent == 8 { return im }
        return ImageSupport.resized(im, to: CGSize(width: im.width, height: im.height)) ?? im
    }
}
