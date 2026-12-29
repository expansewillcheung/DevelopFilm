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
        // 逐张处理: 单张全尺寸已占满 GPU, 并行只会抬高内存峰值
        for (i, id) in ids.enumerated() {
            if Task.isCancelled { break }
            await progress(i, ids.count)
            var name = "#\(id)"
            do {
                guard let d = try await Catalog.shared.detail(id) else { throw CatalogError(message: "照片已不在图库中") }
                name = d.name
                try await export(d, o, folder)
            } catch is CancellationError { break } catch { failures.append(ExportFailure(name: name, reason: error.localizedDescription)) }
        }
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

    private func export(_ d: AssetDetail, _ o: ExportOptions, _ folder: URL) async throws {
        let stem = d.url.deletingPathExtension().lastPathComponent + o.suffix.replacing("/", with: "-")
        let ext = o.format == .original ? d.url.pathExtension : o.format.ext
        if o.format == .original {
            try FileManager.default.copyItem(at: d.url, to: Self.unique(folder, stem, ext))
            return
        }
        let edit = try await Catalog.shared.edit(for: d.id)
        let source = try await RawDecoder.shared.source(id: d.id, path: d.path, edit: edit, maxPixel: nil)
        let image = try await Renderer.shared.renderFull(source, edit: edit, longEdge: o.longEdge.map { CGFloat($0) }, progress: { _ in })
            .settingProperties(Self.metadata(d.url, o))

        // 先写临时文件再改名, 中断时不留下半张图
        let temp = folder.appending(path: ".\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let ctx = Renderer.shared.ciContext
        let space = o.colorSpace.cg
        let q: [CIImageRepresentationOption: Any] = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): min(1, max(0, o.quality))]
        try await Task.detached(priority: .userInitiated) {
            switch o.format {
            case .jpeg: try ctx.writeJPEGRepresentation(of: image, to: temp, colorSpace: space, options: q)
            case .heif:
                if o.bitDepth10 { try ctx.writeHEIF10Representation(of: image, to: temp, colorSpace: space, options: q) }
                else { try ctx.writeHEIFRepresentation(of: image, to: temp, format: .RGBA8, colorSpace: space, options: q) }
            case .tiff16: try ctx.writeTIFFRepresentation(of: image, to: temp, format: .RGBA16, colorSpace: space, options: [:])
            case .png: try ctx.writePNGRepresentation(of: image, to: temp, format: .RGBA8, colorSpace: space, options: [:])
            case .original: break
            }
        }.value
        try FileManager.default.moveItem(at: temp, to: Self.unique(folder, stem, ext))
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
