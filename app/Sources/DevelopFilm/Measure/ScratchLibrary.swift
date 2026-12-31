import CDFCore
import Foundation

/// 临时图库: 让 Rust 核心里真正的评判与聚类代码处理测量数据, 用完即删。
/// 直接走 C 接口, 因为 Catalog 不返回逐次评判结果, 也不能指定聚类阈值。
final class ScratchLibrary {
    private let handle: OpaquePointer
    private let folder: URL

    init(in parent: URL) throws {
        folder = parent.appending(path: ".scratch-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var error: UnsafeMutablePointer<CChar>?
        guard let h = df_catalog_open(folder.appending(path: "Library.db").path(percentEncoded: false), &error) else {
            defer { df_string_free(error) }
            try? FileManager.default.removeItem(at: folder)
            throw CatalogError(message: error.map { String(cString: $0) } ?? "无法建立临时图库")
        }
        handle = h
    }
    deinit {
        df_catalog_close(handle)
        try? FileManager.default.removeItem(at: folder)
    }

    @discardableResult private func call(_ request: [String: Any]) throws -> Any {
        guard JSONSerialization.isValidJSONObject(request) else { throw CatalogError(message: "分析结果包含无效数值") }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        guard let p = df_catalog_call(handle, json) else { throw CatalogError(message: "图库内部错误") }
        defer { df_string_free(p) }
        let r = try JSONSerialization.jsonObject(with: Data(bytes: p, count: strlen(p))) as? [String: Any]
        if let e = r?["error"] as? String { throw CatalogError(message: e) }
        return r?["ok"] ?? NSNull()
    }

    /// 编号依次为 1…n
    func add(_ n: Int) throws { try call(["op": "import", "items": (1...max(1, n)).map { ["path": "/\($0)", "name": "\($0)"] }]) }

    /// 写入一张图的分析结果, 返回 cull::evaluate 的评分与问题位
    @discardableResult func save(_ id: Int, metrics: [String: Any] = [:], faces: [[String: Any]]) throws -> (score: Double, issues: Issues) {
        let r = try call(["op": "save_analysis", "id": id, "metrics": metrics, "faces": faces, "tags": [Any](), "print": ""]) as? [String: Any]
        guard let s = r?["score"] as? Double, let b = r?["issues"] as? Int else { throw CatalogError(message: "评判没有返回结果") }
        return (s, Issues(rawValue: UInt32(b)))
    }

    /// 重新聚类, 返回每张图每张脸的人物编号, 顺序与写入时一致; 没有特征的脸为 -1
    func cluster(_ threshold: Float, count: Int) throws -> [[Int]] {
        try call(["op": "cluster", "threshold": Double(threshold)])
        return try (0..<count).map { i in
            let faces = (try call(["op": "detail", "id": i + 1]) as? [String: Any])?["faces"] as? [[String: Any]] ?? []
            return faces.sorted { ($0["id"] as? Int ?? 0) < ($1["id"] as? Int ?? 0) }.map { $0["person"] as? Int ?? -1 }
        }
    }
}
