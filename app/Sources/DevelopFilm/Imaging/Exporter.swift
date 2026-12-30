import CoreImage
import Foundation
import ImageIO

struct ExportOptions: Codable, Hashable, Sendable {
    enum Format: String, Codable, Sendable, CaseIterable, Identifiable {
        case jpeg, heif, tiff16, png, original
        var id: String { rawValue }
        var title: String {
            switch self { case .jpeg: "JPEG"; case .heif: "HEIF"; case .tiff16: "TIFF 16 位"; case .png: "PNG"; case .original: "原始文件" }
        }
        var ext: String {
            switch self { case .jpeg: "jpg"; case .heif: "heic"; case .tiff16: "tif"; case .png: "png"; case .original: "" }
        }
        var hasQuality: Bool { self == .jpeg || self == .heif }
    }
    enum Space: String, Codable, Sendable, CaseIterable, Identifiable {
        case sRGB, displayP3
        var id: String { rawValue }
        var title: String { self == .sRGB ? "sRGB" : "Display P3" }
        var cg: CGColorSpace { self == .sRGB ? ImageSupport.sRGB : ImageSupport.displayP3 }
    }
    var format = Format.jpeg
    var quality = 0.92
    /// nil = 原始尺寸
    var longEdge: Int? = nil
    var colorSpace = Space.displayP3
    var keepMetadata = true
    var keepLocation = false
    var suffix = ""
    /// 仅 HEIF
    var bitDepth10 = true
}

struct ExportFailure: Error, Hashable, Sendable { let name: String; let reason: String }

final class Exporter: Sendable {
    static let shared = Exporter()

    func export(_ ids: [Int64], options o: ExportOptions, to folder: URL, progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async -> [ExportFailure] {
        // 先确认能写入, 免得逐张渲染完才全部失败
        guard FileManager.default.isWritableFile(atPath: folder.path(percentEncoded: false)) else {
            return [ExportFailure(name: folder.lastPathComponent, reason: "文件夹不存在或没有写入权限, 没有导出任何照片。")]
        }
        var failures: [ExportFailure] = []
        // 渲染逐张进行, 单张全尺寸已占满 GPU。能重叠的是前后两步: 提前解码下一张, 同时编码上一张。
        // 各最多一张, 内存占用有上限, 文件也按顺序写出
        var writing: (name: String, task: Task<Void, Error>)?
        func finishWriting() async {
            guard let w = writing else { return }
            writing = nil
            do { try await w.task.value } catch { failures.append(ExportFailure(name: w.name, reason: error.localizedDescription)) }
        }
        let overlap = o.format != .original && ProcessInfo.processInfo.physicalMemory > 12 << 30
        var ahead: Task<Loaded, Error>?
        defer { ahead?.cancel() }
        for (i, id) in ids.enumerated() {
            if Task.isCancelled { break }
            await progress(i, ids.count)
            var name = "#\(id)"
            // 前后两张分在两个队里才能同时解码, 而且总给用户点开照片留一个名额
            let loading = ahead ?? Task { try await Self.load(id, o, yielding: false) }
            ahead = overlap && i + 1 < ids.count ? Task { [next = ids[i + 1]] in try await Self.load(next, o, yielding: i % 2 == 0) } : nil
            do {
                name = try await Catalog.shared.detail(id)?.name ?? name
                let photo = try await withTaskCancellationHandler { try await loading.value } onCancel: { loading.cancel() }
                let write = try await prepare(photo, o, folder)
                await finishWriting()
                writing = (name, Task.detached(priority: .userInitiated) { try write() })
            } catch is CancellationError { break } catch {
                await finishWriting()
                failures.append(ExportFailure(name: name, reason: error.localizedDescription))
            }
        }
        await finishWriting()
        await progress(ids.count, ids.count)
        return failures
    }

    /// 超过 GPU 上限、只能缩小导出的张数
    static func oversized(_ ids: [Int64], _ o: ExportOptions) async -> Int {
        guard o.format != .original, (o.longEdge ?? .max) > ImageSupport.maxEdge else { return 0 }
        var n = 0
        for id in ids {
            guard let c = await LibraryStore.shared.cell(id), max(c.width, c.height) > ImageSupport.maxEdge, let e = try? await Catalog.shared.edit(for: id) else { continue }
            let out = Geometry(source: CGSize(width: c.width, height: c.height), crop: e.crop).output
            if max(out.width, out.height) > CGFloat(ImageSupport.maxEdge) { n += 1 }
        }
        return n
    }

    private struct Loaded: Sendable { let detail: AssetDetail; let edit: Edit; let source: RenderSource? }

    private static func load(_ id: Int64, _ o: ExportOptions, yielding: Bool) async throws -> Loaded {
        guard let d = try await Catalog.shared.detail(id) else { throw CatalogError(message: "照片已不在图库中") }
        if o.format == .original { return Loaded(detail: d, edit: .neutral, source: nil) }
        let edit = try await Catalog.shared.edit(for: id)
        return Loaded(detail: d, edit: edit, source: try await RawDecoder.shared.source(id: id, path: d.path, edit: edit, maxPixel: nil, yielding: yielding))
    }

    /// 渲染, 返回编码与写文件的那一步
    private func prepare(_ p: Loaded, _ o: ExportOptions, _ folder: URL) async throws -> @Sendable () throws -> Void {
        let d = p.detail
        let stem = d.url.deletingPathExtension().lastPathComponent + o.suffix.replacing("/", with: "-")
        guard let source = p.source else {
            return { try FileManager.default.copyItem(at: d.url, to: Self.unique(folder, stem, d.url.pathExtension)) }
        }
        let ext = o.format.ext
        let image = try await Renderer.shared.renderFull(source, edit: p.edit, longEdge: o.longEdge.map { CGFloat($0) }, progress: { _ in })
            .settingProperties(Self.metadata(d.url, o))

        return {
            // 先写临时文件再改名, 中断时不留下半张图
            let temp = folder.appending(path: ".\(UUID().uuidString).\(ext)")
            defer { try? FileManager.default.removeItem(at: temp) }
            let ctx = Renderer.shared.ciContext
            let space = o.colorSpace.cg
            let q: [CIImageRepresentationOption: Any] = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): min(1, max(0, o.quality))]
            switch o.format {
            case .jpeg: try ctx.writeJPEGRepresentation(of: image, to: temp, colorSpace: space, options: q)
            case .heif:
                if o.bitDepth10 { try ctx.writeHEIF10Representation(of: image, to: temp, colorSpace: space, options: q) }
                else { try ctx.writeHEIFRepresentation(of: image, to: temp, format: .RGBA8, colorSpace: space, options: q) }
            case .tiff16: try ctx.writeTIFFRepresentation(of: image, to: temp, format: .RGBA16, colorSpace: space, options: [:])
            case .png: try ctx.writePNGRepresentation(of: image, to: temp, format: .RGBA8, colorSpace: space, options: [:])
            case .original: break
            }
            try FileManager.default.moveItem(at: temp, to: Self.unique(folder, stem, ext))
        }
    }

    private static func unique(_ folder: URL, _ stem: String, _ ext: String) -> URL {
        var n = 0
        while true {
            let u = folder.appending(path: n == 0 ? "\(stem).\(ext)" : "\(stem)-\(n).\(ext)")
            if !FileManager.default.fileExists(atPath: u.path(percentEncoded: false)) { return u }
            n += 1
        }
    }

    static func metadata(_ url: URL, _ o: ExportOptions) -> [AnyHashable: Any] {
        guard o.keepMetadata, let s = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(s, CGImageSourceGetPrimaryImageIndex(s), nil) as? [String: Any] else { return [:] }
        var out: [String: Any] = [kCGImagePropertyOrientation as String: 1]
        // 白名单: 厂商私有块里可能有序列号, 尺寸类字段也已失效
        if var exif = p[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            for k in [kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension, kCGImagePropertyExifMakerNote, kCGImagePropertyExifBodySerialNumber, kCGImagePropertyExifLensSerialNumber, kCGImagePropertyExifColorSpace, kCGImagePropertyExifCFAPattern] {
                exif[k as String] = nil
            }
            out[kCGImagePropertyExifDictionary as String] = exif
        }
        if var tiff = p[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            for k in [kCGImagePropertyTIFFOrientation, kCGImagePropertyTIFFCompression, kCGImagePropertyTIFFPhotometricInterpretation, kCGImagePropertyTIFFXResolution, kCGImagePropertyTIFFYResolution] { tiff[k as String] = nil }
            tiff[kCGImagePropertyTIFFSoftware as String] = "DevelopFilm"
            out[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var iptc = p[kCGImagePropertyIPTCDictionary as String] as? [String: Any] {
            // 地点不只在 GPS 里: 不少相机与看图软件会把城市、街道写进 IPTC
            if !o.keepLocation {
                for k in [kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCProvinceState, kCGImagePropertyIPTCCountryPrimaryLocationCode,
                          kCGImagePropertyIPTCCountryPrimaryLocationName, kCGImagePropertyIPTCContentLocationCode, kCGImagePropertyIPTCContentLocationName, kCGImagePropertyIPTCExtLocationCreated, kCGImagePropertyIPTCExtLocationShown] { iptc[k as String] = nil }
            }
            out[kCGImagePropertyIPTCDictionary as String] = iptc
        }
        if o.keepLocation, let gps = p[kCGImagePropertyGPSDictionary as String] { out[kCGImagePropertyGPSDictionary as String] = gps }
        return out
    }
}
