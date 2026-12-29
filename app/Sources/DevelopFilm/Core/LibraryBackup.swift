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
        for old in list(in: support).dropFirst(keep) { try? FileManager.default.removeItem(at: old) }
        return to
    }

    /// 每天一份; 空图库不备份, 以免挤掉有用的旧备份
    static func daily() async {
        if let last = list().first.flatMap(date), Date.now.timeIntervalSince(last) < 20 * 3600 { return }
        guard let n = try? await Catalog.shared.counts().all, n > 0 else { return }
        do { try await make() } catch { NSLog("图库备份失败: %@", error.localizedDescription) }
    }

    /// 下次启动时恢复: 运行中的数据库不能直接替换
    static func scheduleRestore(_ u: URL, in support: URL = Catalog.supportDirectory) throws {
        try Data(u.lastPathComponent.utf8).write(to: support.appending(path: marker))
    }

    /// 打开图库。文件损坏时换上最近的备份; 坏文件改名保留, 从不删除。
    static func open(in support: URL) throws -> (catalog: Catalog, note: String?) {
        let db = support.appending(path: "Library.db"), fm = FileManager.default
        let mark = support.appending(path: marker)
        if let name = try? String(contentsOf: mark, encoding: .utf8) {
            try? fm.removeItem(at: mark)
            let from = folder(in: support).appending(path: name)
            if fm.fileExists(atPath: from.path) {
                // 先复制成临时文件并确认能打开, 再动现有图库: 磁盘满或备份损坏时原图库必须原样可用
                let staged = support.appending(path: "Library-restoring.db")
                func clean() { for tail in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: staged.path + tail) } }
                clean()
                defer { clean() }
                do {
                    try fm.copyItem(at: from, to: staged)
                    _ = try Catalog(url: staged)
                } catch {
                    return (try Catalog(url: db), "所选备份无法使用 (\(error.localizedDescription)), 图库没有改动。")
                }
                let old = try setAside(db, "恢复前")
                // 连同校验时可能留下的 -wal 一起搬
                for tail in ["-wal", "-shm", ""] where fm.fileExists(atPath: staged.path + tail) { try fm.moveItem(atPath: staged.path + tail, toPath: db.path + tail) }
                return (try Catalog(url: db), "图库已恢复到所选备份。恢复前的图库保留为「\(old)」。")
            }
        }
        do { return (try Catalog(url: db), nil) } catch {
            let reason = error.localizedDescription
            guard reason.contains("malformed") || reason.contains("not a database") else { throw error }
            let old = try setAside(db, "损坏")
            for b in list(in: support) {
                try fm.copyItem(at: b, to: db)
                if let c = try? Catalog(url: db) {
                    return (c, "图库数据库已损坏, 已自动恢复到 \(date(of: b)?.formatted() ?? "最近") 的备份。损坏的文件保留为「\(old)」。")
                }
                _ = try setAside(db, "损坏")
            }
            return (try Catalog(url: db), "图库数据库已损坏, 且没有可用备份, 已新建空图库。照片原文件不受影响, 可重新导入。损坏的文件保留为「\(old)」。")
        }
    }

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
