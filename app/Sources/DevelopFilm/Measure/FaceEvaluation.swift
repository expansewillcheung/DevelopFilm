import CoreGraphics
import Foundation

/// 一张图的分析结果。由真实分析填写, 验证统计代码时也可直接构造。
struct FaceShot: @unchecked Sendable {
    struct Face {
        var rect: CGRect
        var quality: Float, eyesOpen: Float, gaze: Float, sharp: Float
        var raw: FaceTrace.Raw?
        var embedding: [Float]
        /// PhotoAnalyzer 给出的原始字典, 原样写入图库
        var item: [String: Any]
        /// 只有这一张脸时, cull::evaluate 是否标为闭眼、视线偏离
        var closed = false, away = false
    }
    var entry: FaceManifest.Entry
    /// nil = 图读不出来
    var size: CGSize?
    var path: FaceTrace.Path?
    var found = 0, kept = 0
    var faces: [Face] = []
    var metrics: [String: Any] = [:]
    /// 整张图的真实评判结果
    var issues: Issues = []
    var score = 0.0
    var unit = 0
    var isCalibration = false
}

/// 把分析结果与标注对照, 生成各项指标。
final class FaceEvaluation {
    struct Options {
        var split = false
        /// 标注给的是视线角度时, 偏离镜头多少度以内算看镜头
        var gazeLimit = 10.0
        /// 拟合阈值时允许的误报率
        var falseAlarm = 0.02
        var rounds = 1000
    }

    /// 与 core/src/cull.rs 的 evaluate 一致; 每次运行都会与它的真实输出核对
    static let flagThreshold: Float = 0.35
    /// 检测算命中的重合度; 借用标注 (睁眼、视线、身份) 的重合度放宽, 因为各数据集画框的习惯不同
    static let hit = 0.5, attach = 0.3, touch = 0.1
    static let bins: [(name: String, range: Range<Double>)] = [("<5%", 0..<0.05), ("5–10%", 0.05..<0.1), ("10–20%", 0.1..<0.2), ("≥20%", 0.2..<9)]

    /// 一张标注的脸及其对应的检出
    struct Link {
        var shot: Int
        var label: Int
        var found: Int?
        /// nil = 没有框, 按最大的脸对应
        var iou: Double?
        var hasBox: Bool
        /// 可以借用标注的检出
        var face: Int? { !hasBox || (iou ?? 0) >= FaceEvaluation.attach ? found : nil }
        var outcome: String {
            guard found != nil else { return "未检出" }
            return !hasBox ? "按最大脸对应" : iou! >= FaceEvaluation.hit ? "命中" : iou! >= FaceEvaluation.attach ? "框偏" : "框偏过大"
        }
    }
    struct Row { var section, subset, metric: String; var e: FaceStats.Estimate; var n: String; var units: Int }

    let shots: [FaceShot]
    let options: Options
    let folder: URL
    private(set) var links: [Link] = []
    private(set) var rows: [Row] = []
    private(set) var text = ""
    private(set) var sweep = "section,score,subset,rule,threshold,tp,fn,fp,tn,recall,recall_low,recall_high,false_alarm,false_alarm_low,false_alarm_high,balanced_accuracy\n"
    private(set) var clusterSweep = "subset,threshold,clusters,precision,recall,f1\n"
    /// 整库聚类结果, 与 shots 的脸一一对应
    private(set) var clusters: [[Int]] = []
    private let units: Int

    init(_ s: [FaceShot], _ o: Options, scratch: URL) throws {
        var s = s
        let unit = FaceStats.groups(s.map(\.entry.keys))
        let half = FaceStats.calibration(unit)
        for i in s.indices { (s[i].unit, s[i].isCalibration) = (unit[i], half[i]) }
        (shots, options, folder, units) = (s, o, scratch, (unit.max() ?? -1) + 1)
        for (i, s) in shots.enumerated() where s.size != nil {
            let labels = s.entry.faces ?? []
            let boxed = labels.indices.filter { labels[$0].box != nil && !labels[$0].ignored }
            let m = FaceStats.match(boxed.map { labels[$0].box! }, s.faces.map(\.rect), floor: Self.touch)
            for (k, l) in boxed.enumerated() { links.append(Link(shot: i, label: l, found: m[k]?.index, iou: m[k]?.iou, hasBox: true)) }
            if labels.count == 1, labels[0].box == nil, !labels[0].ignored {
                let largest = s.faces.indices.max { Self.area(s.faces[$0].rect) < Self.area(s.faces[$1].rect) }
                links.append(Link(shot: i, label: 0, found: largest, iou: nil, hasBox: false))
            }
        }
        overview()
        detection()
        eyes()
        gaze()
        head()
        try identity()
    }

    // MARK: 输出

    static func area(_ r: CGRect) -> Double { Double(r.width * r.height) }
    /// 脸的相对大小: 面积占全图比例的平方根
    static func extent(_ r: CGRect) -> Double { area(r).squareRoot() }
    private func label(_ l: Link) -> FaceManifest.Label { shots[l.shot].entry.faces![l.label] }

    private func say(_ s: String = "") { text += s + "\n" }
    static func show(_ e: FaceStats.Estimate) -> String {
        guard let v = e.value else { return "— (没有样本)" }
        let v3 = String(format: "%.3f", v)
        guard let l = e.low, let h = e.high else { return v3 + " [区间算不出]" }
        return v3 + String(format: " [%.3f, %.3f]", l, h) + (e.isWilson ? "†" : "")
    }
    private func row(_ section: String, _ subset: String, _ metric: String, _ e: FaceStats.Estimate, n: String, units: Int) {
        rows.append(Row(section: section, subset: subset, metric: metric, e: e, n: n, units: units))
        say("    \(metric): \(Self.show(e))  n=\(n), \(units) 组\(units < 10 && e.value != nil ? " (组太少, 区间不可靠)" : "")")
    }
    private func ratio(_ section: String, _ subset: String, _ metric: String, _ parts: [FaceStats.Part]) {
        let used = parts.filter { $0.den > 0 }
        let (a, b) = (used.reduce(0) { $0 + $1.num }, used.reduce(0) { $0 + $1.den })
        row(section, subset, metric, FaceStats.ratio(used, units: units, rounds: options.rounds), n: String(format: "%.0f/%.0f", a, b), units: Set(used.map(\.unit)).count)
    }

    static func csv(_ fields: [Any?]) -> String {
        fields.map { f -> String in
            let s = f.map { "\($0)" } ?? ""
            return s.contains { ",\"\n\r".contains($0) } ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }.joined(separator: ",") + "\n"
    }
    var metricsCSV: String {
        rows.reduce("section,subset,metric,value,low,high,interval,n,groups\n") {
            $0 + Self.csv([$1.section, $1.subset, $1.metric, $1.e.value, $1.e.low, $1.e.high, $1.e.low == nil ? "" : $1.e.isWilson ? "wilson" : "bootstrap", $1.n, $1.units])
        }
    }

    private struct Subset { var name: String; var has: (FaceShot) -> Bool }
    private var subsets: [Subset] {
        [Subset(name: "全部") { _ in true }] + (options.split ? [Subset(name: "校准") { $0.isCalibration }, Subset(name: "测试") { !$0.isCalibration }] : [])
    }

    // MARK: 概况

    private func overview() {
        let ok = shots.filter { $0.size != nil }
        say("图片 \(shots.count) 张, 读不出 \(shots.count - ok.count) 张 (不参与任何指标), \(units) 个互不相干的组")
        for p in [FaceTrace.Path.vision, .classic] {
            let n = ok.filter { $0.path == p }.count
            say("  \(p == .vision ? "神经引擎 Vision" : "Core Image 经典检测器 (退回)"): \(n) 张")
        }
        if Set(ok.map(\.path)).count > 1 { say("  ⚠︎ 两条检测路径混在一起, 以下指标不能代表其中任何一条") }
        if ok.contains(where: { $0.path == .classic }) { say("  ⚠︎ 经典检测器的视线分恒为 1、质量恒为 0.6, 睁眼分只有 0 / 0.5 / 1, 也没有原始测量值") }
        let loose = shots.filter(\.entry.keys.isEmpty).count
        if loose > 0 { say("  ⚠︎ \(loose) 张图没有 group 也没有 identity, 各自成组; 若其中有同一个人, 区间会偏窄, 划分也不能保证校准与测试不重人") }
        let wrong = ok.flatMap(\.faces).filter { ($0.eyesOpen < Self.flagThreshold) != $0.closed || ($0.gaze < Self.flagThreshold) != $0.away }.count
        if wrong > 0 { say("  ⚠︎ \(wrong) 张脸的真实评判与阈值 \(Self.flagThreshold) 不符, cull.rs 的阈值可能改过") }
        if options.split { say("  校准 \(shots.filter(\.isCalibration).count) 张 / 测试 \(shots.filter { !$0.isCalibration }.count) 张, 整组划分") }
    }

    // MARK: 检测

    private func detection() {
        say("\n人脸检测 (重合度 ≥ \(Self.hit) 算命中)")
        for s in subsets {
            let mine = links.filter { s.has(shots[$0.shot]) }, boxed = mine.filter(\.hasBox)
            let images = shots.indices.filter { shots[$0].size != nil && s.has(shots[$0]) }
            let counted = images.filter { i in let e = shots[i].entry; return e.complete && e.faces?.allSatisfy { $0.box != nil } == true }
            say("  [\(s.name)] 有人脸标注的图 \(images.filter { shots[$0].entry.faces != nil }.count) 张, 可统计误检的图 \(counted.count) 张")
            guard !mine.isEmpty || !counted.isEmpty else { say("    没有相应标注"); continue }

            func recall(_ l: [Link]) -> [FaceStats.Part] { l.map { .init(unit: shots[$0.shot].unit, num: ($0.iou ?? 0) >= Self.hit ? 1 : 0, den: 1) } }
            // 与「忽略」的脸重合的检出不计
            var called: [(unit: Int, size: Double, ok: Bool)] = []
            for i in counted {
                let hits = Set(boxed.filter { $0.shot == i && ($0.iou ?? 0) >= Self.hit }.compactMap(\.found))
                let ignored = shots[i].entry.faces!.filter(\.ignored).compactMap(\.box)
                for (k, f) in shots[i].faces.enumerated() {
                    if !hits.contains(k), ignored.contains(where: { let c = $0.intersection(f.rect); return !c.isNull && Self.area(c) >= Self.area(f.rect) / 2 }) { continue }
                    called.append((shots[i].unit, Self.extent(f.rect), hits.contains(k)))
                }
            }
            if !boxed.isEmpty { ratio("检测", s.name, "召回率", recall(boxed)) }
            if !called.isEmpty { ratio("检测", s.name, "精确率", called.map { .init(unit: $0.unit, num: $0.ok ? 1 : 0, den: 1) }) }
            for b in Self.bins {
                let l = boxed.filter { b.range.contains(Self.extent(label($0).box!)) }, c = called.filter { b.range.contains($0.size) }
                if !l.isEmpty { ratio("检测", s.name, "召回率, 脸长占画面 \(b.name)", recall(l)) }
                if !c.isEmpty { ratio("检测", s.name, "精确率, 脸长占画面 \(b.name)", c.map { .init(unit: $0.unit, num: $0.ok ? 1 : 0, den: 1) }) }
            }
            if !mine.isEmpty { ratio("检测", s.name, "完全没检出 (重合度 < \(Self.touch); 没有框的标注: 图中一张脸也没检出)", mine.map { .init(unit: shots[$0.shot].unit, num: $0.found == nil ? 1 : 0, den: 1) }) }
            let off = boxed.filter { $0.found != nil && $0.iou! < Self.hit }.count, v = boxed.compactMap(\.iou).sorted()
            if !v.isEmpty { say(String(format: "    找到但框偏 (重合度 %.1f–%.1f): %d; 重合度中位数 %.2f, 偏低说明画框习惯不同, 未必是漏检", Self.touch, Self.hit, off, FaceStats.quantile(v, 0.5))) }
            let (found, kept, out) = images.reduce((0, 0, 0)) { ($0.0 + shots[$1].found, $0.1 + shots[$1].kept, $0.2 + shots[$1].faces.count) }
            say("    检测器给出 \(found) 张脸, 超过每图上限被丢弃 \(found - kept), 缺少眼睛等关键点被丢弃 \(kept - out)")
        }
    }

    // MARK: 睁眼与视线

    private struct Score { var name: String; var side: FaceStats.Side; var grid: [Float]; var get: (FaceShot.Face) -> Float? }
    private static func grid(_ a: Float, _ b: Float, _ step: Float) -> [Float] { (0...Int(((b - a) / step).rounded())).map { a + Float($0) * step } }
    /// 含当前阈值 0.35
    private static let unitGrid = (1...19).map { Float($0) / 20 }

    /// scores 的第一项是应用实际比较的分数, 其余是套用阈值之前的原始值
    private func binary(_ title: String, _ yes: String, _ no: String, alarm: String, scores: [Score], truth: (FaceManifest.Label) -> Bool?, flag: (FaceShot.Face) -> Bool) {
        say("\n\(title) (逐脸, 阳性 = \(yes), 当前阈值 \(Self.flagThreshold))")
        for s in subsets {
            let all = links.compactMap { l in s.has(shots[l.shot]) ? truth(label(l)).map { (link: l, positive: $0) } : nil }
            guard !all.isEmpty else { say("  [\(s.name)] 没有相应标注"); continue }
            func tally(_ x: [(link: Link, positive: Bool)]) -> String { "\(x.count) (\(yes) \(x.filter(\.positive).count) / \(no) \(x.filter { !$0.positive }.count))" }
            let used = all.filter { $0.link.face != nil }
            say("  [\(s.name)] 标注 \(tally(all)); 参与 \(tally(used)); 未检出 \(tally(all.filter { $0.link.found == nil })); 框偏过大未对应 \(tally(all.filter { $0.link.found != nil && $0.link.face == nil }))")
            let data = used.map { (unit: shots[$0.link.shot].unit, positive: $0.positive, face: shots[$0.link.shot].faces[$0.link.face!]) }
            guard !data.isEmpty else { continue }
            var c = FaceStats.Confusion()
            for d in data { c.add(positive: d.positive, called: flag(d.face)) }
            say(String(format: "    混淆矩阵  实为%@: 判为%@ %.0f, 判为%@ %.0f | 实为%@: 判为%@ %.0f, 判为%@ %.0f", yes, yes, c.tp, no, c.fn, no, yes, c.fp, no, c.tn))
            ratio(title, s.name, alarm, data.filter { !$0.positive }.map { .init(unit: $0.unit, num: flag($0.face) ? 1 : 0, den: 1) })
            ratio(title, s.name, "\(yes)检出率", data.filter(\.positive).map { .init(unit: $0.unit, num: flag($0.face) ? 1 : 0, den: 1) })
            ratio(title, s.name, "\(yes)检出率, 未检出的脸也算漏", all.filter(\.positive).map { x in
                .init(unit: shots[x.link.shot].unit, num: x.link.face.map { flag(shots[x.link.shot].faces[$0]) } == true ? 1 : 0, den: 1)
            })
            func tallied(_ d: [FaceStats.Sample]) -> String { "\(d.filter(\.positive).count)+\(d.filter { !$0.positive }.count)" }
            let flags = compact(data.map { .init(value: flag($0.face) ? 0 : 1, positive: $0.positive, unit: $0.unit) })
            row(title, s.name, "平衡准确率", FaceStats.bootstrap(units: flags.units, rounds: options.rounds) { [FaceStats.confusion(flags.samples, 0.5, .below, $0).balanced] }[0], n: tallied(flags.samples), units: flags.units)
            for score in scores {
                let d = compact(data.compactMap { x in score.get(x.face).map { .init(value: $0, positive: x.positive, unit: x.unit) } })
                guard !d.samples.isEmpty else { say("    \(score.name): 没有原始值"); continue }
                row(title, s.name, "AUC, 按\(score.name)", FaceStats.bootstrap(units: d.units, rounds: options.rounds) { [FaceStats.auc(sorted: d.samples, score.side, $0)] }[0], n: tallied(d.samples), units: d.units)
                for t in score.grid { sweepRow(title, score, s.name, "", t, d.samples, d.units) }
            }
        }
        guard options.split else { return }
        for score in scores {
            func half(_ cal: Bool) -> [FaceStats.Sample] {
                links.compactMap { l in
                    guard shots[l.shot].isCalibration == cal, let f = l.face, let t = truth(label(l)), let v = score.get(shots[l.shot].faces[f]) else { return nil }
                    return .init(value: v, positive: t, unit: shots[l.shot].unit)
                }
            }
            let (cal, test) = (compact(half(true)), compact(half(false)))
            fitted(title, score.name, score.side, score.grid, cal.samples, test.samples, test.units, positive: "\(yes)检出率", alarm: alarm) { sweepRow(title, score, "测试", $0, $1, test.samples, test.units) }
        }
    }

    /// 阈值只在校准集上选, 只在测试集上报告
    private func fitted(_ title: String, _ name: String, _ side: FaceStats.Side, _ grid: [Float], _ cal: [FaceStats.Sample], _ test: [FaceStats.Sample], _ units: Int, positive: String, alarm: String, _ each: (String, Float) -> Void) {
        for (rule, limit) in [("平衡准确率最高", nil), (String(format: "误报率 ≤ %.3g", options.falseAlarm), options.falseAlarm)] as [(String, Double?)] {
            guard let t = FaceStats.fit(cal, grid, side, limit: limit) else { say("  按\(name)拟合 (\(rule)): 校准集不足或没有满足条件的阈值"); continue }
            say(String(format: "  按%@拟合 (%@): 校准集选出 %.3f, 在测试集上", name, rule, t))
            let e = FaceStats.bootstrap(units: units, rounds: options.rounds) { w in
                let c = FaceStats.confusion(test, t, side, w)
                return [c.falseAlarm, c.recall, c.balanced]
            }
            let n = [test.filter { !$0.positive }.count, test.filter(\.positive).count, test.count]
            for (i, m) in [alarm, positive, "平衡准确率"].enumerated() {
                var x = e[i]
                if i < 2, let v = x.value, x.low == nil, v == 0 || v == 1 {
                    let g = Set(test.filter { $0.positive == (i == 1) }.map(\.unit)).count, w = FaceStats.wilson(v, g)
                    x = .init(value: v, low: w.0, high: w.1, isWilson: true)
                }
                row(title, "测试", String(format: "%@ (按%@, %@, 阈值 %.3f)", m, name, rule, t), x, n: "\(n[i])", units: units)
            }
            each(rule, t)
        }
    }

    private func sweepRow(_ title: String, _ score: Score, _ subset: String, _ rule: String, _ t: Float, _ s: [FaceStats.Sample], _ units: Int) {
        let c = FaceStats.confusion(s, t, score.side)
        func parts(_ positive: Bool) -> [FaceStats.Part] { s.filter { $0.positive == positive }.map { .init(unit: $0.unit, num: FaceStats.called($0.value, t, score.side) ? 1 : 0, den: 1) } }
        let r = FaceStats.ratio(parts(true), units: units, rounds: options.rounds), f = FaceStats.ratio(parts(false), units: units, rounds: options.rounds)
        sweepLine(title, score.name, subset, rule, t, c, r, f)
    }
    private func sweepLine(_ title: String, _ name: String, _ subset: String, _ rule: String, _ t: Float, _ c: FaceStats.Confusion, _ r: FaceStats.Estimate, _ f: FaceStats.Estimate) {
        sweep += Self.csv([title, name, subset, rule, t, Int(c.tp), Int(c.fn), Int(c.fp), Int(c.tn), c.recall, r.low, r.high, c.falseAlarm, f.low, f.high, c.balanced])
    }

    /// 只留下出现过的组并重新编号, 按数值升序
    private func compact(_ s: [FaceStats.Sample]) -> (samples: [FaceStats.Sample], units: Int) {
        var names: [Int: Int] = [:]
        func id(_ u: Int) -> Int { if let n = names[u] { return n }; names[u] = names.count; return names.count - 1 }
        let out = s.map { x in FaceStats.Sample(value: x.value, positive: x.positive, unit: id(x.unit), other: x.other < 0 ? -1 : id(x.other)) }
        return (out.sorted { $0.value < $1.value }, names.count)
    }

    private func eyes() {
        let title = "睁眼与闭眼", alarm = "睁眼误报率 (睁着眼却判为闭眼)"
        binary(title, "闭眼", "睁眼", alarm: alarm, scores: [
            Score(name: "睁眼分", side: .below, grid: Self.unitGrid) { $0.eyesOpen },
            Score(name: "眼部纵横比", side: .below, grid: Self.grid(0.06, 0.40, 0.01)) { $0.raw?.ratio },
        ], truth: \.closed, flag: \.closed)
        photos(title, alarm: "整张图误报率 (主要的脸都睁眼, 图却标为闭眼)", miss: "整张图检出率 (主要的脸有人闭眼, 图标为闭眼)", .eyesClosed) { faces in
            let c = faces.compactMap(\.closed)
            return c.count == faces.count ? c.contains(true) : nil
        }
    }

    private func gaze() {
        let limit = options.gazeLimit, title = "视线"
        say(String(format: "\n(标注为视线角度时, 偏离镜头 ≤ %.3g° 算看镜头)", limit))
        let looks: (FaceManifest.Label) -> Bool? = { $0.looks(limit: limit) }
        binary(title, "没看镜头", "看镜头", alarm: "看镜头误报率 (看着镜头却判为视线偏离)", scores: [
            Score(name: "视线分", side: .below, grid: Self.unitGrid) { $0.gaze },
            Score(name: "转头角度", side: .atLeast, grid: Self.grid(5, 60, 2.5)) { $0.raw.map { Float($0.turn) } },
            Score(name: "瞳孔偏移", side: .atLeast, grid: Self.grid(0.02, 0.40, 0.02)) { $0.raw?.drift.map { Float($0) } },
        ], truth: { looks($0).map(!) }, flag: \.away)
        // 多人时应用取平均分, 「整张图是否看镜头」没有明确答案, 只统计主要的脸只有一张的图
        photos(title, alarm: "单人图误报率", miss: "单人图检出率", .lookingAway) { $0.count == 1 ? looks($0[0]).map(!) : nil }
    }

    /// 整张图的真实问题位。main_faces 只看面积不小于最大脸 30% 的脸, 标注按同样规则取
    private func photos(_ title: String, alarm: String, miss: String, _ issue: Issues, _ truth: ([FaceManifest.Label]) -> Bool?) {
        for s in subsets {
            let x = shots.compactMap { shot -> (unit: Int, positive: Bool, called: Bool)? in
                guard shot.size != nil, s.has(shot), shot.entry.complete, let f = shot.entry.faces?.filter({ !$0.ignored }), !f.isEmpty else { return nil }
                let top = f.compactMap { $0.box.map(Self.area) }.max() ?? 0
                return truth(f.filter { $0.box.map { Self.area($0) >= top * 0.3 } ?? true }).map { (shot.unit, $0, shot.issues.contains(issue)) }
            }
            guard !x.isEmpty else { continue }
            say("  [\(s.name)] 整张图, 用 cull::evaluate 的真实结果, 包括没检出脸的图")
            for (name, positive) in [(alarm, false), (miss, true)] {
                ratio(title, s.name, name, x.filter { $0.positive == positive }.map { .init(unit: $0.unit, num: $0.called ? 1 : 0, den: 1) })
            }
        }
    }

    private func head() {
        for s in subsets {
            let x = links.compactMap { l -> (Int, Double, Double)? in
                guard s.has(shots[l.shot]), let f = l.face, let h = label(l).head, let r = shots[l.shot].faces[f].raw else { return nil }
                // 数据集的正负方向约定各不相同, 只比大小
                return (shots[l.shot].unit, abs(abs(r.yaw) - abs(h.yaw)), abs(abs(r.pitch) - abs(h.pitch)))
            }
            guard !x.isEmpty else { continue }
            say("\n头部角度 [\(s.name)] (只比绝对值, 单位度)")
            for (name, v) in [("左右转头平均误差", x.map { ($0.0, $0.1) }), ("俯仰平均误差", x.map { ($0.0, $0.2) })] {
                row("头部角度", s.name, name, FaceStats.ratio(v.map { .init(unit: $0.0, num: $0.1, den: 1) }, units: units, rounds: options.rounds), n: "\(x.count)", units: Set(x.map(\.0)).count)
            }
        }
    }

    // MARK: 人物

    private func identity() throws {
        let title = "人物", current = FaceEmbedder.shared.clusterThreshold, custom = FaceEmbedder.shared.hasCustomModel
        say("\n人物 (\(custom ? "自备人脸模型" : "系统图像特征"), 当前阈值 \(current))")
        let names = Array(Set(links.compactMap { label($0).identity })).sorted()
        let number = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        let pairGrid = Self.grid(custom ? 0.1 : 0.5, 0.99, 0.01), clusterGrid = Self.grid(custom ? 0.2 : 0.7, custom ? 0.8 : 0.98, 0.02)

        struct Part { var pairs: [FaceStats.Sample] = []; var units = 0; var best: Float?; var score: (Float) throws -> Void = { _ in } }
        func work(_ s: Subset) throws -> Part {
            var part = Part()
            // 聚类包括没有标注的脸: 它们在真实图库里同样会影响类心
            let mine = shots.indices.filter { shots[$0].size != nil && s.has(shots[$0]) }
            let library = try ScratchLibrary(in: folder)
            try library.add(mine.count)
            for (k, i) in mine.enumerated() { try library.save(k + 1, metrics: shots[i].metrics, faces: shots[i].faces.map(\.item)) }
            let place = Dictionary(uniqueKeysWithValues: mine.enumerated().map { ($1, $0) })
            if s.name == "全部" {
                let c = try library.cluster(current, count: mine.count)
                clusters = shots.indices.map { place[$0].map { c[$0] } ?? [] }
            }
            let all = links.filter { place[$0.shot] != nil && label($0).identity != nil }
            guard !all.isEmpty else { say("  [\(s.name)] 没有身份标注"); return part }
            let person = all.map { number[label($0).identity!]! }
            let ready = all.indices.filter { i in all[i].face.map { !shots[all[i].shot].faces[$0].embedding.isEmpty } == true }
            say("  [\(s.name)] 标注 \(all.count) 张脸 / \(Set(person).count) 人; 参与 \(ready.count) 张脸 / \(Set(ready.map { person[$0] }).count) 人; 未检出 \(all.filter { $0.found == nil }.count); 框偏过大未对应 \(all.filter { $0.found != nil && $0.face == nil }.count); 没有特征 \(all.filter { $0.face != nil }.count - ready.count)")

            // 逐对比较
            let p = FaceStats.pairs(ready.map { shots[all[$0].shot].faces[all[$0].face!].embedding }, ready.map { person[$0] }, cap: 100_000)
            let d = compact(p.samples)
            (part.pairs, part.units) = (d.samples, d.units)
            let used = d.samples.filter(\.positive).count, n = "\(used)+\(d.samples.count - used)"
            say("    同一人 \(p.same) 对, 不同人 \(p.different) 对\(p.same + p.different > d.samples.count ? ", 抽样 \(n) 对" : "")")
            if p.same > 0, p.different > 0 {
                let e = FaceStats.bootstrap(units: d.units, rounds: options.rounds) { w in
                    let c = FaceStats.confusion(d.samples, current, .atLeast, w)
                    // 准确率按抽样前的比例折算
                    let accuracy = c.recall.flatMap { r in c.falseAlarm.map { (r * Double(p.same) + (1 - $0) * Double(p.different)) / Double(p.same + p.different) } }
                    return [FaceStats.auc(sorted: d.samples, .atLeast, w), accuracy, c.balanced, c.recall, c.falseAlarm]
                }
                for (i, m) in ["AUC, 同一人与不同人", "逐对准确率 (不同人的对数占绝大多数, 须与下两项同看)", "逐对平衡准确率", "同一人判为同一人", "不同人误判为同一人"].enumerated() { row(title, s.name, m, e[i], n: n, units: d.units) }
                for t in pairGrid + [current] { sweepLine(title, "相似度", s.name, "", t, FaceStats.confusion(d.samples, t, .atLeast), .init(), .init()) }
            }

            // 真实聚类
            func clustering(_ t: Float) throws -> (seen: FaceStats.Clustering, full: FaceStats.Clustering, count: Int) {
                let c = try library.cluster(t, count: mine.count)
                let k = all.map { l in l.face.map { c[place[l.shot]!][$0] } ?? -1 }
                let seen = k.indices.filter { k[$0] >= 0 }
                return (.init(person: seen.map { person[$0] }, cluster: seen.map { k[$0] }), .init(person: person, cluster: k), Set(c.joined().filter { $0 >= 0 }).count)
            }
            let ones = [Double](repeating: 1, count: names.count)
            var best = -1.0
            for t in clusterGrid {
                let c = try clustering(t), v = c.seen.score(ones)
                clusterSweep += Self.csv([s.name, t, c.count, v.precision, v.recall, v.f1])
                if let f = v.f1, f > best { (best, part.best) = (f, t) }
            }
            let people = Array(Set(person)).sorted()
            part.score = { [self] t in
                let c = try clustering(t)
                say(String(format: "    真实聚类, 阈值 %.2f: 分成 %d 类 (包括没有标注的脸)", t, c.count))
                let e = FaceStats.bootstrap(units: people.count, rounds: options.rounds) { w in
                    var full = [Double](repeating: 0, count: names.count)
                    for (i, p) in people.enumerated() { full[p] = w[i] }
                    let v = c.seen.score(full)
                    return [v.precision, v.recall, v.f1, c.full.score(full).recall]
                }
                for (i, m) in ["聚类成对精确率", "聚类成对召回率", "聚类成对 F1", "聚类成对召回率, 未检出的脸也算漏"].enumerated() {
                    row(title, s.name, m + String(format: " (阈值 %.2f)", t), e[i], n: "\(i == 3 ? all.count : ready.count) 张脸", units: people.count)
                }
            }
            try part.score(current)
            return part
        }

        let parts = try subsets.map(work)
        guard options.split, !parts[1].pairs.isEmpty, !parts[2].pairs.isEmpty else { return }
        fitted(title, "相似度", .atLeast, pairGrid, parts[1].pairs, parts[2].pairs, parts[2].units, positive: "同一人判为同一人", alarm: "不同人误判为同一人") {
            sweepLine(title, "相似度", "测试", $0, $1, FaceStats.confusion(parts[2].pairs, $1, .atLeast), .init(), .init())
        }
        if let t = parts[1].best {
            say("  聚类阈值: 校准集上 F1 最高的是 \(t), 在测试集上")
            try parts[2].score(t)
        }
    }
}
