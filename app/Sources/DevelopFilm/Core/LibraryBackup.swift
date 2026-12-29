import CDFCore
import Foundation

/// 图库数据库的自动备份与恢复。编辑、评分、人物姓名都只存在数据库里, 丢了无法重来。
enum LibraryBackup {
    static let keep = 5
    private static let marker = "restore.txt"

    static func folder(in support: URL) -> URL { support.appending(path: "Backups", directoryHint: .isDirectory) }

    /// 从新到旧
    static func list(in support: URL = Catalog.supportDirectory) -> [URL] {
        let f = (try? FileManager.default.contentsOfDirectory(at: folder(in: support), includingPropertiesForKeys: nil)) ?? []
        return f.filter { $0.pathExtension == "db" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    static func date(of u: URL) -> Date? { stamp.date(from: String(u.deletingPathExtension().lastPathComponent.suffix(15))) }

    @discardableResult
    static func make(_ c: Catalog = .shared, in support: URL = Catalog.supportDirectory) async throws -> URL {
        try FileManager.default.createDirectory(at: folder(in: support), withIntermediateDirectories: true)
        let to = folder(in: support).appending(path: "Library-\(stamp.string(from: .now)).db")
        try await c.backup(to: to)
        // 新备份成功之后才清理旧的
        for old in list(in: support).filter({ $0.lastPathComponent != to.lastPathComponent }).dropFirst(keep - 1) { try? FileManager.default.removeItem(at: old) }
        return to
    }

    /// 每天一份; 空图库不备份, 以免挤掉有用的旧备份
    static func daily() async throws {
        // 时钟调错时留下的「未来」备份不算数, 否则会一直停到那一天
        if let last = list().lazy.compactMap(date).first(where: { $0.timeIntervalSinceNow < 3600 }), Date.now.timeIntervalSince(last) < 20 * 3600 { return }
        guard try await Catalog.shared.counts().all > 0 else { return }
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
        try Data(u.lastPathComponent.utf8).write(to: support.appending(path: marker))
    }

    static func isDamage(_ message: String) -> Bool { message.contains("malformed") || message.contains("not a database") }

    /// 打开图库并逐页检查。损坏时换上最近一份完好的备份; 坏文件改名保留, 从不删除。
    /// 换过图库后照片编号与编辑版本会重新使用, 缩略图缓存必须一并清空, 否则会显示别的照片。
    static func open(in support: URL, cache: URL = Catalog.cacheDirectory) throws -> (catalog: Catalog, note: String?) {
        let db = support.appending(path: "Library.db"), fm = FileManager.default
        let mark = support.appending(path: marker)
        if let name = try? String(contentsOf: mark, encoding: .utf8) {
            try? fm.removeItem(at: mark)
            let from = folder(in: support).appending(path: name)
            if fm.fileExists(atPath: from.path) {
                guard let good = intactCopy(of: from, in: support) else {
                    return (try Catalog(url: db), "所选备份已损坏, 没有恢复。当前图库保持不变。")
                }
                let old = try setAside(db, "恢复前")
                try fm.moveItem(at: good, to: db)
                clear(cache)
                return (try Catalog(url: db), "图库已恢复到所选备份。恢复前的图库保留为「\(old)」。")
            }
        }
        // 损坏常常只在某一页, 打开时不报错, 用到那一页才出错, 所以必须主动检查
        var partial: Catalog?
        do {
            let c = try Catalog(url: db)
            guard let why = c.damage() else { return (c, nil) }
            NSLog("图库数据库损坏: %@", why)
            partial = c
        } catch { guard isDamage(error.localizedDescription) else { throw error } }

        for b in list(in: support) {
            guard let good = intactCopy(of: b, in: support) else { continue }
            partial = nil // 先关闭再改名
            let old = try setAside(db, "损坏")
            try fm.moveItem(at: good, to: db)
            clear(cache)
            return (try Catalog(url: db), "图库数据库已损坏, 已自动恢复到 \(date(of: b)?.formatted() ?? "最近") 的备份, 之后的改动不在其中。损坏的文件保留为「\(old)」。")
        }
        // 没有完好的备份: 还能打开就继续用, 总比空图库好
        if let partial { return (partial, "图库数据库有部分损坏, 也没有完好的备份可以换上。应用会继续使用现有图库, 但部分照片的编辑或标记可能读不出来。请尽快导出需要的照片。") }
        let old = try setAside(db, "损坏")
        clear(cache)
        return (try Catalog(url: db), "图库数据库已损坏, 且没有可用备份, 已新建空图库。照片原文件不受影响, 可重新导入。损坏的文件保留为「\(old)」。")
    }

    /// 复制一份备份并确认完好。检查在副本上做, 备份文件本身不会被改动
    private static func intactCopy(of b: URL, in support: URL) -> URL? {
        let fm = FileManager.default, to = support.appending(path: "Library-checking.db")
        func clear() { for tail in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: to.path + tail) } }
        clear()
        do {
            try fm.copyItem(at: b, to: to)
            // 检查结束即关闭连接, 日志随之并回主文件
            guard try Catalog(url: to).damage() == nil else { clear(); return nil }
            return to
        } catch { clear(); return nil }
    }

    private static func clear(_ cache: URL) { _ = df_cache_trim(cache.path(percentEncoded: false), 0) }

    private static func setAside(_ db: URL, _ why: String) throws -> String {
        let fm = FileManager.default
        let base = "Library-\(why)-\(stamp.string(from: .now))-\(UUID().uuidString.prefix(4)).db"
        for tail in ["", "-wal", "-shm"] {
            let from = URL(fileURLWithPath: db.path + tail)
            if fm.fileExists(atPath: from.path) { try fm.moveItem(at: from, to: db.deletingLastPathComponent().appending(path: base + tail)) }
        }
        return base
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()
}
