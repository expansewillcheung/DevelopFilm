import Foundation

/// 自动选图的条件, 与 core/src/pick.rs 的 Options 一致
struct PickOptions: Hashable, Sendable {
    /// 张数; 为空时按比例
    var count: Int?
    var percent = 10.0
    var perBurst = 1
    var people = true
    var flawed = false
}

/// 自动选图的结果, 尚未写入图库
struct PickPreview: Decodable, Sendable {
    struct Pick: Decodable, Identifiable, Sendable { let id: Int64; let why: [String]; let person: String? }
    struct Left: Decodable, Identifiable, Sendable { let id: Int64; let why: String; let like: Int64? }
    struct Skipped: Decodable, Identifiable, Sendable { let id: Int64; let why: String }
    let target: Int
    let picks: [Pick]
    let left: [Left]
    /// 没有分析结果, 未参与挑选
    let skipped: [Skipped]
    /// 入选照片出现的人物数, 与范围内的人物总数
    let people: Int
    let everyone: Int
}

struct PickPlan: Sendable {
    var picks: [Int64]
    var flag = true
    var album: String?
    /// 默认为空: 只有用户明确要求才淘汰其余照片
    var rejects: [Int64] = []
}

/// 实际改动, 供撤销
struct AppliedPicks: Codable, Sendable { let picked: [Int64]; let rejected: [Int64]; let album: Int64?; let added: [Int64] }

/// 理由的中文说明
enum PickReason {
    static func title(_ code: String, person: String? = nil) -> String {
        switch code {
        case "kept": "你已选中"
        case "best": "本组最佳"
        case "extra": "同组另选"
        case "person": person.map { "有\($0)" } ?? "新人物"
        case "sharp": "清晰"
        case "eyes": "睁眼"
        case "aesthetic": "画面好看"
        case "flawed": "有瑕疵, 补足张数"
        case "closed": "可能闭眼"
        default: code
        }
    }
    /// 落选与未参与的分类, 按显示顺序
    static let left: [(code: String, title: String)] = [
        ("burst", "同组连拍已有入选"), ("similar", "与入选照片画面相近"), ("lower", "评分或多样性不及入选照片"), ("flawed", "模糊或非创作照片"),
    ]
    static let skipped: [(code: String, title: String)] = [
        ("pending", "还没分析完"), ("unreachable", "原文件读不到"), ("damaged", "文件无法分析"), ("trashed", "在废纸篓里"),
    ]
}

/// `--self-test` 的自动选图部分
enum PickSelfTest {
    static func run(in dir: URL, _ check: (Bool, String) -> Void) async throws {
        let c = try Catalog(url: dir.appending(path: "Pick.db"))
        try await fill(c)
        let ids = Array(Int64(1)...5)
        let p = try await c.choosePicks(from: ids, PickOptions(count: 2))
        check(p.picks.map(\.id) == [2, 3] && p.picks[0].why.contains("best") && p.left.first { $0.id == 1 }?.like == 2, "自动选图: 每组取最佳并说明理由")
        check(p.skipped.map(\.id) == [5] && p.skipped[0].why == "pending", "没分析的照片单独列出")
        var f = AssetFilter()
        f.bestOfBurst = true
        check(Set(try await c.cells(f).map(\.id)) == [2, 3, 4, 5], "筛选: 每组连拍只看最佳")
        (f.bestOfBurst, f.suggestion) = (false, .reject)
        check(try await c.cells(f).map(\.id) == [1], "筛选: 建议淘汰")
        let done = try await c.applyPicks(PickPlan(picks: [2, 3], album: "精选", rejects: [1, 4, 5]))
        let flags = { try await c.cells(AssetFilter()).sorted { $0.id < $1.id }.map(\.flag) }
        check(try await flags() == [.reject, .pick, .pick, .reject, .none] && done.album != nil, "应用: 标记并建相簿")
        try await c.undoPicks(done)
        let (left, albums) = (try await flags(), try await c.albums())
        check(left.allSatisfy { $0 == .none } && albums.isEmpty, "撤销: 标记与相簿都还原")

        // 撤销栈用的是共享图库, 只在指定了独立图库时检查, 绝不碰用户的图库
        guard ProcessInfo.processInfo.environment["DEVELOPFILM_HOME"] != nil, try await Catalog.shared.counts().all == 0 else { return print("  - 未指定空的独立图库, 跳过撤销栈检查") }
        try await fill(.shared)
        let store = await LibraryStore.shared
        func state() async throws -> (Int, Int) { (try await Catalog.shared.counts().picks, try await Catalog.shared.albums().first?.count ?? -1) }
        func settle(_ want: (Int, Int)) async throws -> Bool {
            for _ in 0..<100 {
                if try await state() == want { return true }
                try await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
        try await store.applyPicks(PickPlan(picks: [2, 3], album: "精选"))
        check(try await state() == (2, 2), "图库: 应用")
        await store.undoManager.undo()
        check(try await settle((0, -1)), "图库: 一次撤销同时还原标记与相簿")
        await store.undoManager.redo()
        check(try await settle((2, 2)), "图库: 重做")
        // 不等前一步写完就连续操作
        await MainActor.run { store.undoManager.undo(); store.undoManager.redo(); store.undoManager.undo() }
        try await Task.sleep(for: .milliseconds(300))
        check(try await settle((0, -1)), "图库: 连续撤销与重做不乱序")
        // 手动标记过的: 应用与撤销都不动
        try await Catalog.shared.mark([1], flag: .reject)
        try await Catalog.shared.mark([3], flag: .pick)
        func marks() async throws -> [Flag] { try await Catalog.shared.cells(AssetFilter()).sorted { $0.id < $1.id }.map(\.flag) }
        try await store.applyPicks(PickPlan(picks: [1, 2, 3], album: "精选", rejects: [3, 4, 5]))
        let after = try await marks()
        await store.undoManager.undo()
        let restored = try await settle((1, -1)), back = try await marks()
        check(after == [.reject, .pick, .pick, .reject, .none] && restored && back == [.reject, .none, .pick, .none, .none], "图库: 手动标记在应用与撤销后都不变")
        // 后面的检查也需要空图库
        await MainActor.run { store.undoManager.removeAllActions() }
        try await Catalog.shared.remove(try await Catalog.shared.cells(AssetFilter()).map(\.id), moveFilesToTrash: false)
    }

    /// 1、2 是连拍, 5 没分析
    private static func fill(_ c: Catalog) async throws {
        _ = try await c.importItems([0, 0.3, 900, 1800, 2700].enumerated().map { ["path": "/x/\($0).jpg", "name": "\($0).jpg", "taken": $1, "camera": "x"] })
        for (id, sharp, v) in [(1, 0.5, [1, 0, 0]), (2, 0.9, [1, 0.01, 0]), (3, 0.8, [0, 1, 0]), (4, 0.55, [0, 0, 1])] as [(Int, Double, [Float])] {
            try await c.saveAnalysis(["id": id, "metrics": ["sharp": sharp, "aesthetic": 0.4], "faces": [Any](), "tags": [Any](), "print": v.withUnsafeBytes { Data($0) }.base64EncodedString()])
        }
        try await c.judge(strictness: 0.5)
    }
}
