import CoreGraphics
import Foundation
import Observation
import Vision

/// 后台逐张分析: Vision (系统 Core ML 模型) + Metal 清晰度 → 写入图库 → 归组评判与人脸聚类。
@MainActor @Observable final class AnalysisQueue {
    static let shared = AnalysisQueue()
    private(set) var pending = 0
    private(set) var total = 0
    private(set) var isRunning = false
    var isPaused = false { didSet { if !isPaused { start() } } }
    @ObservationIgnored private var again = false

    func start() {
        guard !isPaused else { return }
        guard !isRunning else { again = true; return }
        isRunning = true
        Task(priority: .utility) { await loop() }
    }

    /// 硬盘接上后, 之前读不到的照片自动补分析
    func retryUnreachable() async {
        if let n = try? await Catalog.shared.requeueReachable(), n > 0 { start() }
    }

    private func loop() async {
        var worked = false
        repeat {
            again = false
            pending = (try? await Catalog.shared.counts().pending) ?? 0
            total = pending
            while !isPaused, let batch = try? await Catalog.shared.pending(limit: 48), !batch.isEmpty {
                worked = true
                var stuck = true
                await withTaskGroup(of: Bool.self) { g in
                    var it = batch.makeIterator()
                    for _ in 0..<Self.width { if let p = it.next() { g.addTask(priority: .utility) { await Self.process(p) } } }
                    while let ok = await g.next() {
                        if ok { stuck = false }
                        pending = max(0, pending - 1)
                        if !isPaused, let p = it.next() {
                            await Self.cooldown()
                            g.addTask(priority: .utility) { await Self.process(p) }
                        }
                    }
                }
                if stuck { break } // 数据库写不进去时不要空转
            }
        } while again && !isPaused
        if worked { await finish() }
        pending = (try? await Catalog.shared.counts().pending) ?? 0
        isRunning = false
        if again { start() }
    }

    private func finish() async {
        let s = UserDefaults.standard.object(forKey: "cullStrictness") as? Double ?? 0.5
        try? await Catalog.shared.judge(strictness: Float(s))
        try? await Catalog.shared.recluster()
    }

    private nonisolated static var width: Int {
        let p = ProcessInfo.processInfo
        return p.isLowPowerModeEnabled || p.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? 1 : 3
    }
    private nonisolated static func cooldown() async {
        switch ProcessInfo.processInfo.thermalState {
        case .serious: try? await Task.sleep(for: .milliseconds(500))
        case .critical: try? await Task.sleep(for: .seconds(5))
        default: break
        }
    }

    /// 返回是否已写入数据库 (包括标记为跳过)
    private nonisolated static func process(_ p: Catalog.Pending) async -> Bool {
        let url = URL(fileURLWithPath: p.path)
        // 上两次都在分析这张时退出, 多半是它让系统框架崩溃
        guard CrashGuard.shared.enter(p.id) else { return (try? await Catalog.shared.skipAnalysis(p.id, missing: false)) != nil }
        defer { CrashGuard.shared.leave(p.id) }
        do {
            guard let image = PhotoAnalyzer.input(url, raw: p.raw) else { throw CatalogError(message: "无法读取") }
            try await Catalog.shared.saveAnalysis(await PhotoAnalyzer.analyze(image, id: p.id))
            return true
        } catch {
            // 硬盘没接或文件被移走不等于照片不好, 以后再试
            let missing = !FileManager.default.isReadableFile(atPath: p.path)
            return (try? await Catalog.shared.skipAnalysis(p.id, missing: missing)) != nil
        }
    }
}

/// 设置里显示的分析状态
struct AnalysisStatus: Equatable {
    let text: String
    let notes: [String]

    /// live: 正在分析时队列里的剩余张数。没有在分析时以图库为准: 暂停期间导入的照片队列并不知道
    init(_ counts: LibraryCounts?, live: Int?, paused: Bool) {
        let c = counts ?? LibraryCounts(), pending = live ?? c.pending
        var notes: [String] = []
        if c.unreachable > 0 { notes.append("\(c.unreachable) 张读不到: 原文件不在原来的位置, 或所在的硬盘没有连接。硬盘接上后会自动补分析。") }
        if c.damaged > 0 { notes.append("\(c.damaged) 张无法分析: 文件可能已损坏。「重新分析全部照片」会再试一次。") }
        self.notes = notes
        text = pending > 0 ? (paused ? "已暂停, 剩余 \(pending) 张" : live != nil ? "分析中, 剩余 \(pending) 张" : "还有 \(pending) 张等待分析")
            : notes.isEmpty ? "全部照片已分析" : "其余照片已分析"
    }
}

/// 损坏的文件可能让 Vision / ImageIO 直接中止进程, 若不记录, 每次启动都会在同一张上再次崩溃。
/// 分析前把编号写进文件, 完成后抹掉; 连续两次没能抹掉的照片不再分析。
final class CrashGuard: @unchecked Sendable {
    static let shared = CrashGuard()
    private let lock = NSLock()
    private let file = Catalog.supportDirectory.appending(path: "analyzing.json")
    private var strikes: [Int64: Int]

    init() { strikes = (try? JSONDecoder().decode([Int64: Int].self, from: Data(contentsOf: file))) ?? [:] }

    func enter(_ id: Int64) -> Bool {
        lock.withLock {
            if strikes[id, default: 0] >= 2 { strikes[id] = nil; write(); return false }
            strikes[id, default: 0] += 1
            write()
            return true
        }
    }
    func leave(_ id: Int64) { lock.withLock { strikes[id] = nil; write() } }
    /// 正常退出时打断的分析不算崩溃
    func quit() { lock.withLock { try? FileManager.default.removeItem(at: file) } }
    private func write() { try? JSONEncoder().encode(strikes).write(to: file) }
}

enum PhotoAnalyzer {
    /// 分析用的图: 长边 1600, 已摆正
    static func input(_ url: URL, raw: Bool) -> CGImage? {
        let made = ImageSupport.thumbnail(url, pixel: 1600, embedded: raw)
        // 少数机型只内嵌很小的预览, 会被误判为模糊
        if raw, made.map({ max($0.width, $0.height) < 1000 }) ?? true { return ImageSupport.thumbnail(url, pixel: 1600, embedded: false) ?? made }
        return made
    }

    static func analyze(_ image: CGImage, id: Int64) async -> [String: Any] {
        let handler = ImageRequestHandler(image)
        async let faces = FaceAnalyzer.analyze(image, handler: handler)
        async let look = try? await handler.perform(CalculateImageAestheticsScoresRequest())
        async let classes = try? await handler.perform(ClassifyImageRequest())
        async let print = try? await handler.perform(GenerateImageFeaturePrintRequest())
        // 没有神经引擎时这个请求会在 Vision 内部直接中止进程, 无法用 try 捕获, 只能事先避开
        async let smudge = ImageSupport.hasNeuralEngine ? try? await handler.perform(DetectLensSmudgeRequest()) : nil
        let found = await faces
        FaceTrace.current?.faces = found

        // 清晰度: 有人脸看双眼一带, 否则取 3×3 分区里最清楚的一格 (主体未必居中, 浅景深也不误判)
        let eyes = found.map { f -> CGRect in
            let g = f.geometry
            return CGRect(x: g.rect.minX + g.rect.width * 0.1, y: g.rect.minY + g.rect.height * 0.15, width: g.rect.width * 0.8, height: g.rect.height * 0.45)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        }.map { $0.isNull ? CGRect(x: 0, y: 0, width: 1, height: 1) : $0 }
        let grid = (0..<9).map { CGRect(x: Double($0 % 3) / 3, y: Double($0 / 3) / 3, width: 1.0 / 3, height: 1.0 / 3) }
        let measured = await Renderer.shared.focus(of: image, regions: eyes + grid)
        let ok = measured != nil // 计算失败不等于照片模糊
        let sharp = (measured ?? []).map { $0 ?? 0 }
        let whole = ok ? sharp.suffix(9).max() ?? 0 : 0.5
        // 每一格都量不出来: 缩小后仍有明显轮廓的是失焦, 连轮廓也没有的 (雾、晴空、纯色) 无从判断
        let featureless = ok && measured!.suffix(9).allSatisfy { $0 == nil } && !hasOutlines(image)

        var faceItems: [[String: Any]] = []
        for (i, f) in found.enumerated() {
            let r = f.geometry.rect
            let e = await { () async -> [Float] in
                guard let c = FaceAnalyzer.alignedCrop(image, f.geometry) else { return [] }
                return await FaceEmbedder.shared.embed(c)
            }()
            faceItems.append(["rect": [r.minX, r.minY, r.width, r.height].map { Double($0) }, "quality": Double(f.quality), "eyes_open": Double(f.eyesOpen),
                              "gaze": Double(f.gaze), "sharp": Double(ok ? sharp[i] : 0.5), "embedding": e.base64])
        }
        let light = exposure(image)
        let l = await look
        let tags = (await classes ?? []).filter { $0.confidence > 0.3 && $0.hasMinimumPrecision(0.7, forRecall: 0.01) }.sorted { $0.confidence > $1.confidence }.prefix(8)
        let metrics: [String: Any] = [
            "sharp": Double(whole), "featureless": featureless, "aesthetic": Double(l?.overallScore ?? 0), "utility": l?.isUtility ?? false, "smudge": Double((await smudge)?.confidence ?? 0),
            "clip_high": Double(light.high), "clip_low": Double(light.low), "ev": Double(light.ev),
        ]
        return ["id": id, "metrics": metrics, "faces": faceItems, "model": await FaceEmbedder.shared.effectiveModel, "tags": tags.map { [$0.identifier, Double($0.confidence)] as [Any] }, "print": (await print)?.floats.base64 ?? ""]
    }

    /// 缩小到 1/8 后是否还有轮廓。失焦只抹掉细节, 大的明暗交界缩小后又会变得陡峭;
    /// 雾和天空的明暗变化平缓, 缩小后仍然平缓。
    /// 门槛高于原尺寸的 0.03: 反差低到原尺寸看不见的清晰边缘, 在这里也不能算作失焦的证据。
    private static func hasOutlines(_ image: CGImage) -> Bool {
        let (w, h) = (image.width / 8, image.height / 8)
        guard w > 2, h > 2, let c = ImageSupport.bitmap(w, h, ImageSupport.sRGB) else { return false }
        c.interpolationQuality = .high
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let p = c.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        func luma(_ x: Int, _ y: Int) -> Float {
            let q = p + y * c.bytesPerRow + x * 4
            return (0.2126 * Float(q[0]) + 0.7152 * Float(q[1]) + 0.0722 * Float(q[2])) / 255
        }
        var n = 0
        for y in 1..<h - 1 {
            for x in 1..<w - 1 where hypot(luma(x + 1, y) - luma(x - 1, y), luma(x, y + 1) - luma(x, y - 1)) * 0.5 > 0.05 { n += 1 }
        }
        // 实测超过门槛的占比: 纯色、晴空、雾为 0, 大面积失焦的画面 2% 以上
        return Double(n) > Double(w * h) * 0.005
    }

    private static func exposure(_ image: CGImage) -> (high: Float, low: Float, ev: Float) {
        let k = 160 / CGFloat(max(image.width, image.height))
        let (w, h) = (max(1, Int(CGFloat(image.width) * k)), max(1, Int(CGFloat(image.height) * k)))
        guard let c = ImageSupport.bitmap(w, h, ImageSupport.sRGB) else { return (0, 0, 0) }
        c.interpolationQuality = .medium
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let p = c.data?.assumingMemoryBound(to: UInt8.self) else { return (0, 0, 0) }
        var hi = 0, lo = 0
        var sum: Float = 0
        for y in 0..<h {
            for x in 0..<w {
                let q = p + y * c.bytesPerRow + x * 4
                // 三个通道都溢出才算真正死白, 单通道饱和多半是鲜艳颜色
                if min(q[0], q[1], q[2]) >= 252 { hi += 1 }
                if max(q[0], q[1], q[2]) <= 6 { lo += 1 }
                let l = 0.2126 * pow(Float(q[0]) / 255, 2.2) + 0.7152 * pow(Float(q[1]) / 255, 2.2) + 0.0722 * pow(Float(q[2]) / 255, 2.2)
                sum += log2(max(l, 1e-4) / 0.184)
            }
        }
        let n = Float(w * h)
        return (Float(hi) / n, Float(lo) / n, sum / n)
    }
}
