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
    /// 原始文件: 不保留地点时, 带地点的 RAW 是否照样导出。只在本次有效, 不记住
    var rawWithLocation = false

    private enum CodingKeys: String, CodingKey { case format, quality, longEdge, colorSpace, keepMetadata, keepLocation, suffix, bitDepth10 }

    /// 预设都不带地点: 要带就自己打开开关
    static let presets: [(title: String, options: ExportOptions)] = [
        ("分享", ExportOptions(format: .jpeg, quality: 0.85, longEdge: 2048, colorSpace: .sRGB)),
        ("高质量", ExportOptions(format: .heif, quality: 0.95, longEdge: nil, colorSpace: .displayP3)),
        ("印刷 / 归档", ExportOptions(format: .tiff16, quality: 1, longEdge: nil, colorSpace: .displayP3)),
    ]

    /// 上次的选项。「保留拍摄地点」每次都要重新打开, 旧版本记下的也不沿用
    static var saved: ExportOptions {
        get {
            var o = UserDefaults.standard.data(forKey: "export.options").flatMap { try? JSONDecoder().decode(ExportOptions.self, from: $0) } ?? ExportOptions()
            o.keepLocation = false
            return o
        }
        set {
            var o = newValue
            o.keepLocation = false
            if let data = try? JSONEncoder().encode(o) { UserDefaults.standard.set(data, forKey: "export.options") }
        }
    }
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
            } catch is CancellationError where Task.isCancelled { break } catch {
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
            // 查图库而不是当前网格: 导出途中网格可能已经换了内容
            guard !Task.isCancelled, let c = try? await Catalog.shared.detail(id), max(c.width, c.height) > ImageSupport.maxEdge, let e = try? await Catalog.shared.edit(for: id) else { continue }
            let out = Geometry(source: CGSize(width: c.width, height: c.height), crop: e.crop).output
            if max(out.width, out.height) > CGFloat(ImageSupport.maxEdge) { n += 1 }
        }
        return n
    }

    /// 原始文件里带拍摄地点的照片张数, 以及其中地点在 RAW 里、去不掉的张数。读不到的文件不算, 导出时自会报告
    static func located(_ ids: [Int64]) async -> (all: Int, raw: Int) {
        await withTaskGroup(of: (Bool, Bool).self) { g in
            var n = (all: 0, raw: 0), next = ids.makeIterator()
            func add() {
                guard !Task.isCancelled, let id = next.next() else { return }
                g.addTask {
                    guard let d = try? await Catalog.shared.detail(id) else { return (false, false) }
                    if (try? PhotoLocation.isPresent(in: d.url, deep: false)) == true { return (true, d.isRaw) }
                    let twins = d.isRaw ? (try? await Catalog.shared.hiddenTwins(of: id)) ?? [] : []
                    return (twins.contains { (try? PhotoLocation.isPresent(in: $0.url, deep: false)) == true }, false)
                }
            }
            for _ in 0..<6 { add() }
            for await r in g {
                if r.0 { n.all += 1 }
                if r.1 { n.raw += 1 }
                add()
            }
            return n
        }
    }

    /// twins: 原始文件导出时一起带上的同名 JPEG
    private struct Loaded: Sendable { let detail: AssetDetail; var twins: [AssetDetail] = []; let edit: Edit; let source: RenderSource? }

    private static func load(_ id: Int64, _ o: ExportOptions, yielding: Bool) async throws -> Loaded {
        guard let d = try await Catalog.shared.detail(id) else { throw CatalogError(message: "照片已不在图库中") }
        if o.format == .original { return Loaded(detail: d, twins: d.isRaw ? try await Catalog.shared.hiddenTwins(of: id) : [], edit: .neutral, source: nil) }
        let edit = try await Catalog.shared.edit(for: id)
        return Loaded(detail: d, edit: edit, source: try await RawDecoder.shared.source(id: id, path: d.path, edit: edit, maxPixel: nil, yielding: yielding))
    }

    /// 渲染, 返回编码与写文件的那一步
    private func prepare(_ p: Loaded, _ o: ExportOptions, _ folder: URL) async throws -> @Sendable () throws -> Void {
        let d = p.detail
        let stem = d.url.deletingPathExtension().lastPathComponent + o.suffix.replacing("/", with: "-")
        guard let source = p.source else {
            return { [files = [d] + p.twins] in try Self.copyOriginals(files, o, folder, stem) }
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
            do {
                switch o.format {
                case .jpeg: try ctx.writeJPEGRepresentation(of: image, to: temp, colorSpace: space, options: q)
                case .heif:
                    if o.bitDepth10 { try ctx.writeHEIF10Representation(of: image, to: temp, colorSpace: space, options: q) }
                    else { try ctx.writeHEIFRepresentation(of: image, to: temp, format: .RGBA8, colorSpace: space, options: q) }
                case .tiff16: try ctx.writeTIFFRepresentation(of: image, to: temp, format: .RGBA16, colorSpace: space, options: [:])
                case .png: try ctx.writePNGRepresentation(of: image, to: temp, format: .RGBA8, colorSpace: space, options: [:])
                case .original: break
                }
            } catch {
                // Core Image 的错误只有一个编号, 看不出是磁盘满了
                let free = (try? FileManager.default.attributesOfFileSystem(forPath: folder.path(percentEncoded: false))[.systemFreeSize] as? Int) ?? .max
                guard free < Int(image.extent.width * image.extent.height) * 8 else { throw error }
                throw CatalogError(message: "写入失败, 磁盘空间可能不足 (剩余 \(free.formatted(.byteCount(style: .file))))。")
            }
            if !o.keepLocation, PhotoLocation.fields(temp) { throw CatalogError(message: "无法确认拍摄地点已去除, 没有导出这张照片。") }
            try FileManager.default.moveItem(at: temp, to: Self.unique(folder, stem, ext))
        }
    }

    /// 拷贝一张照片的全部源文件, 保持同名。拷贝与去除地点都在临时文件上完成, 中断或失败时不留下半个文件
    private static func copyOriginals(_ files: [AssetDetail], _ o: ExportOptions, _ folder: URL, _ stem: String) throws {
        let fm = FileManager.default
        var ready: [(temp: URL, ext: String)] = [], problems: [String] = []
        defer { for r in ready { try? fm.removeItem(at: r.temp) } }
        for f in files {
            let temp = folder.appending(path: ".\(UUID().uuidString).\(f.url.pathExtension)")
            do {
                try fm.copyItem(at: f.url, to: temp)
                // 相机里加了保护的照片拷出来是锁定的, 锁定的文件改不了名也删不掉
                try fm.setAttributes([.immutable: false], ofItemAtPath: temp.path(percentEncoded: false))
                if !o.keepLocation { try dropLocation(temp, f.isRaw, o) }
                ready.append((temp, f.url.pathExtension))
            } catch {
                try? fm.removeItem(at: temp)
                problems.append(files.count > 1 ? "\(f.name): \(error.localizedDescription)" : error.localizedDescription)
            }
        }
        var name = stem, n = 0
        while ready.contains(where: { fm.fileExists(atPath: folder.appending(path: "\(name).\($0.ext)").path(percentEncoded: false)) }) { n += 1; name = "\(stem)-\(n)" }
        for r in ready { try fm.moveItem(at: r.temp, to: folder.appending(path: "\(name).\(r.ext)")) }
        guard !problems.isEmpty else { return }
        throw CatalogError(message: problems.joined(separator: "\n") + (ready.isEmpty ? "" : "\n同一张照片的其余文件已导出。"))
    }

    private static func dropLocation(_ copy: URL, _ isRaw: Bool, _ o: ExportOptions) throws {
        guard isRaw else {
            let path = copy.path(percentEncoded: false), fm = FileManager.default
            let old = try fm.attributesOfItem(atPath: path)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            try PhotoLocation.strip(copy)
            return try fm.setAttributes(old.filter { [.posixPermissions, .modificationDate].contains($0.key) }, ofItemAtPath: path)
        }
        if o.rawWithLocation { return }
        PhotoLocation.dropAttributes(copy)
        if try PhotoLocation.isPresent(in: copy, deep: true) { throw CatalogError(message: "RAW 里有拍摄地点, 无法安全去除, 已跳过。要连同地点导出, 请打开「保留拍摄地点」。") }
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
                for k in PhotoLocation.iptcKeys { iptc[k as String] = nil }
            }
            out[kCGImagePropertyIPTCDictionary as String] = iptc
        }
        if o.keepLocation, let gps = p[kCGImagePropertyGPSDictionary as String] { out[kCGImagePropertyGPSDictionary as String] = gps }
        return out
    }
}
