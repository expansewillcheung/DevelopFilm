import CoreGraphics
import Foundation

/// 命令行 `--measure-faces <清单.jsonl> --out <文件夹>`: 用应用真实的分析代码处理带标注的图, 统计准确率。
/// `--measure-faces-check` 用已知答案的数字验证统计代码本身。
/// 两者都要求设置 DEVELOPFILM_HOME, 不碰用户自己的图库。清单格式见 FaceManifest。
enum FaceMeasure {
    static var isRequested: Bool { CommandLine.arguments.contains { $0 == "--measure-faces" || $0 == "--measure-faces-check" } }

    static func main() async -> Int32 {
        guard ProcessInfo.processInfo.environment["DEVELOPFILM_HOME"] != nil else {
            warn("需要设置 DEVELOPFILM_HOME 指定独立图库")
            return 2
        }
        if CommandLine.arguments.contains("--measure-faces-check") { return await FaceMeasureCheck.run() }
        do {
            let (manifest, out, options) = try arguments()
            return try await run(FaceManifest(manifest), out, options, source: manifest)
        } catch {
            warn("错误: \(error.localizedDescription)")
            return 2
        }
    }

    private static func warn(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

    private static func arguments() throws -> (URL, URL, FaceEvaluation.Options) {
        var manifest: URL?, out: URL?, o = FaceEvaluation.Options()
        var it = CommandLine.arguments.dropFirst().makeIterator()
        while let a = it.next() {
            func text() throws -> String {
                guard let v = it.next() else { throw CatalogError(message: "\(a) 缺少参数") }
                return v
            }
            func number(_ range: ClosedRange<Double>) throws -> Double {
                guard let v = Double(try text()), range.contains(v) else { throw CatalogError(message: "\(a) 应在 \(range.lowerBound) 到 \(range.upperBound) 之间") }
                return v
            }
            switch a {
            case "--measure-faces": manifest = URL(fileURLWithPath: try text())
            case "--out": out = URL(fileURLWithPath: try text(), isDirectory: true)
            case "--split": o.split = true
            case "--gaze-limit": o.gazeLimit = try number(0...90)
            case "--max-false-alarm": o.falseAlarm = try number(0...1)
            case "--bootstrap": o.rounds = Int(try number(100...100_000))
            default: throw CatalogError(message: "不认识的参数 \(a)")
            }
        }
        guard let manifest, let out else { throw CatalogError(message: "用法: --measure-faces <清单.jsonl> --out <文件夹> [--split] [--gaze-limit 10] [--max-false-alarm 0.02] [--bootstrap 1000]") }
        return (manifest, out, o)
    }

    private static func run(_ manifest: FaceManifest, _ out: URL, _ options: FaceEvaluation.Options, source: URL) async throws -> Int32 {
        let fm = FileManager.default, report = out.appending(path: "report.txt")
        guard !fm.fileExists(atPath: report.path(percentEncoded: false)) else { throw CatalogError(message: "\(out.path) 里已有测量结果, 请换一个文件夹") }
        try fm.createDirectory(at: out, withIntermediateDirectories: true)

        let clock = ContinuousClock(), start = clock.now
        var shots: [FaceShot] = []
        // 与 AnalysisQueue 相同的并发数
        for from in stride(from: 0, to: manifest.entries.count, by: 48) {
            let batch = manifest.entries[from..<min(from + 48, manifest.entries.count)]
            var done: [Int: FaceShot] = [:]
            await withTaskGroup(of: (Int, FaceShot).self) { g in
                var it = batch.indices.makeIterator()
                func add() { if let i = it.next() { g.addTask { (i, await shoot(manifest.entries[i])) } } }
                for _ in 0..<3 { add() }
                while let (i, s) = await g.next() { done[i] = s; add() }
            }
            shots += batch.indices.map { done[$0]! }
            warn("\(shots.count)/\(manifest.entries.count)")
        }
        guard shots.contains(where: { $0.size != nil }) else { throw CatalogError(message: "没有一张图读得出来") }
        try judge(&shots, scratch: out)
        let elapsed = clock.now - start

        let e = try FaceEvaluation(shots, options, scratch: out)
        let head = """
        DevelopFilm 人脸分析测量
        清单: \(source.path)
        系统: macOS \(ProcessInfo.processInfo.operatingSystemVersionString) (Vision 模型随系统版本变化, 换系统需重测)
        神经引擎: \(ImageSupport.hasNeuralEngine ? "有" : "没有")
        分析用时: \(String(format: "%.1f", Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)) 秒
        区间: 95%, 按组重抽样 \(options.rounds) 次; 组 = 清单里由 group 或 identity 连在一起的图, 人物指标按人。† = 比例恰为 0 或 1, 改用按组数计算的 Wilson 区间


        """
        let text = head + e.text
        for (name, body) in [("faces.csv", faces(e)), ("labels.csv", labels(e)), ("images.csv", images(e)), ("sweep.csv", e.sweep), ("cluster_sweep.csv", e.clusterSweep), ("metrics.csv", e.metricsCSV), ("report.txt", text)] {
            try body.write(to: out.appending(path: name), atomically: true, encoding: .utf8)
        }
        print(text)
        return 0
    }

    /// 读图与分析走的都是应用自己的函数
    private static func shoot(_ entry: FaceManifest.Entry) async -> FaceShot {
        var s = FaceShot(entry: entry)
        guard let image = PhotoAnalyzer.input(entry.url, raw: ImageSupport.isRaw(entry.url)) else { return s }
        let trace = FaceTrace()
        let r = await FaceTrace.$current.withValue(trace) { await PhotoAnalyzer.analyze(image, id: 0) }
        s.size = CGSize(width: image.width, height: image.height)
        (s.path, s.found, s.kept) = (trace.path, trace.found, trace.kept)
        s.metrics = r["metrics"] as? [String: Any] ?? [:]
        let items = r["faces"] as? [[String: Any]] ?? []
        precondition(items.count == trace.faces.count, "旁路记录与分析结果不一致")
        s.faces = zip(items, trace.faces).map { item, f in
            let bytes = Data(base64Encoded: item["embedding"] as? String ?? "") ?? Data()
            let v = bytes.withUnsafeBytes { p in (0..<bytes.count / 4).map { p.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
            return .init(rect: f.geometry.rect, quality: f.quality, eyesOpen: f.eyesOpen, gaze: f.gaze, sharp: Float(item["sharp"] as? Double ?? 0), raw: f.raw, embedding: v, item: item)
        }
        return s
    }

    /// 由 cull::evaluate 给出整张图与单张脸的问题位, 不在这里另写一遍规则
    static func judge(_ shots: inout [FaceShot], scratch: URL) throws {
        let library = try ScratchLibrary(in: scratch)
        try library.add(1)
        for i in shots.indices where shots[i].size != nil {
            (shots[i].score, shots[i].issues) = try library.save(1, metrics: shots[i].metrics, faces: shots[i].faces.map(\.item))
            for k in shots[i].faces.indices {
                let b = try library.save(1, faces: [shots[i].faces[k].item]).issues
                (shots[i].faces[k].closed, shots[i].faces[k].away) = (b.contains(.eyesClosed), b.contains(.lookingAway))
            }
        }
    }

    // MARK: 明细表

    private static func half(_ s: FaceShot, _ e: FaceEvaluation) -> String { !e.options.split ? "" : s.isCalibration ? "calibration" : "test" }

    /// 每张检出的脸一行, 含套用阈值之前的原始值。不写出人脸特征向量
    private static func faces(_ e: FaceEvaluation) -> String {
        var out = "path,face,group_id,half,detector,x,y,w,h,extent,quality,eyes_open,gaze,sharp,ear_left,ear_right,eye_width_left_px,eye_width_right_px,ear_used,yaw,pitch,turn,pupil_drift,flag_closed,flag_away,has_embedding,cluster,label,iou,label_eyes,label_looking,label_gaze_yaw,label_gaze_pitch,label_head_yaw,label_head_pitch,label_identity\n"
        var linked: [Int: [Int: FaceEvaluation.Link]] = [:]
        for l in e.links { if let f = l.face { linked[l.shot, default: [:]][f] = l } }
        for (i, s) in e.shots.enumerated() {
            for (k, f) in s.faces.enumerated() {
                let l = linked[i]?[k], t = l.map { s.entry.faces![$0.label] }, r = f.raw
                func at(_ v: [Float]?, _ n: Int) -> Float? { v.flatMap { $0.indices.contains(n) ? $0[n] : nil } }
                let place: [Any?] = [s.entry.url.path, k, s.unit, half(s, e), s.path?.rawValue, f.rect.minX, f.rect.minY, f.rect.width, f.rect.height, FaceEvaluation.extent(f.rect)]
                let values: [Any?] = [f.quality, f.eyesOpen, f.gaze, f.sharp, at(r?.ratios, 0), at(r?.ratios, 1), at(r?.widths, 0), at(r?.widths, 1), r?.ratio, r?.yaw, r?.pitch, r?.turn, r?.drift]
                let calls: [Any?] = [f.closed, f.away, !f.embedding.isEmpty, e.clusters[i][k], l?.label, l?.iou]
                let truth: [Any?] = [t?.closed.map { $0 ? "closed" : "open" }, t?.looks(limit: e.options.gazeLimit), t?.gaze?.yaw, t?.gaze?.pitch, t?.head?.yaw, t?.head?.pitch, t?.identity]
                out += FaceEvaluation.csv(place + values + calls + truth)
            }
        }
        return out
    }

    /// 每张标注的脸一行, 未检出的也在内
    private static func labels(_ e: FaceEvaluation) -> String {
        var out = "path,label,group_id,half,outcome,iou,face,x,y,w,h,extent,eyes,looking,identity\n"
        for l in e.links {
            let s = e.shots[l.shot], t = s.entry.faces![l.label]
            let place: [Any?] = [s.entry.url.path, l.label, s.unit, half(s, e), l.outcome, l.iou, l.found]
            let box: [Any?] = [t.box?.minX, t.box?.minY, t.box?.width, t.box?.height, t.box.map(FaceEvaluation.extent)]
            out += FaceEvaluation.csv(place + box + [t.closed.map { $0 ? "closed" : "open" }, t.looks(limit: e.options.gazeLimit), t.identity])
        }
        return out
    }

    private static func images(_ e: FaceEvaluation) -> String {
        var out = "path,group_id,half,readable,width,height,detector,detected,over_limit,dropped,kept,labelled,score,issues\n"
        for s in e.shots {
            let size: [Any?] = [s.entry.url.path, s.unit, half(s, e), s.size != nil, s.size.map { Int($0.width) }, s.size.map { Int($0.height) }, s.path?.rawValue]
            out += FaceEvaluation.csv(size + [s.found, s.found - s.kept, s.kept - s.faces.count, s.faces.count, s.entry.faces?.count, s.score, s.issues.labels.joined(separator: "、")])
        }
        return out
    }
}
