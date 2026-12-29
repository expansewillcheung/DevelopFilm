import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ImportProgress: Sendable { var done: Int; var total: Int; var current: String }
struct ImportResult: Sendable { var added: Int; var skipped: Int; var failed: [String]; var batch: Int64 }

final class Importer: Sendable {
    static let shared = Importer()
    static let supportedTypes: [UTType] = [.rawImage, .jpeg, .heic, .heif, .tiff, .png, .folder]
    enum Mode: String, Sendable, CaseIterable { case reference, copy }

    /// 只读取原文件; copy 模式复制到 ~/Pictures/DevelopFilm/年/月-日, 从不覆盖已有文件。
    func importItems(_ urls: [URL], mode: Mode, progress: @escaping @MainActor @Sendable (ImportProgress) -> Void) async throws -> ImportResult {
        let files = await Task.detached { Self.expand(urls) }.value
        var items: [[String: Any]] = []
        var failed: [String] = []
        items.reserveCapacity(files.count)
        struct Read: @unchecked Sendable { let item: [String: Any]?; let name: String; let error: String? }

        try await withThrowingTaskGroup(of: Read.self) { g in
            var next = files.makeIterator()
            func add() {
                guard let u = next.next() else { return }
                g.addTask {
                    do { return Read(item: try Self.read(u, mode: mode), name: u.lastPathComponent, error: nil) } catch {
                        return Read(item: nil, name: u.lastPathComponent, error: error.localizedDescription)
                    }
                }
            }
            for _ in 0..<8 { add() }
            var done = 0
            var last = ContinuousClock.now
            while let r = try await g.next() {
                try Task.checkCancellation()
                done += 1
                if let i = r.item { items.append(i) } else { failed.append("\(r.name): \(r.error ?? "无法读取")") }
                if done == files.count || ContinuousClock.now - last > .milliseconds(80) {
                    last = .now
                    await progress(ImportProgress(done: done, total: files.count, current: r.name))
                }
                add()
            }
        }
        guard !items.isEmpty else { return ImportResult(added: 0, skipped: 0, failed: failed, batch: 0) }
        // 数据库 id 按拍摄顺序分配, 「最近添加」排序更自然
        items.sort { ($0["taken"] as! Double, $0["name"] as! String) < ($1["taken"] as! Double, $1["name"] as! String) }
        let r = try await Catalog.shared.importItems(items)
        await AnalysisQueue.shared.start()
        return ImportResult(added: r.added, skipped: r.skipped, failed: failed, batch: r.batch)
    }

    private static func supported(_ u: URL) -> Bool {
        guard let t = UTType(filenameExtension: u.pathExtension.lowercased()) else { return false }
        return supportedTypes.contains { $0 != .folder && t.conforms(to: $0) }
    }

    private static func expand(_ urls: [URL]) -> [URL] {
        var out: [URL] = []
        var seen = Set<String>()
        func add(_ u: URL) {
            let u = u.resolvingSymlinksInPath()
            if supported(u), seen.insert(u.path(percentEncoded: false)).inserted { out.append(u) }
        }
        for u in urls {
            if (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
                while let f = e?.nextObject() as? URL { add(f) }
            } else { add(u) }
        }
        return out
    }

    private static let exifDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()
    private static let exifDateZone: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ssXXX"
        return f
    }()

    /// 文件内记录的拍摄时间, 没有则为 nil
    static func captureDate(_ u: URL) -> Date? {
        guard let s = CGImageSourceCreateWithURL(u as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let p = CGImageSourceCopyPropertiesAtIndex(s, CGImageSourceGetPrimaryImageIndex(s), nil) as? [CFString: Any] else { return nil }
        return captureDate(p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:])
    }
    private static func captureDate(_ exif: [CFString: Any]) -> Date? {
        guard let d = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        let taken = (exif[kCGImagePropertyExifOffsetTimeOriginal] as? String).flatMap { exifDateZone.date(from: d + $0) } ?? exifDate.date(from: d)
        // 亚秒对连拍归组很关键
        guard let sub = exif[kCGImagePropertyExifSubsecTimeOriginal] as? String, let f = Double("0." + sub.trimmingCharacters(in: .whitespaces)) else { return taken }
        return taken?.addingTimeInterval(f)
    }

    private static func read(_ source: URL, mode: Mode) throws -> [String: Any] {
        guard let s = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let p = CGImageSourceCopyPropertiesAtIndex(s, CGImageSourceGetPrimaryImageIndex(s), nil) as? [CFString: Any] else { throw CatalogError(message: "文件损坏或格式不受支持") }
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let aux = p[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let attr = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey])

        let date = captureDate(exif) ?? attr.creationDate ?? attr.contentModificationDate ?? .now
        let url = mode == .copy ? try copy(source, date: date) : source

        var (w, h) = (p[kCGImagePropertyPixelWidth] as? Int ?? 0, p[kCGImagePropertyPixelHeight] as? Int ?? 0)
        if (p[kCGImagePropertyOrientation] as? Int ?? 1) >= 5 { swap(&w, &h) }
        var item: [String: Any] = [
            "path": url.path(percentEncoded: false), "name": url.lastPathComponent, "size": attr.fileSize ?? 0,
            "mtime": attr.contentModificationDate?.timeIntervalSince1970 ?? 0, "taken": date.timeIntervalSince1970,
            "width": w, "height": h, "raw": ImageSupport.isRaw(url),
        ]
        func set(_ k: String, _ v: Any?) {
            if let s = v as? String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)); if !t.isEmpty { item[k] = t } }
            else if let n = v as? Double, n.isFinite { item[k] = n }
        }
        set("camera", tiff[kCGImagePropertyTIFFModel])
        set("lens", exif[kCGImagePropertyExifLensModel] ?? aux[kCGImagePropertyExifAuxLensModel])
        set("iso", (exif[kCGImagePropertyExifISOSpeedRatings] as? [Double])?.first)
        set("aperture", exif[kCGImagePropertyExifFNumber])
        set("shutter", exif[kCGImagePropertyExifExposureTime])
        set("focal", exif[kCGImagePropertyExifFocalLength])
        return item
    }

    private static let copyLock = NSLock()
    private static func copy(_ u: URL, date: Date) throws -> URL {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        let dir = URL.picturesDirectory.appending(path: String(format: "DevelopFilm/%04d/%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0), directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let (stem, ext) = (u.deletingPathExtension().lastPathComponent, u.pathExtension)
        var n = 0
        while true {
            let to = dir.appending(path: n == 0 ? u.lastPathComponent : "\(stem)-\(n).\(ext)")
            // 同名且内容相同 = 重复导入同一张卡, 直接复用
            if fm.fileExists(atPath: to.path(percentEncoded: false)) {
                if fm.contentsEqual(atPath: u.path(percentEncoded: false), andPath: to.path(percentEncoded: false)) { return to }
                n += 1
                continue
            }
            do {
                try copyLock.withLock {
                    if fm.fileExists(atPath: to.path(percentEncoded: false)) { throw CocoaError(.fileWriteFileExists) }
                    try fm.copyItem(at: u, to: to)
                }
                return to
            } catch let e as CocoaError where e.code == .fileWriteFileExists { continue }
        }
    }
}
