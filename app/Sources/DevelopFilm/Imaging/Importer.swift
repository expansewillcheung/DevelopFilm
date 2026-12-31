import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ImportProgress: Sendable { var done: Int; var total: Int; var current: String }
struct ImportResult: Sendable { var added: Int; var skipped: Int; var failed: [String]; var batch: Int64; var trashed: [Int64] = [] }

final class Importer: Sendable {
    static let shared = Importer()
    static let supportedTypes: [UTType] = [.rawImage, .jpeg, .heic, .heif, .tiff, .png, .folder]
    enum Mode: String, Sendable, CaseIterable { case reference, copy }

    /// 只读取原文件; copy 模式复制到 ~/Pictures/DevelopFilm/年/月-日, 从不覆盖已有文件。
    func importItems(_ urls: [URL], mode: Mode, progress: @escaping @MainActor @Sendable (ImportProgress) -> Void) async throws -> ImportResult {
        var (files, failed) = await Task.detached { Self.expand(urls) }.value
        var items: [[String: Any]] = []
        items.reserveCapacity(files.count)
        // 同一文件夹里同名的 RAW 与 JPEG 作为一组处理, 复制后仍用同一个名字
        var groups: [[URL]] = []
        if mode == .copy {
            var at: [String: Int] = [:]
            for u in files {
                let key = u.deletingPathExtension().path(percentEncoded: false).lowercased()
                if let i = at[key] { groups[i].append(u) } else { at[key] = groups.count; groups.append([u]) }
            }
        } else { groups = files.map { [$0] } }

        try await withThrowingTaskGroup(of: [Read].self) { g in
            var next = groups.makeIterator()
            func add() {
                guard let group = next.next() else { return }
                g.addTask {
                    let read = group.map { u in
                        do { return Read(item: try Self.read(u), name: u.lastPathComponent, error: nil) } catch {
                            return Read(item: nil, name: u.lastPathComponent, error: error.localizedDescription)
                        }
                    }
                    return mode == .copy ? Self.copy(read, from: group, to: Catalog.photosDirectory) : read
                }
            }
            for _ in 0..<8 { add() }
            var done = 0
            var last = ContinuousClock.now
            while let r = try await g.next() {
                try Task.checkCancellation()
                done += r.count
                for r in r { if let i = r.item { items.append(i) } else { failed.append("\(r.name): \(r.error ?? "无法读取")") } }
                if done == files.count || ContinuousClock.now - last > .milliseconds(80) {
                    last = .now
                    await progress(ImportProgress(done: done, total: files.count, current: r.last?.name ?? ""))
                }
                add()
            }
        }
        guard !items.isEmpty else { return ImportResult(added: 0, skipped: 0, failed: failed, batch: 0) }
        // 数据库 id 按拍摄顺序分配, 「最近添加」排序更自然
        items.sort { ($0["taken"] as! Double, $0["name"] as! String) < ($1["taken"] as! Double, $1["name"] as! String) }
        let r = try await Catalog.shared.importItems(items)
        await AnalysisQueue.shared.start()
        return ImportResult(added: r.added, skipped: r.skipped, failed: failed, batch: r.batch, trashed: r.trashed)
    }

    private struct Read: @unchecked Sendable { var item: [String: Any]?; let name: String; var error: String? }

    private static func supported(_ u: URL) -> Bool {
        guard let t = UTType(filenameExtension: u.pathExtension.lowercased()) else { return false }
        return supportedTypes.contains { $0 != .folder && t.conforms(to: $0) }
    }

    /// 也返回打不开的文件夹: 里面可能有照片, 不能当作没有
    private static func expand(_ urls: [URL]) -> (files: [URL], failed: [String]) {
        var out: [URL] = []
        var failed: [String] = []
        var seen = Set<String>()
        func add(_ u: URL) {
            let u = u.resolvingSymlinksInPath()
            if supported(u), seen.insert(u.path(percentEncoded: false)).inserted { out.append(u) }
        }
        for u in urls {
            if (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) { u, error in
                    failed.append("\(u.lastPathComponent): \(error.localizedDescription)")
                    return true
                }
                while let f = e?.nextObject() as? URL { add(f) }
            } else { add(u) }
        }
        return (out, failed)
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

    /// 佳能 R6 Mark III 等机型不写 ISOSpeedRatings, 感光度只在较新的 EXIF 字段里
    static func iso(_ exif: [CFString: Any]) -> Double? {
        let v = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Double])?.first
        let rest = [kCGImagePropertyExifISOSpeed, kCGImagePropertyExifRecommendedExposureIndex, kCGImagePropertyExifStandardOutputSensitivity].lazy.compactMap { exif[$0] as? Double }
        // 65535 表示超出旧字段的范围, 真实值在新字段
        return ([v].compactMap { $0 }.filter { $0 > 0 && $0 < 65535 } + rest.filter { $0 > 0 }).first ?? v
    }

    private static func read(_ source: URL) throws -> [String: Any] {
        guard let s = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let p = CGImageSourceCopyPropertiesAtIndex(s, CGImageSourceGetPrimaryImageIndex(s), nil) as? [CFString: Any] else { throw CatalogError(message: "文件损坏或格式不受支持") }
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let aux = p[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let attr = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey])

        let date = captureDate(exif) ?? attr.creationDate ?? attr.contentModificationDate ?? .now

        var (w, h) = (p[kCGImagePropertyPixelWidth] as? Int ?? 0, p[kCGImagePropertyPixelHeight] as? Int ?? 0)
        if (p[kCGImagePropertyOrientation] as? Int ?? 1) >= 5 { swap(&w, &h) }
        var item: [String: Any] = [
            "path": source.path(percentEncoded: false), "name": source.lastPathComponent, "size": attr.fileSize ?? 0,
            "mtime": attr.contentModificationDate?.timeIntervalSince1970 ?? 0, "taken": date.timeIntervalSince1970,
            "width": w, "height": h, "raw": ImageSupport.isRaw(source),
        ]
        func set(_ k: String, _ v: Any?) {
            if let s = v as? String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)); if !t.isEmpty { item[k] = t } }
            else if let n = v as? Double, n.isFinite { item[k] = n }
        }
        set("camera", tiff[kCGImagePropertyTIFFModel])
        set("lens", exif[kCGImagePropertyExifLensModel] ?? aux[kCGImagePropertyExifAuxLensModel])
        set("iso", iso(exif))
        set("aperture", exif[kCGImagePropertyExifFNumber])
        set("shutter", exif[kCGImagePropertyExifExposureTime])
        set("focal", exif[kCGImagePropertyExifFocalLength])
        return item
    }

    private static let copyLock = NSLock()

    /// 把同名的一组照片复制到 root/年/月-日, 用同一个编号, 不与别的照片凑成一对。复制失败的单独报告。
    private static func copy(_ read: [Read], from sources: [URL], to root: URL) -> [Read] {
        var out = read
        let ok = read.indices.filter { read[$0].item != nil }
        // 整组放进同一天的文件夹, 以 RAW 的时间为准
        guard let lead = ok.first(where: { read[$0].item!["raw"] as? Bool == true }) ?? ok.first else { return out }
        do {
            let slots = try place(ok.map { sources[$0] }, date: Date(timeIntervalSince1970: read[lead].item!["taken"] as! Double), in: root)
            for (i, r) in zip(ok, slots) {
                switch r {
                case .success(let u): out[i].item!["path"] = u.path(percentEncoded: false); out[i].item!["name"] = u.lastPathComponent
                case .failure(let e): (out[i].item, out[i].error) = (nil, e.localizedDescription)
                }
            }
        } catch { for i in ok { (out[i].item, out[i].error) = (nil, error.localizedDescription) } }
        return out
    }

    /// 为同名的一组文件找位置并复制, 结果与 sources 一一对应。从不覆盖已有文件
    static func place(_ sources: [URL], date: Date, in root: URL) throws -> [Result<URL, Error>] {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        let dir = root.appending(path: String(format: "%04d/%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0), directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let stem = sources[0].deletingPathExtension().lastPathComponent
        func path(_ u: URL) -> String { u.path(percentEncoded: false) }
        func target(_ u: URL, _ n: Int) -> URL { dir.appending(path: n == 0 ? u.lastPathComponent : "\(u.deletingPathExtension().lastPathComponent)-\(n).\(u.pathExtension)") }
        /// 占用这个名字的全部文件, 不论扩展名
        func occupants(_ n: Int) -> [URL] {
            let name = (n == 0 ? stem : "\(stem)-\(n)")
            return exts.map { dir.appending(path: "\(name).\($0)") }.filter { fm.fileExists(atPath: path($0)) }
        }
        var shots: [Shot]?
        var n = 0
        while true {
            let there = occupants(n)
            var same = Set<Int>()
            var free = true
            for (i, u) in sources.enumerated() where fm.fileExists(atPath: path(target(u, n))) {
                // 同名且内容相同 = 重复导入同一张卡, 直接复用
                if fm.contentsEqual(atPath: path(u), andPath: path(target(u, n))) { same.insert(i) } else { free = false }
            }
            if same.count == sources.count { return sources.map { .success(target($0, n)) } }
            // 分次导入同一对 RAW 与 JPEG 时可以放在一起; 看不出是同一次拍摄的, 换下一个编号
            if free, !there.isEmpty {
                let mine = shots ?? sources.map(Shot.init)
                shots = mine
                let others = there.filter { o in !same.contains { path(target(sources[$0], n)).lowercased() == path(o).lowercased() } }
                free = others.allSatisfy { o in let s = Shot(o); return mine.contains { $0.matches(s) } }
            }
            guard free else { n += 1; continue }
            let done: [Result<URL, Error>]? = copyLock.withLock {
                // 比较期间别的任务可能占了这个名字: 重新来过
                guard occupants(n) == there else { return nil }
                return sources.enumerated().map { i, u in
                    let to = target(u, n)
                    if same.contains(i) { return .success(to) }
                    return Result { try fm.copyItem(at: u, to: to); return to }
                }
            }
            if let done { return done }
        }
    }

    private static let exts = ["jpg", "jpeg", "jpe", "heic", "heif", "hif", "tif", "tiff", "png", "cr2", "cr3", "crw", "nef", "nrw", "arw", "sr2", "srf", "raf", "rw2", "raw", "orf", "ori", "dng",
                               "pef", "srw", "3fr", "fff", "iiq", "rwl", "erf", "mos", "mrw", "dcr", "kdc", "x3f", "gpr"]

    /// 判断两个文件是不是同一次按下快门: 时间与机型都要对得上
    private struct Shot {
        let date: Date?, camera: String?
        init(_ u: URL) {
            date = Importer.captureDate(u)
            let s = CGImageSourceCreateWithURL(u as CFURL, nil)
            let p = s.flatMap { CGImageSourceCopyPropertiesAtIndex($0, CGImageSourceGetPrimaryImageIndex($0), nil) } as? [CFString: Any]
            camera = ((p?[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func matches(_ o: Shot) -> Bool {
            guard let a = date, let b = o.date else { return false }
            return abs(a.timeIntervalSince(b)) <= 2 && camera == o.camera
        }
    }
}
