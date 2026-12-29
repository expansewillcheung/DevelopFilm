import CoreGraphics
import Foundation

/// 测量清单: 每行一张图的 JSON。没有的标注直接省略, 各项指标只用带相应标注的图。
/// 不认识的字段一律报错: 拼错的字段名若被忽略, 标注会悄悄少掉一批。
struct FaceManifest {
    struct Label {
        /// 摆正后图像的归一化坐标, 左上原点。整张图只标一张脸时可省略, 视为检出的最大那张
        var box: CGRect?
        var closed: Bool?
        var looking: Bool?
        /// 度
        var gaze: (yaw: Double, pitch: Double)?
        var head: (yaw: Double, pitch: Double)?
        var identity: String?
        /// 太小或太糊而不要求检出的脸: 不算漏检, 与它重合的检出也不算误检
        var ignored = false

        func looks(limit: Double) -> Bool? { looking ?? gaze.map { hypot($0.yaw, $0.pitch) <= limit } }
    }
    struct Entry {
        var url: URL
        var group: String?
        /// nil = 没有标注人脸; 空 = 确认图中没有脸
        var faces: [Label]?
        /// 图中每张脸都画了框, 多余的检出才能算误检
        var complete = true

        var keys: [String] { (group.map { ["组 \($0)"] } ?? []) + (faces ?? []).compactMap { $0.identity.map { "人 \($0)" } } }
    }

    var entries: [Entry]

    init(_ url: URL) throws { try self.init(text: String(contentsOf: url, encoding: .utf8), folder: url.deletingLastPathComponent()) }

    init(text: String, folder: URL) throws {
        entries = []
        var seen = Set<String>()
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            guard !line.allSatisfy(\.isWhitespace) else { continue }
            do {
                let e = try Self.entry(line, folder)
                guard seen.insert(e.url.path).inserted else { throw CatalogError(message: "图片重复出现") }
                entries.append(e)
            } catch { throw CatalogError(message: "清单第 \(i + 1) 行: \((error as? CatalogError)?.message ?? "不是有效的 JSON")") }
        }
        guard !entries.isEmpty else { throw CatalogError(message: "清单是空的") }
    }

    private static func entry(_ line: Substring, _ folder: URL) throws -> Entry {
        let o = try object(JSONSerialization.jsonObject(with: Data(line.utf8)), ["path", "group", "faces", "complete"])
        guard let path = o["path"] as? String, !path.isEmpty else { throw CatalogError(message: "缺少 path") }
        var e = Entry(url: URL(fileURLWithPath: path, relativeTo: folder).standardizedFileURL)
        e.group = try value(o, "group")
        e.complete = try value(o, "complete") ?? true
        if let f: [Any] = try value(o, "faces") {
            let faces = try f.map(label)
            guard faces.count < 2 || faces.allSatisfy({ $0.box != nil }) else { throw CatalogError(message: "标注多张脸时每张都要有 box") }
            e.faces = faces
        }
        return e
    }

    private static func label(_ any: Any) throws -> Label {
        let o = try object(any, ["box", "eyes", "looking", "gaze_yaw", "gaze_pitch", "head_yaw", "head_pitch", "identity", "ignore"])
        var l = Label()
        if let b: [Double] = try value(o, "box") {
            // 框可以略微伸出画面; 数值很大说明误用了像素坐标
            guard b.count == 4, b[2] > 0, b[3] > 0, b.allSatisfy({ abs($0) <= 1.5 }) else { throw CatalogError(message: "box 应为 [左, 上, 宽, 高], 按图像宽高归一化到 0…1") }
            l.box = CGRect(uv: b)
        }
        switch try value(o, "eyes") as String? {
        case nil: break
        case "open": l.closed = false
        case "closed": l.closed = true
        case let s?: throw CatalogError(message: "eyes 只能是 open 或 closed, 不能是 \(s)")
        }
        func angles(_ k: String) throws -> (Double, Double)? {
            let y: Double? = try value(o, k + "_yaw"), p: Double? = try value(o, k + "_pitch")
            guard (y == nil) == (p == nil) else { throw CatalogError(message: "\(k)_yaw 与 \(k)_pitch 要同时给出") }
            return y.map { ($0, p!) }
        }
        l.looking = try value(o, "looking")
        l.gaze = try angles("gaze")
        l.head = try angles("head")
        l.identity = try value(o, "identity")
        l.ignored = try value(o, "ignore") ?? false
        return l
    }

    private static func object(_ any: Any, _ known: Set<String>) throws -> [String: Any] {
        guard let o = any as? [String: Any] else { throw CatalogError(message: "应为 JSON 对象") }
        if let bad = o.keys.sorted().first(where: { !known.contains($0) }) { throw CatalogError(message: "不认识的字段 \(bad)") }
        return o
    }
    /// 省略与 null 等同; 类型不对则报错
    private static func value<T>(_ o: [String: Any], _ k: String) throws -> T? {
        guard let v = o[k], !(v is NSNull) else { return nil }
        guard let t = v as? T else { throw CatalogError(message: "\(k) 的类型不对") }
        return t
    }
}
