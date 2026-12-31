import CDFCore
import AppKit
import Foundation

enum Flag: Int8, Codable, Sendable { case reject = -1, none = 0, pick = 1 }

/// 与 core/src/cull.rs 的 issue 位一致。
struct Issues: OptionSet, Hashable, Sendable {
    let rawValue: UInt32
    static let blur = Issues(rawValue: 1)
    static let eyesClosed = Issues(rawValue: 2)
    static let lookingAway = Issues(rawValue: 4)
    static let overexposed = Issues(rawValue: 8)
    static let underexposed = Issues(rawValue: 16)
    static let smudge = Issues(rawValue: 32)
    static let utility = Issues(rawValue: 64)
    static let duplicate = Issues(rawValue: 128)

    static let names: [(Issues, String)] = [
        (.blur, "失焦或模糊"), (.eyesClosed, "闭眼"), (.lookingAway, "视线偏离"), (.overexposed, "过曝"),
        (.underexposed, "欠曝"), (.smudge, "镜头脏污"), (.utility, "截图或票据"), (.duplicate, "同组有更好的"),
    ]
    var labels: [String] { Issues.names.filter { contains($0.0) }.map(\.1) }
}

struct AssetCell: Hashable, Identifiable, Sendable {
    let id: Int64
    var taken: Date
    var group: Int64
    var width: Int
    var height: Int
    var issues: Issues
    var score: Float
    var rating: Int
    var flag: Flag
    var suggestion: Flag
    var isRaw: Bool
    var isEdited: Bool
    var isFavorite: Bool
    var isAnalyzed: Bool
    /// 有同名 JPEG/HEIF, 合并显示时标为 RAW+J
    var hasTwin: Bool
    var version: UInt32

    init(_ c: DFCell) {
        id = c.id
        taken = Date(timeIntervalSince1970: c.taken)
        group = c.group
        width = Int(c.width)
        height = Int(c.height)
        issues = Issues(rawValue: c.issues)
        score = c.score
        rating = Int(c.rating)
        flag = Flag(rawValue: c.flag) ?? .none
        suggestion = Flag(rawValue: c.suggestion) ?? .none
        isRaw = c.bits & 1 != 0
        isEdited = c.bits & 2 != 0
        isFavorite = c.bits & 4 != 0
        isAnalyzed = c.bits & 8 != 0
        hasTwin = c.bits & 16 != 0
        version = c.version
    }
}

enum AssetScope: Hashable, Sendable {
    case all, favorites, picks, rejects, unreviewed, edited, trash
    case album(Int64), person(Int64), batch(Int64), group(Int64)

    fileprivate var parts: (String, Int64) {
        switch self {
        case .all: ("all", 0)
        case .favorites: ("favorites", 0)
        case .picks: ("picks", 0)
        case .rejects: ("rejects", 0)
        case .unreviewed: ("unreviewed", 0)
        case .edited: ("edited", 0)
        case .trash: ("trash", 0)
        case .album(let i): ("album", i)
        case .person(let i): ("person", i)
        case .batch(let i): ("batch", i)
        case .group(let i): ("group", i)
        }
    }
}

struct AssetFilter: Encodable, Hashable, Sendable {
    typealias Scope = AssetScope
    enum Kind: String, Encodable, Hashable, Sendable, CaseIterable { case any = "", raw, other }
    enum Sort: String, Encodable, Hashable, Sendable, CaseIterable { case taken, score, name, added }

    var scope = AssetScope.all
    var text = ""
    var minRating = 0
    var tag = ""
    var kind = Kind.any
    var issues: Issues = []
    /// 只看 AI 建议选中 / 淘汰、且尚未手动标记的
    var suggestion = Flag.none
    /// 每组连拍只看最好的一张
    var bestOfBurst = false
    var sort = Sort.taken
    var ascending = false
    /// RAW 与同名 JPEG/HEIF 合并成一张
    var pairs = AssetFilter.mergesPairs
    static var mergesPairs: Bool { UserDefaults.standard.object(forKey: "mergePairs") as? Bool ?? true }

    private enum Keys: String, CodingKey { case scope, id, text, tag_words, min_rating, tag, kind, issues, suggestion, best, sort, ascending, pairs }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        let (name, id) = scope.parts
        try c.encode(name, forKey: .scope)
        try c.encode(id, forKey: .id)
        try c.encode(text, forKey: .text)
        try c.encode(TagNames.matches(in: text), forKey: .tag_words)
        try c.encode(minRating, forKey: .min_rating)
        try c.encode(tag, forKey: .tag)
        try c.encode(kind, forKey: .kind)
        try c.encode(issues.rawValue, forKey: .issues)
        try c.encode(suggestion.rawValue, forKey: .suggestion)
        try c.encode(bestOfBurst, forKey: .best)
        try c.encode(sort, forKey: .sort)
        try c.encode(ascending, forKey: .ascending)
        try c.encode(pairs, forKey: .pairs)
    }
}

struct Face: Decodable, Hashable, Identifiable, Sendable {
    let id: Int64
    /// 原图 UV, 左上原点
    let rect: CGRect
    let quality: Float
    let eyesOpen: Float
    let gaze: Float
    let sharp: Float
    let person: Int64?
    let name: String?

    private enum Keys: String, CodingKey { case id, rect, quality, eyes, gaze, sharp, person, name }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(Int64.self, forKey: .id)
        rect = CGRect(uv: try c.decode([Double].self, forKey: .rect))
        quality = try c.decode(Float.self, forKey: .quality)
        eyesOpen = try c.decode(Float.self, forKey: .eyes)
        gaze = try c.decode(Float.self, forKey: .gaze)
        sharp = try c.decode(Float.self, forKey: .sharp)
        person = try c.decodeIfPresent(Int64.self, forKey: .person)
        name = try c.decodeIfPresent(String.self, forKey: .name)
    }
}

struct AssetDetail: Decodable, Identifiable, Hashable, Sendable {
    let id: Int64
    let path: String
    let name: String
    let size: Int64
    let taken: Date
    let width: Int
    let height: Int
    let camera: String?
    let lens: String?
    let iso: Double?
    let aperture: Double?
    let shutter: Double?
    let focal: Double?
    let isRaw: Bool
    let rating: Int
    let flag: Flag
    let isFavorite: Bool
    let score: Float
    let issues: Issues
    let suggestion: Flag
    let version: UInt32
    let group: Int64
    let isTrashed: Bool
    let faces: [Face]
    let tags: [String]
    var url: URL { URL(fileURLWithPath: path) }

    private enum Keys: String, CodingKey {
        case id, path, name, size, taken, width, height, camera, lens, iso, aperture, shutter, focal, raw, rating, flag, favorite, score, issues, suggestion, version, group, trashed, faces, tags
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(Int64.self, forKey: .id)
        path = try c.decode(String.self, forKey: .path)
        name = try c.decode(String.self, forKey: .name)
        size = try c.decode(Int64.self, forKey: .size)
        taken = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .taken))
        width = try c.decode(Int.self, forKey: .width)
        height = try c.decode(Int.self, forKey: .height)
        camera = try c.decodeIfPresent(String.self, forKey: .camera)
        lens = try c.decodeIfPresent(String.self, forKey: .lens)
        iso = try c.decodeIfPresent(Double.self, forKey: .iso)
        aperture = try c.decodeIfPresent(Double.self, forKey: .aperture)
        shutter = try c.decodeIfPresent(Double.self, forKey: .shutter)
        focal = try c.decodeIfPresent(Double.self, forKey: .focal)
        isRaw = try c.decode(Bool.self, forKey: .raw)
        rating = try c.decode(Int.self, forKey: .rating)
        flag = Flag(rawValue: try c.decode(Int8.self, forKey: .flag)) ?? .none
        isFavorite = try c.decode(Bool.self, forKey: .favorite)
        score = try c.decode(Float.self, forKey: .score)
        issues = Issues(rawValue: try c.decode(UInt32.self, forKey: .issues))
        suggestion = Flag(rawValue: try c.decode(Int8.self, forKey: .suggestion)) ?? .none
        version = try c.decode(UInt32.self, forKey: .version)
        group = try c.decode(Int64.self, forKey: .group)
        isTrashed = try c.decode(Bool.self, forKey: .trashed)
        faces = try c.decode([Face].self, forKey: .faces)
        tags = try c.decode([String].self, forKey: .tags)
    }
}

struct Person: Decodable, Identifiable, Hashable, Sendable {
    let id: Int64
    let name: String?
    let count: Int
    let coverAsset: Int64
    /// 封面脸在原图中的 UV 矩形
    let coverRect: CGRect

    private enum Keys: String, CodingKey { case id, name, count, asset, rect }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(Int64.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        count = try c.decode(Int.self, forKey: .count)
        coverAsset = try c.decode(Int64.self, forKey: .asset)
        coverRect = CGRect(uv: try c.decode([Double].self, forKey: .rect))
    }
}

struct Album: Decodable, Identifiable, Hashable, Sendable { let id: Int64; let name: String; let count: Int }
struct TagCount: Decodable, Identifiable, Hashable, Sendable { let tag: String; let count: Int; var id: String { tag } }
struct LibraryCounts: Decodable, Hashable, Sendable {
    var all = 0, favorites = 0, picks = 0, rejects = 0, unreviewed = 0, edited = 0, trash = 0, pending = 0
    /// 没有分析结果的: 原文件读不到, 以及文件无法分析
    var unreachable = 0, damaged = 0
    var lastBatch: Int64 = 0
    enum CodingKeys: String, CodingKey { case all, favorites, picks, rejects, unreviewed, edited, trash, pending, unreachable, damaged, lastBatch = "last_batch" }
}

extension CGRect {
    init(uv v: [Double]) { self = v.count == 4 ? CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) : .zero }
}

struct CatalogError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Rust 图库数据库的 Swift 封装。调用都在自己的并发队列上执行; 读写锁在 Rust 侧。
final class Catalog: @unchecked Sendable {
    static let didChange = Notification.Name("DevelopFilm.catalogDidChange")

    /// 用环境变量 DEVELOPFILM_HOME 指定独立图库 (巡检与调试用), 不影响默认图库
    private static let home = ProcessInfo.processInfo.environment["DEVELOPFILM_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }

    static let supportDirectory: URL = {
        let u = home?.appending(path: "Support", directoryHint: .isDirectory) ?? URL.applicationSupportDirectory.appending(path: "DevelopFilm", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    /// 复制导入的目的地。独立图库也用自己的文件夹, 不碰用户的「图片」
    static let photosDirectory = home?.appending(path: "Pictures/DevelopFilm", directoryHint: .isDirectory) ?? URL.picturesDirectory.appending(path: "DevelopFilm", directoryHint: .isDirectory)

    static let cacheDirectory: URL = {
        let u = home?.appending(path: "Cache", directoryHint: .isDirectory) ?? URL.cachesDirectory.appending(path: "DevelopFilm/Media", directoryHint: .isDirectory)
        if !df_cache_prepare(u.path(percentEncoded: false)) { NSLog("缓存目录不可用: %@", u.path) }
        return u
    }()

    static let shared: Catalog = {
        let args = CommandLine.arguments
        // --library <文件> 可打开另一个图库 (测试用)
        let path = args.firstIndex(of: "--library").flatMap { args.indices.contains($0 + 1) ? URL(fileURLWithPath: args[$0 + 1]) : nil }
        do {
            if let path { return try Catalog(url: path) }
            let r = try LibraryBackup.open(in: supportDirectory)
            openNote = r.note
            return r.catalog
        } catch {
            // 权限或磁盘问题: 说明原因后退出, 不能带着空图库继续
            let text = "无法打开图库: \(error.localizedDescription)"
            FileHandle.standardError.write(Data((text + "\n").utf8))
            func show() {
                MainActor.assumeIsolated {
                    let a = NSAlert()
                    (a.messageText, a.informativeText) = ("无法打开图库", "\(error.localizedDescription)\n\n位置: \(supportDirectory.path)\n请检查磁盘空间与文件夹权限后重试。")
                    a.runModal()
                }
            }
            if Thread.isMainThread { show() } else { DispatchQueue.main.sync(execute: show) }
            exit(1)
        }
    }()

    /// 打开图库时做过恢复, 需要告诉用户
    nonisolated(unsafe) static var openNote: String?

    private let handle: OpaquePointer
    private let queue = DispatchQueue(label: "DevelopFilm.catalog", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var notifyPending = false

    /// 侧栏各部分依据的数据写过几次。数字没变就不必重新统计
    struct Stamp: Equatable, Sendable { var counts = 0, people = 0, albums = 0, tags = 0 }
    private var _stamp = Stamp()
    /// 要在查询之前读取: 写入先落库再改数字, 查询期间的写入会让下次重新统计
    var stamp: Stamp { lock.withLock { _stamp } }
    private func wrote(_ op: String) {
        lock.withLock {
            switch op {
            // 只读, 或不改变内容
            case "detail", "edit", "pending", "unreachable", "check", "paths", "stale_faces", "twins", "counts", "people", "albums", "tags", "choose", "backup", "compact": return
            // 只改照片自身的标记、编辑与评判, 与人物、相簿、主题无关
            case "rate", "save_edit", "accept_suggestions", "judge", "skip_analysis", "requeue", "reset_analysis": break
            case "save_analysis": _stamp.people += 1; _stamp.tags += 1
            case "rename_person", "merge_people", "assign_faces", "remove_from_person", "restore_people", "cluster": _stamp.people += 1
            case "create_album", "rename_album", "delete_album", "add_to_album", "remove_from_album": _stamp.albums += 1
            // 导入、移到废纸篓、删除等, 以及以后新增的操作: 全部重新统计
            default: _stamp.people += 1; _stamp.albums += 1; _stamp.tags += 1
            }
            _stamp.counts += 1
        }
    }

    init(url: URL) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard let h = df_catalog_open(url.path(percentEncoded: false), &error) else {
            defer { df_string_free(error) }
            throw CatalogError(message: error.map { String(cString: $0) } ?? "未知错误")
        }
        handle = h
    }
    deinit { df_catalog_close(handle) }

    // MARK: 查询

    func cells(_ f: AssetFilter) async throws -> [AssetCell] {
        let json = String(decoding: try JSONEncoder().encode(f), as: UTF8.self)
        return try await onQueue { [self] in
            var n: Int64 = -1
            let p = df_catalog_query(handle, json, &n)
            guard n >= 0 else {
                // 使用途中损坏: 说清楚重新打开就会恢复
                throw CatalogError(message: (try? damage()) == nil ? "图库查询失败" : "图库数据库文件损坏, 请退出并重新打开 DevelopFilm, 会自动检查并恢复")
            }
            defer { df_cells_free(p, n) }
            return UnsafeBufferPointer(start: p, count: Int(n)).map(AssetCell.init)
        }
    }

    func detail(_ id: Int64) async throws -> AssetDetail? { try await call(["op": "detail", "id": id]) }
    /// 合并显示时被 RAW 隐藏的同名 JPEG/HEIF
    func hiddenTwins(of id: Int64) async throws -> [AssetDetail] {
        guard AssetFilter.mergesPairs else { return [] }
        let ids: [Int64] = try await call(["op": "twins", "ids": [id]])
        var out: [AssetDetail] = []
        for t in ids where t != id { if let d = try await detail(t) { out.append(d) } }
        return out
    }
    func counts() async throws -> LibraryCounts { try await call(["op": "counts", "pairs": AssetFilter.mergesPairs]) }
    func people() async throws -> [Person] { try await call(["op": "people", "pairs": AssetFilter.mergesPairs]) }
    func albums() async throws -> [Album] { try await call(["op": "albums", "pairs": AssetFilter.mergesPairs]) }
    func tags(limit: Int) async throws -> [TagCount] { try await call(["op": "tags", "limit": limit]) }

    func edit(for id: Int64) async throws -> Edit {
        let s: String? = try await call(["op": "edit", "id": id])
        return Edit(json: s)
    }

    // MARK: 修改

    /// nil 或未做任何调整 = 还原
    func saveEdit(_ e: Edit?, for ids: [Int64]) async throws {
        let json: Any = e.flatMap { $0.isNeutral ? nil : $0.json } ?? NSNull()
        try await run(["op": "save_edit", "ids": ids, "edit": json])
    }

    /// LUT 文件换了内容: 用到它的照片版本号加一, 内存与磁盘上的旧缩略图随之失效
    func lutReplaced(_ name: String) async throws { try await run(["op": "lut_replaced", "name": name]) }

    func mark(_ ids: [Int64], rating: Int? = nil, flag: Flag? = nil, favorite: Bool? = nil, trashed: Bool? = nil) async throws {
        var r: [String: Any] = ["op": "mark", "ids": ids, "pairs": AssetFilter.mergesPairs]
        if let rating { r["rating"] = min(5, max(0, rating)) }
        if let flag { r["flag"] = Int(flag.rawValue) }
        if let favorite { r["favorite"] = favorite }
        if let trashed { r["trashed"] = trashed }
        try await run(r)
    }

    @discardableResult func createAlbum(_ name: String) async throws -> Int64 {
        let id: Int64 = try await call(["op": "create_album", "name": name])
        notify()
        return id
    }
    func renameAlbum(_ id: Int64, to name: String) async throws { try await run(["op": "rename_album", "id": id, "name": name]) }
    func deleteAlbum(_ id: Int64) async throws { try await run(["op": "delete_album", "id": id]) }
    func add(_ ids: [Int64], toAlbum id: Int64) async throws { try await run(["op": "add_to_album", "id": id, "ids": ids]) }
    func remove(_ ids: [Int64], fromAlbum id: Int64) async throws { try await run(["op": "remove_from_album", "id": id, "ids": ids, "pairs": AssetFilter.mergesPairs]) }

    /// 以下人物操作都返回操作前的状态, 原样交给 restorePeople 即撤销; 后者同样返回状态, 供重做
    private func people(_ request: [String: Any]) async throws -> String {
        let state: String = try await call(request)
        notify()
        return state
    }
    /// 已有同名人物时合并到那个人
    @discardableResult func renamePerson(_ id: Int64, to name: String) async throws -> String { try await people(["op": "rename_person", "id": id, "name": name]) }
    @discardableResult func mergePerson(_ from: Int64, into: Int64) async throws -> String { try await people(["op": "merge_people", "from": from, "into": into]) }
    @discardableResult func restorePeople(_ state: String) async throws -> String { try await people(["op": "restore_people", "state": state]) }

    /// 指定这些脸是谁; person 与 name 都为空 = 不属于任何人物。之后自动分组不会再改动它们
    @discardableResult func assignFaces(_ faces: [Int64], person: Int64? = nil, name: String? = nil) async throws -> String {
        struct Assigned: Decodable { let before: String }
        let r: Assigned = try await call(["op": "assign_faces", "faces": faces, "person": person as Any? ?? NSNull(), "name": name as Any? ?? NSNull()])
        notify()
        return r.before
    }
    @discardableResult func removeFaces(of person: Int64, in ids: [Int64]) async throws -> String {
        try await people(["op": "remove_from_person", "id": person, "ids": ids, "pairs": AssetFilter.mergesPairs])
    }
    /// 有多少张照片的脸不是用这个模型分析的
    func staleFaces(model: Int64) async throws -> Int { try await call(["op": "stale_faces", "model": model]) }

    func judge(strictness: Float) async throws { try await run(["op": "judge", "strictness": Double(strictness)]) }
    func acceptSuggestions(_ ids: [Int64]) async throws { try await run(["op": "accept_suggestions", "ids": ids]) }
    /// 自动选图: 只计算, 不写库
    func choosePicks(from ids: [Int64], _ o: PickOptions) async throws -> PickPreview {
        var r: [String: Any] = ["op": "choose", "ids": ids, "percent": o.percent, "per_burst": o.perBurst, "people": o.people, "flawed": o.flawed]
        if let n = o.count { r["count"] = max(0, n) }
        return try await call(r)
    }
    func applyPicks(_ p: PickPlan) async throws -> AppliedPicks {
        let done: AppliedPicks = try await call(["op": "apply_picks", "picks": p.picks, "rejects": p.rejects, "flag": p.flag, "album": p.album as Any? ?? NSNull()])
        notify()
        return done
    }
    func undoPicks(_ a: AppliedPicks) async throws {
        try await run(["op": "undo_picks", "picked": a.picked, "rejected": a.rejected, "album": a.album as Any? ?? NSNull(), "added": a.added])
    }
    func recluster() async throws { try await run(["op": "cluster", "threshold": Double(FaceEmbedder.shared.clusterThreshold), "model": FaceEmbedder.shared.modelID]) }
    func resetAnalysis() async throws { try await run(["op": "reset_analysis"]) }
    func backup(to url: URL) async throws { try await run(["op": "backup", "to": url.path(percentEncoded: false)], quiet: true) }

    struct Located: Decodable, Sendable { let id: Int64; let path: String; let name: String; let size: Int; let mtime: Double; let taken: Double }
    struct Candidate: Sendable { let path: String; let mtime: Double; let taken: Double? }

    /// 为每张丢失的照片选出新位置。同名同大小的文件可能不止一个 (相机编号会循环, 未压缩 RAW 大小都一样):
    /// 先看修改时间或拍摄时间, 再看文件夹名重合多少; 仍分不出时不猜, 留给用户。
    static func match(_ missing: [Located], _ found: [String: [Candidate]]) -> (moves: [(Int64, String)], unsure: Int) {
        func tail(_ a: String, _ b: String) -> Int {
            zip(a.lowercased().split(separator: "/").reversed(), b.lowercased().split(separator: "/").reversed()).prefix { $0 == $1 }.count
        }
        var best: [String: [(id: Int64, score: Int)]] = [:]
        var unsure = Set<Int64>()
        for m in missing {
            let all = found["\(m.size)/\(m.name.lowercased())"] ?? []
            let sure = all.filter { abs($0.mtime - m.mtime) < 2 || $0.taken.map { abs($0 - m.taken) < 2 } == true }
            // 时间都对不上: 只有唯一一个、且文件里没有相反的拍摄时间时才采用
            let pool = !sure.isEmpty ? sure : all.count == 1 && all[0].taken == nil ? all : []
            let scored = pool.map { ($0.path, tail($0.path, m.path)) }
            guard let top = scored.map(\.1).max() else { if !all.isEmpty { unsure.insert(m.id) }; continue }
            let first = scored.filter { $0.1 == top }
            if first.count == 1 { best[first[0].0, default: []].append((m.id, top)) } else { unsure.insert(m.id) }
        }
        var moves: [(Int64, String)] = []
        for (path, claims) in best {
            // 两张照片争同一个文件时, 文件夹更吻合的得到它
            let top = claims.map(\.score).max()!
            let winners = claims.filter { $0.score == top }
            if winners.count == 1 { moves.append((winners[0].id, path)) }
            for c in claims where winners.count > 1 || c.id != winners[0].id { unsure.insert(c.id) }
        }
        return (moves, unsure.count)
    }

    /// 原文件被移动或改了上级文件夹时, 在 folder 里找回。返回找回数、仍然缺失数, 以及其中有相似文件但无法确定的张数。
    func relocateMissing(in folder: URL) async throws -> (found: Int, missing: Int, unsure: Int) {
        let all: [Located] = try await call(["op": "paths"])
        let r = await Task.detached { () -> (missing: Int, moves: [(Int64, String)], unsure: Int) in
            let fm = FileManager.default
            let missing = all.filter { !fm.fileExists(atPath: $0.path) }
            guard !missing.isEmpty else { return (0, [], 0) }
            let keys = Set(missing.map { "\($0.size)/\($0.name.lowercased())" }), names = Set(missing.map { $0.name.lowercased() })
            let taken = Set(all.map(\.path)) // 已是图库里另一张照片的文件不能再认领
            var found: [String: [Candidate]] = [:]
            let e = fm.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let u = e?.nextObject() as? URL {
                let name = u.lastPathComponent.lowercased()
                guard names.contains(name), let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = v.fileSize, keys.contains("\(size)/\(name)") else { continue }
                let path = u.resolvingSymlinksInPath().path(percentEncoded: false)
                guard !taken.contains(path) else { continue }
                found["\(size)/\(name)", default: []].append(Candidate(path: path, mtime: v.contentModificationDate?.timeIntervalSince1970 ?? 0, taken: Importer.captureDate(u)?.timeIntervalSince1970))
            }
            let m = Self.match(missing, found)
            return (missing.count, m.moves, m.unsure)
        }.value
        guard !r.moves.isEmpty else { return (0, r.missing, r.unsure) }
        let n: Int = try await call(["op": "relocate", "items": r.moves.map { ["id": $0.0, "path": $0.1, "name": ($0.1 as NSString).lastPathComponent] as [String: Any] }])
        notify()
        return (n, r.missing - n, r.unsure)
    }
    func compact() async throws { try await run(["op": "compact"], quiet: true) }

    /// 将要永久删除的一批。确认框显示的与真正删除的是同一份, 等待确认期间选区或配对变了也不受影响
    struct Removal: Sendable, Equatable {
        /// 界面上看到的照片张数
        let photos: Int
        /// 连同成对的 JPEG/HEIF, 每个编号对应一个文件
        let ids: [Int64]
        var paired: Int { ids.count - photos }
    }
    func removal(of ids: [Int64]) async throws -> Removal {
        Removal(photos: Set(ids).count, ids: AssetFilter.mergesPairs ? try await call(["op": "twins", "ids": ids]) : ids)
    }

    enum Original: Equatable { case present, gone, offline(volume: String), unreadable(String) }
    /// 原文件此刻的状况。只有确知不在了才算 gone: 硬盘没接、没有权限时同样看不到文件, 但它还在
    static func original(at path: String, volumes: String = "/Volumes") -> Original {
        var s = stat()
        if lstat(path, &s) == 0 { return .present }
        let e = errno
        guard e == ENOENT || e == ENOTDIR else { return .unreadable(String(cString: strerror(e))) }
        if path.hasPrefix(volumes + "/"), let name = path.dropFirst(volumes.count + 1).split(separator: "/").first {
            // 推出后可能留下同名的空文件夹, 所以要看它是不是另一个卷
            var (root, volume) = (stat(), stat())
            if stat(volumes, &root) != 0 || stat("\(volumes)/\(name)", &volume) != 0 || root.st_dev == volume.st_dev { return .offline(volume: String(name)) }
        }
        return .gone
    }

    /// 从图库移除记录。只有 moveFilesToTrash 为 true 时才把原文件移到废纸篓 (可从废纸篓恢复)。
    func remove(_ ids: [Int64], moveFilesToTrash: Bool) async throws { try await remove(removal(of: ids), moveFilesToTrash: moveFilesToTrash) }
    func remove(_ removal: Removal, moveFilesToTrash: Bool) async throws {
        var ids = removal.ids
        var (failed, offline, volumes) = ([String](), [String](), Set<String>())
        if moveFilesToTrash {
            // 先移文件再删记录: 移动失败的照片仍留在图库里, 不会变成找不到的孤儿文件
            var done: [Int64] = []
            for id in ids {
                guard let d = try await detail(id) else { continue }
                switch Self.original(at: d.path) {
                case .gone: done.append(id)
                case .offline(let v): offline.append(d.name); volumes.insert(v)
                case .unreadable(let why): failed.append("\(d.name): \(why)")
                case .present:
                    do {
                        try FileManager.default.trashItem(at: d.url, resultingItemURL: nil)
                        done.append(id)
                    } catch { failed.append("\(d.name): \(error.localizedDescription)") }
                }
            }
            ids = done
        }
        try await run(["op": "remove", "ids": ids])
        func list(_ names: [String]) -> String { names.prefix(10).joined(separator: "\n") + (names.count > 10 ? "\n以及另外 \(names.count - 10) 个" : "") }
        var notes: [String] = []
        if !offline.isEmpty {
            notes.append("\(offline.count) 个文件所在的硬盘「\(volumes.sorted().joined(separator: "」「"))」没有连接, 已保留在图库中。请接上后再删除, 或选择「仅从图库移除」:\n" + list(offline))
        }
        if !failed.isEmpty { notes.append("\(failed.count) 个文件未能移到废纸篓, 已保留在图库中:\n" + list(failed)) }
        if !notes.isEmpty { throw CatalogError(message: notes.joined(separator: "\n\n")) }
    }

    // MARK: 导入与分析 (内部)

    /// trashed: 跳过的照片里仍在应用废纸篓的
    struct ImportReply: Decodable, Sendable { let added: Int; let skipped: Int; let batch: Int64; let trashed: [Int64] }
    func importItems(_ items: [[String: Any]]) async throws -> ImportReply {
        let r: ImportReply = try await call(["op": "import", "items": items])
        notify()
        return r
    }

    struct Pending: Decodable, Sendable { let id: Int64; let path: String; let raw: Bool }
    func pending(limit: Int) async throws -> [Pending] { try await call(["op": "pending", "limit": limit]) }
    func saveAnalysis(_ request: [String: Any]) async throws {
        try await run(request.merging(["op": "save_analysis"]) { $1 }, quiet: true)
        notify(after: 1.5) // 后台分析逐张写入, 放慢界面刷新
    }
    /// missing: 原文件暂时读不到 (硬盘没接), 以后再试; 否则视为文件损坏
    func skipAnalysis(_ id: Int64, missing: Bool) async throws { try await run(["op": "skip_analysis", "id": id, "missing": missing], quiet: true) }

    /// 之前读不到、现在读得到的照片重新排队。返回张数
    func requeueReachable() async throws -> Int {
        let all: [Pending] = try await call(["op": "unreachable"])
        guard !all.isEmpty else { return 0 }
        let ids = await Task.detached { all.filter { FileManager.default.isReadableFile(atPath: $0.path) }.map(\.id) }.value
        return ids.isEmpty ? 0 : try await call(["op": "requeue", "ids": ids])
    }

    /// 检查数据库文件是否完好。返回损坏描述; 磁盘忙等原因没查成时抛出错误, 不算损坏也不算完好
    func damage() throws -> String? {
        let r: Reply<String> = try Self.decode(df_catalog_call(handle, #"{"op":"check"}"#))
        if let e = r.error, !LibraryBackup.isDamage(e) { throw CatalogError(message: e) }
        return r.ok ?? r.error
    }
    /// 一张照片都没有 (废纸篓里也没有)。只在打开图库时调用
    func isEmpty() throws -> Bool {
        let r: Reply<LibraryCounts> = try Self.decode(df_catalog_call(handle, #"{"op":"counts"}"#))
        guard let n = r.ok else { throw CatalogError(message: r.error ?? "图库内部错误") }
        return n.all + n.trash == 0
    }

    /// 与 core/src/catalog.rs 的 salvage 一致
    struct Salvaged: Decodable { let assets: Int; let bare: Int; let edits: Int; let people: Int; let albums: Int }
    /// 把损坏图库里还能读的内容写成新图库 to, 不改动 from
    static func salvage(_ from: URL, to: URL) throws -> Salvaged {
        let r: Reply<Salvaged> = try decode(df_catalog_salvage(from.path(percentEncoded: false), to.path(percentEncoded: false)))
        guard let v = r.ok else { throw CatalogError(message: r.error ?? "图库内部错误") }
        return v
    }

    private static func decode<T: Decodable>(_ p: UnsafeMutablePointer<CChar>?) throws -> T {
        guard let p else { throw CatalogError(message: "图库内部错误") }
        defer { df_string_free(p) }
        return try JSONDecoder().decode(T.self, from: Data(bytes: p, count: strlen(p)))
    }

    // MARK: 管道

    private func onQueue<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async { c.resume(with: Result(catching: body)) } }
    }

    private struct Reply<T: Decodable>: Decodable { let ok: T?; let error: String? }

    private func send(_ request: [String: Any]) async throws -> Data {
        // NaN 会让 JSONSerialization 抛 Objective-C 异常直接崩溃, 必须先检查
        guard JSONSerialization.isValidJSONObject(request) else { throw CatalogError(message: "请求包含无效数值") }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let name = request["op"] as? String ?? "", op = name == "mark" && request["trashed"] == nil ? "rate" : name
        return try await onQueue { [self] in
            defer { wrote(op) }
            guard let p = df_catalog_call(handle, json) else { throw CatalogError(message: "图库内部错误") }
            defer { df_string_free(p) }
            return Data(bytes: p, count: strlen(p))
        }
    }

    private func call<T: Decodable>(_ request: [String: Any]) async throws -> T {
        let r = try JSONDecoder().decode(Reply<T>.self, from: await send(request))
        if let e = r.error { throw CatalogError(message: e) }
        if let v = r.ok { return v }
        // T 本身是可选类型时, null 是合法结果
        if let none = Optional<Any>.none as? T { return none }
        throw CatalogError(message: "图库返回了空结果")
    }

    private func run(_ request: [String: Any], quiet: Bool = false) async throws {
        struct E: Decodable { let error: String? }
        if let e = try JSONDecoder().decode(E.self, from: await send(request)).error { throw CatalogError(message: e) }
        if !quiet { notify() }
    }

    private func notify(after delay: TimeInterval = 0.05) {
        let first = lock.withLock { () -> Bool in
            // 即时操作不等后台分析的慢节流
            if notifyPending, delay > 0.1 { return false }
            defer { if delay > 0.1 { notifyPending = true } }
            return true
        }
        guard first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            if delay > 0.1 { lock.withLock { notifyPending = false } }
            NotificationCenter.default.post(name: Catalog.didChange, object: self)
        }
    }
}
