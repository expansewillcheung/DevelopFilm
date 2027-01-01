import CDFCore
import Foundation

/// 图库数据库的自动备份与恢复。编辑、评分、人物姓名都只存在数据库里, 丢了无法重来。
///
/// 换上另一份数据库时, 任何一步都可能断电或退出, 所以分两段:
/// 1. 准备: 新库写在 checking, 检查完好; 原库复制一份改名保留。此时 Library.db 一直没动, 中断了重来即可。
/// 2. 写下 record 之后才动手替换。中断时下次启动看到 record 就接着做完, 不会出现「没有图库」而被当成新用户。
enum LibraryBackup {
    private static let marker = "restore.txt" // 用户要求恢复的备份名
    private static let record = "restoring.txt" // 正在替换; 内容是完成后给用户的说明
    private static let checking = "Library-checking.db"

    static func folder(in support: URL) -> URL { support.appending(path: "Backups", directoryHint: .isDirectory) }

    /// 从新到旧; 名字里没有日期的 (用户自己放进来的) 排在最后
    static func list(in support: URL = Catalog.supportDirectory) -> [URL] {
        let f = (try? FileManager.default.contentsOfDirectory(at: folder(in: support), includingPropertiesForKeys: nil)) ?? []
        return f.filter { $0.pathExtension == "db" }.sorted { (date(of: $0) ?? .distantPast, $0.lastPathComponent) > (date(of: $1) ?? .distantPast, $1.lastPathComponent) }
    }

    /// 打开图库时用: 备份文件夹在, 却读不出来 (没有权限, 或指向没接的磁盘) 时抛出错误, 不能当成没有备份
    private static func readable(in support: URL) throws -> [URL] {
        let fm = FileManager.default, f = folder(in: support)
        do { _ = try fm.contentsOfDirectory(atPath: f.path) } catch {
            if (try? fm.attributesOfItem(atPath: f.path)) != nil { throw CatalogError(message: "备份文件夹暂时读不出来: \(reason(error))") }
        }
        return list(in: support)
    }

    static func date(of u: URL) -> Date? { stamp.date(from: String(u.deletingPathExtension().lastPathComponent.suffix(15))) }

    @discardableResult
    static func make(_ c: Catalog = .shared, in support: URL = Catalog.supportDirectory) async throws -> URL {
        let fm = FileManager.default, dir = folder(in: support)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let to = dir.appending(path: "Library-\(stamp.string(from: .now)).db")
        try await c.backup(to: to)
        // 新备份成功之后才清理旧的。已选好、等下次启动恢复的那份要留着
        let chosen = try? String(contentsOf: support.appending(path: marker), encoding: .utf8)
        for old in surplus(list(in: support).map { ($0, (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }) where old.lastPathComponent != chosen { try? fm.removeItem(at: old) }
        // 备份途中退出会留下半份文件; 一天以上的肯定没人在写
        for u in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] where u.lastPathComponent.hasPrefix("Library-") && u.pathExtension == "part" {
            if let d = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, Date.now.timeIntervalSince(d) > 86400 { try? fm.removeItem(at: u) }
        }
        return to
    }

    /// 可以清理的旧备份。保留: 最新 2 份, 最近 4 天每天最后一份, 最近 4 周每周最后一份。
    /// 只按份数保留的话, 一天内手动备份几次, 或误操作过几天才发现, 好的备份就全被挤掉了。
    /// 图库突然缩小一半以上时, 另外留住最大的一份。不是本应用命名的文件从不清理。
    static func surplus(_ all: [(url: URL, size: Int)], now: Date = .now) -> [URL] {
        let mine = all.compactMap { b in date(of: b.url).map { (url: b.url, size: b.size, date: $0) } }
            .filter { $0.url.lastPathComponent.hasPrefix("Library-") && $0.date < now.addingTimeInterval(86400) }.sorted { $0.date > $1.date }
        var keep = Set(mine.prefix(2).map(\.url))
        let calendar = Calendar(identifier: .iso8601)
        for unit in [Calendar.Component.day, .weekOfYear] {
            var seen: [Date] = []
            for b in mine {
                guard let start = calendar.dateInterval(of: unit, for: b.date)?.start, !seen.contains(start) else { continue }
                if seen.count == 4 { break }
                seen.append(start)
                keep.insert(b.url)
            }
        }
        if let big = mine.max(by: { $0.size < $1.size }), let last = mine.first, last.size < big.size / 2 { keep.insert(big.url) }
        return mine.map(\.url).filter { !keep.contains($0) }
    }

    /// 日期在将来的 (系统时间曾经不对) 不算数, 否则在那天之前都不会再备份
    static func isDue(in support: URL, now: Date = .now) -> Bool {
        guard let last = list(in: support).compactMap(date).first(where: { $0 <= now }) else { return true }
        return now.timeIntervalSince(last) >= 20 * 3600
    }

    /// 每天一份; 空图库不备份, 以免挤掉有用的旧备份
    static func daily() async throws {
        guard isDue(in: Catalog.supportDirectory) else { return }
        let n = try await Catalog.shared.counts()
        guard n.all + n.trash > 0 else { return }
        try await make()
    }

    /// 应用一直开着时也要按天备份, 所以每小时看一次。失败只提示一次, 不反复打扰
    @MainActor static func keepDaily() async {
        var told = false
        while !Task.isCancelled {
            do { try await daily(); told = false } catch {
                NSLog("图库备份失败: %@", error.localizedDescription)
                if !told { LibraryStore.shared.inform("图库自动备份失败", "\(error.localizedDescription)\n\n请检查磁盘空间。若提示数据库损坏, 重新打开应用会尝试自动恢复。") }
                told = true
            }
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    /// 下次启动时恢复: 运行中的数据库不能直接替换
    static func scheduleRestore(_ u: URL, in support: URL = Catalog.supportDirectory) throws {
        try Data(u.lastPathComponent.utf8).write(to: support.appending(path: marker), options: .atomic)
    }

    /// 只认 Rust 侧按错误码给出的损坏说明; 磁盘满、无权限、被占用等都不算
    static func isDamage(_ message: String) -> Bool { message.hasPrefix("图库数据库文件损坏") }

    // MARK: 打开

    /// 打开图库并逐页检查。损坏或不见时换上最近一份完好的备份; 坏文件改名保留, 从不删除。
    /// 换过图库后照片编号与编辑版本会重新使用, 缩略图缓存必须一并清空, 否则会显示别的照片。
    static func open(in support: URL, cache: URL = Catalog.cacheDirectory) throws -> (catalog: Catalog, note: String?) {
        var before = try finishSwap(in: support, cache)
        if before == nil { before = try restoreRequested(in: support, cache) }
        let (c, note) = try openChecked(in: support, cache)
        let notes = [before, note].compactMap { $0 }
        return (c, notes.isEmpty ? nil : notes.joined(separator: "\n\n"))
    }

    /// 用户在设置里选了要恢复的备份。做不到时说明原因, 当前图库保持不变
    private static func restoreRequested(in support: URL, _ cache: URL) throws -> String? {
        let fm = FileManager.default, mark = support.appending(path: marker)
        guard let name = try? String(contentsOf: mark, encoding: .utf8) else { return nil }
        let from = folder(in: support).appending(path: name)
        func giveUp(_ why: String) throws -> String {
            try fm.removeItem(at: mark)
            return "没有恢复到所选备份: \(why)当前图库保持不变。"
        }
        guard fm.fileExists(atPath: from.path) else { return try giveUp("这份备份已经不在备份文件夹里。") }
        do {
            guard try intactCopy(of: from, in: support) != nil else { return try giveUp("所选备份已损坏。") }
            try prepare("恢复前", in: support) { old in "图库已恢复到所选备份。" + (old.map { "恢复前的图库保留为「\($0)」。" } ?? "") }
        } catch { return try giveUp("\(reason(error))。可以稍后在设置里再试。") }
        return try finishSwap(in: support, cache)
    }

    private static func openChecked(in support: URL, _ cache: URL) throws -> (Catalog, String?) {
        let fm = FileManager.default, db = support.appending(path: "Library.db")
        // 图库放在外接磁盘上 (符号链接) 而磁盘没接: 不是丢了, 不能换
        if (try? fm.destinationOfSymbolicLink(atPath: db.path)) != nil, !fm.fileExists(atPath: db.path) {
            throw CatalogError(message: "图库文件在另一个磁盘上, 现在找不到。请接好磁盘后重新打开")
        }
        // 文件不见或为空时 SQLite 会不声不响地新建一个空图库, 并删掉残留的日志
        let gone = !fm.fileExists(atPath: db.path), missing = gone || size(db) == 0
        if missing {
            if gone, (try? readable(in: support))?.isEmpty == true, size(URL(fileURLWithPath: db.path + "-wal")) == 0 { return (try Catalog(url: db), nil) } // 第一次使用
            var none: Catalog?
            return try recover(gone ? "找不到图库数据库文件" : "图库数据库变成了空文件", &none, in: support, cache, readable: false)
        }
        // 损坏常常只在某一页, 打开时不报错, 用到那一页才出错, 所以必须主动检查
        preload(db)
        var partial: Catalog?
        for _ in 0..<2 { // 重新打开再查一次, 两次都坏才算数
            partial = nil
            do {
                let c = try Catalog(url: db)
                do {
                    guard let why = try c.damage() else { return (c, nil) }
                    NSLog("图库数据库损坏: %@", why)
                } catch { return (c, "这次没能检查图库数据库是否完好: \(reason(error))。请检查磁盘, 并尽快在设置里备份一次。") }
                partial = c
            } catch { guard isDamage(error.localizedDescription) else { throw error } }
        }
        return try recover("图库数据库已损坏", &partial, in: support, cache, readable: true)
    }

    /// 依次尝试: 最近的完好备份 → 抢救还能读的内容 → 继续用损坏的图库 → 空图库。
    /// 只要有一步是因为磁盘、权限等暂时的问题没做成, 就不往更差的一步走。
    private static func recover(_ what: String, _ partial: inout Catalog?, in support: URL, _ cache: URL, readable: Bool) throws -> (Catalog, String?) {
        let db = support.appending(path: "Library.db")
        var trouble: String?, backups: [URL] = []
        do { backups = try Self.readable(in: support) } catch { trouble = reason(error) }
        func swap(_ partial: inout Catalog?, _ note: (String) -> String) throws -> (Catalog, String?) {
            partial = nil // 先关闭再替换, 否则它关闭时会删掉新图库的日志
            try prepare("损坏", in: support) { old in note(old.map { "原来的文件保留为「\($0)」。" } ?? "") }
            let text = try finishSwap(in: support, cache)
            return (try Catalog(url: db), text)
        }
        for b in backups {
            do {
                guard try intactCopy(of: b, in: support) == false else { continue }
            } catch {
                trouble = trouble ?? "备份「\(b.lastPathComponent)」暂时读不出来: \(reason(error))"
                continue
            }
            let skipped = trouble.map { "\n\n\($0)。它比换上的这份新, 可以稍后在设置里恢复。" } ?? ""
            return try swap(&partial) { "\(what), 已自动恢复到 \(date(of: b)?.formatted() ?? "最近") 的备份, 之后的改动不在其中。\($0)\(skipped)" }
        }
        if trouble == nil {
            for from in (readable ? [db] : []) + backups {
                do {
                    let to = try clearChecking(in: support)
                    let r = try Catalog.salvage(from, to: to)
                    guard r.assets + r.bare > 0, try Catalog(url: to).damage() == nil else { continue }
                    let lost = [r.bare > 0 ? "\(r.bare) 张照片的编辑、评分与标记没能读出, 照片本身仍在图库里" : nil, r.edits > 0 ? "\(r.edits) 张照片的编辑没能读出" : nil,
                                r.people > 0 ? "\(r.people) 个人物的姓名丢失, 需要重新命名" : nil, r.albums > 0 ? "\(r.albums) 个相簿的名字丢失" : nil].compactMap { $0 }
                    let source = from == db ? "" : "从 \(date(of: from)?.formatted() ?? "一份") 的备份里"
                    return try swap(&partial) {
                        "\(what), 也没有完好的备份可以换上。已\(source)把还能读出的内容整理成新的图库: \(r.assets) 张照片完整读出。" + (lost.isEmpty ? "没有发现丢失的内容" : lost.joined(separator: "; ")) + "。请核对一下, 不见了的照片可以重新导入。\($0)"
                    }
                } catch { if !isDamage(error.localizedDescription) { trouble = "整理图库时出错: \(reason(error))"; break } }
            }
        }
        _ = try? clearChecking(in: support)
        // 还能打开就继续用, 总比空图库好
        if partial == nil, readable { partial = try? Catalog(url: db) }
        if let partial { return (partial, "图库数据库有部分损坏, 也没有完好的备份可以换上。\(trouble.map { "\($0)。" } ?? "")应用会继续使用现有图库, 但部分照片的编辑或标记可能读不出来。请尽快导出需要的照片。") }
        if let trouble { throw CatalogError(message: "\(what)。\(trouble)。没有改动任何文件, 解决后重新打开即可恢复") }
        _ = try Catalog(url: clearChecking(in: support))
        return try swap(&partial) { "\(what), 且没有可用备份, 已新建空图库。照片原文件不受影响, 可重新导入。\($0)" }
    }

    /// 系统给出的说明有的自带句号
    private static func reason(_ e: Error) -> String { e.localizedDescription.trimmingCharacters(in: ["。", "."]) }

    // MARK: 替换数据库文件

    /// 自检用: 每改动一次磁盘调用一次, 用来模拟在这一步断电
    nonisolated(unsafe) static var onStep: (() -> Void)?

    private static func clearChecking(in support: URL) throws -> URL {
        let to = support.appending(path: checking)
        for tail in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: to.path + tail) { try FileManager.default.removeItem(atPath: to.path + tail) }
        return to
    }

    /// 复制一份备份并确认完好。坏的返回 nil, 完好的返回它是不是空图库; 磁盘满、无权限等错误照样抛出, 不能说成备份坏了。
    /// 检查在副本上做, 备份文件本身不会被改动
    private static func intactCopy(of b: URL, in support: URL) throws -> Bool? {
        let to = try clearChecking(in: support)
        do {
            try FileManager.default.copyItem(at: b, to: to)
            onStep?()
            // 检查结束即关闭连接, 日志随之并回主文件
            let c = try Catalog(url: to)
            if try c.damage() == nil { return try c.isEmpty() }
        } catch { guard isDamage(error.localizedDescription) else { _ = try? clearChecking(in: support); throw error } }
        _ = try clearChecking(in: support)
        return nil
    }

    private static func clear(_ cache: URL) { _ = df_cache_trim(cache.path(percentEncoded: false), 0) }

    /// checking 里已是完好的新图库。把原图库另存一份, 再写下 record。出错时一切照旧
    private static func prepare(_ why: String, in support: URL, note: (String?) -> String) throws {
        let fm = FileManager.default, db = support.appending(path: "Library.db"), new = support.appending(path: checking)
        guard size(URL(fileURLWithPath: new.path + "-wal")) == 0 else { throw CatalogError(message: "新图库没有写完整") }
        let base = "Library-\(why)-\(stamp.string(from: .now))-\(UUID().uuidString.prefix(4)).db"
        var kept: [URL] = []
        do {
            try flush(new)
            for tail in ["", "-wal"] {
                let from = URL(fileURLWithPath: db.path + tail), to = support.appending(path: base + tail)
                guard fm.fileExists(atPath: from.path), tail.isEmpty || size(from) > 0 else { continue }
                kept.append(to)
                // APFS 上复制不占空间; 其他磁盘空间不够时改用硬链接, 同样保住原内容
                do { try fm.copyItem(at: from, to: to) } catch { try? fm.removeItem(at: to); try fm.linkItem(at: from, to: to) }
                try flush(to)
                onStep?()
            }
            let r = support.appending(path: record)
            try Data(note(kept.isEmpty ? nil : base).utf8).write(to: r, options: .atomic)
            try flush(r)
            try? flush(support)
            onStep?()
        } catch {
            try? fm.removeItem(at: support.appending(path: record))
            for k in kept { try? fm.removeItem(at: k) } // 只是副本, 原文件还在原处
            throw error
        }
    }

    /// 把 checking 换成正式图库。每一步都可以重做; 返回给用户的说明, 没有进行中的替换时为空
    private static func finishSwap(in support: URL, _ cache: URL) throws -> String? {
        let fm = FileManager.default, r = support.appending(path: record), new = support.appending(path: checking), db = support.appending(path: "Library.db")
        guard fm.fileExists(atPath: r.path) else { return nil }
        let note = try String(contentsOf: r, encoding: .utf8)
        // checking 已不在 = 上次已经换好, 只差收尾
        if fm.fileExists(atPath: new.path) {
            // 旧日志 (已另存) 必须先拿走, 否则会被并进新图库; 新图库的日志已确认是空的
            for path in [db.path, new.path].flatMap({ [$0 + "-wal", $0 + "-shm"] }) where fm.fileExists(atPath: path) {
                try fm.removeItem(atPath: path)
                onStep?()
            }
            // rename 一步到位, Library.db 任何时刻都存在
            guard rename(new.path, db.path) == 0 else { throw CatalogError(message: "无法换上新的图库文件: \(String(cString: strerror(errno)))") }
            try? flush(support)
            onStep?()
        }
        clear(cache) // 在删掉 record 之前: 中断后重做时会再清一次
        try? fm.removeItem(at: support.appending(path: "analyzing.json")) // 按照片编号记的崩溃次数, 换了图库就对不上了
        let mark = support.appending(path: marker)
        if fm.fileExists(atPath: mark.path) { try fm.removeItem(at: mark); onStep?() }
        try fm.removeItem(at: r)
        onStep?()
        return note
    }

    private static func size(_ u: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: u.resolvingSymlinksInPath().path))?[.size] as? Int) ?? 0 }

    /// 把整个文件顺序读进系统缓存。逐页检查会跳着读遍全部页, 不在缓存里时比顺序读慢十倍以上 (600 MB 的图库约 5 秒对 0.5 秒)。
    /// 只读且不管读错: 好坏仍由随后的检查判断。在打开数据库之前调用: 按 POSIX 规则, 同一进程关闭这个文件的描述符会放掉 SQLite 在它上面的锁。
    /// 超过内存四分之一的部分不读, 以免把刚读进来的又挤出去
    static func preload(_ db: URL) {
        let f = Darwin.open(db.path, O_RDONLY)
        guard f >= 0 else { return }
        defer { close(f) }
        var info = stat()
        guard fstat(f, &info) == 0 else { return }
        let block = 1 << 20, lanes = 4
        let blocks = (min(Int(info.st_size), Int(ProcessInfo.processInfo.physicalMemory / 4)) + block - 1) / block
        DispatchQueue.concurrentPerform(iterations: min(lanes, blocks)) { lane in
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: block, alignment: 16384)
            defer { buffer.deallocate() }
            for i in stride(from: lane, to: blocks, by: lanes) where pread(f, buffer, block, off_t(i * block)) < 0 { return }
        }
    }

    /// 确认内容已写到磁盘, 而不只是在缓存里
    private static func flush(_ u: URL) throws {
        let f = Darwin.open(u.path, O_RDONLY)
        guard f >= 0 else { throw CatalogError(message: String(cString: strerror(errno))) }
        defer { close(f) }
        guard fcntl(f, F_FULLFSYNC) == 0 || fsync(f) == 0 else { throw CatalogError(message: "写入磁盘失败: \(String(cString: strerror(errno)))") }
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()
}
