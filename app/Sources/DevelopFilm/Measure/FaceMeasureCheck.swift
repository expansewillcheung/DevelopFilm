import CoreGraphics
import Foundation

/// 用已知答案的数字验证测量工具的统计代码, 不读任何图片。
enum FaceMeasureCheck {
    private typealias S = FaceStats

    static func run() async -> Int32 {
        var failures = 0
        func check(_ ok: Bool, _ text: String) {
            print(ok ? "  ✓ \(text)" : "  ✗ \(text)")
            if !ok { failures += 1 }
        }
        func near(_ a: Double?, _ b: Double, _ tolerance: Double = 1e-9) -> Bool { a.map { abs($0 - b) <= tolerance } ?? false }
        func samples(_ pos: [Float], _ neg: [Float]) -> [S.Sample] {
            (pos.map { ($0, true) } + neg.map { ($0, false) }).enumerated().map { S.Sample(value: $1.0, positive: $1.1, unit: $0) }.sorted { $0.value < $1.value }
        }

        print("二分类")
        let few = samples([0.1, 0.4, 0.35], [0.8, 0.4, 0.2])
        check(near(S.auc(sorted: few, .below), 6.5 / 9) && near(S.auc(sorted: few, .atLeast), 2.5 / 9), "AUC 手算 6.5/9, 相等算一半, 反向互补")
        check(S.auc(sorted: samples([0.1], []), .below) == nil, "只有一类时没有 AUC")
        check(near(S.auc(sorted: samples([1, 1], [1, 1, 1]), .below), 0.5), "全部相等时 AUC 为 0.5")
        var random = S.Random(11)
        func normal() -> Double { (-2 * log(max(random.unit(), 1e-300))).squareRoot() * cos(2 * .pi * random.unit()) }
        let gauss = samples((0..<20000).map { _ in Float(normal() + 1) }, (0..<20000).map { _ in Float(normal()) })
        check(near(S.auc(sorted: gauss, .atLeast), 0.76025, 0.008), "两个相差 1 个标准差的正态分布: AUC ≈ Φ(1/√2) = 0.760")
        // 权重等价于复制样本
        let weights = (0..<few.count).map { Double($0 % 3) }
        let copies = few.flatMap { x in [S.Sample](repeating: x, count: Int(weights[x.unit])) }
        check(near(S.auc(sorted: few, .below, weights), S.auc(sorted: copies, .below)!) && S.confusion(few, 0.36, .below, weights) == S.confusion(copies, 0.36, .below), "加权与复制样本结果相同")
        let c = S.confusion(few, 0.4, .below)
        check(c == S.Confusion(tp: 2, fn: 1, fp: 1, tn: 2) && near(c.recall, 2.0 / 3) && near(c.falseAlarm, 1.0 / 3) && near(c.balanced, 2.0 / 3), "混淆矩阵手算, 恰等于阈值的不算低于")
        check(S.confusion(samples([0.88], [0.879]), 0.88, .atLeast) == S.Confusion(tp: 1, tn: 1), "相似度恰等于阈值算同一人")
        let fit = samples([0.1, 0.2, 0.3, 0.5], [0.25, 0.6, 0.7, 0.8, 0.9])
        let grid = (1...19).map { Float($0) / 20 }
        check(S.fit(fit, grid, .below).map { S.confusion(fit, $0, .below) } == S.Confusion(tp: 4, fp: 1, tn: 4), "拟合: 平衡准确率最高的阈值")
        check(S.fit(fit, grid, .below, limit: 0).map { S.confusion(fit, $0, .below) } == S.Confusion(tp: 2, fn: 2, tn: 5), "拟合: 不允许误报时的阈值")

        print("\n区间")
        func width(_ e: S.Estimate) -> Double { (e.high ?? 0) - (e.low ?? 0) }
        let fixed = S.ratio((0..<1000).map { S.Part(unit: $0, num: $0 < 300 ? 1 : 0, den: 1) }, units: 1000, rounds: 4000)
        check(near(fixed.value, 0.3) && near(width(fixed), 0.0568, 0.004), String(format: "1000 个独立样本中 300 个: 宽度 %.4f, 理论 0.0568", width(fixed)))
        let tied = S.ratio((0..<1000).map { S.Part(unit: $0 / 10, num: $0 < 300 ? 1 : 0, den: 1) }, units: 100, rounds: 4000)
        check(near(width(tied) / width(fixed), 10.0.squareRoot(), 0.3), String(format: "每 10 个样本来自同一人且完全相关: 区间宽 %.2f 倍, 理论 √10 = 3.16", width(tied) / width(fixed)))
        var covered = 0
        for _ in 0..<400 {
            let e = S.ratio((0..<100).map { S.Part(unit: $0, num: random.unit() < 0.3 ? 1 : 0, den: 1) }, units: 100, rounds: 400)
            if let l = e.low, let h = e.high, l <= 0.3, 0.3 <= h { covered += 1 }
        }
        check((0.90...0.98).contains(Double(covered) / 400), "模拟 400 次, 区间盖住真值 \(covered) 次 (应约 95%)")
        let none = S.ratio((0..<20).map { S.Part(unit: $0, num: 0, den: 1) }, units: 20, rounds: 200)
        check(none.isWilson && none.low == 0 && near(none.high, 0.1611, 0.0002), "20 次全无误报: 上限按 Wilson 为 0.161, 不会写成 0")
        check(S.ratio([S.Part(unit: 0, num: 1, den: 3)], units: 1, rounds: 200).low == nil, "只有一组时不给区间")

        print("\n框匹配")
        let a = CGRect(x: 0, y: 0, width: 0.2, height: 0.2)
        check(near(S.iou(a, a.offsetBy(dx: 0.1, dy: 0)), 1.0 / 3) && S.iou(a, a.offsetBy(dx: 0.5, dy: 0)) == 0 && near(S.iou(a, a), 1), "重合度 1/3、0、1")
        let m = S.match([a, a.offsetBy(dx: 0.05, dy: 0)], [a.offsetBy(dx: 0.04, dy: 0)], floor: 0.1)
        check(m[0] == nil && m[1]?.index == 0, "一个检出只配给重合最多的标注")

        print("\n人物")
        let k = S.Clustering(person: [0, 0, 0, 1, 1], cluster: [1, 1, 2, 2, 2]).score([1, 1])
        check(near(k.precision, 0.5) && near(k.recall, 0.5) && near(k.f1, 0.5), "聚类手算: 4 对中 2 对正确, 应有 4 对")
        let person = (0..<60).map { _ in random.below(8) }, cluster = (0..<60).map { _ in random.below(6) - 1 }, w = (0..<8).map { _ in Double(random.below(4)) }
        var ids: [(Int, Int, Int)] = []
        for (p, q) in zip(person, cluster) { for copy in 0..<Int(w[p]) { ids.append((p, copy, q)) } }
        var (hit, called, truth) = (0.0, 0.0, 0.0)
        for i in ids.indices {
            for j in ids.indices.dropFirst(i + 1) where ids[i].0 != ids[j].0 || ids[i].1 == ids[j].1 { // 同一人的不同副本不成对
                let same = ids[i].0 == ids[j].0, together = ids[i].2 >= 0 && ids[i].2 == ids[j].2
                if same { truth += 1 }
                if together { called += 1 }
                if same && together { hit += 1 }
            }
        }
        let quick = S.Clustering(person: person, cluster: cluster).score(w)
        check(near(quick.precision, hit / called) && near(quick.recall, hit / truth), "随机 60 张脸, 加权结果与逐对枚举相同")
        let v: [[Float]] = [[2, 0], [3, 0], [0, 1], [1, 1]]
        let p = S.pairs(v, [0, 0, 1, 1], cap: 1000)
        let own = p.samples.filter(\.positive).sorted { $0.unit < $1.unit }.map { Double($0.value) }
        check(p.same == 2 && p.different == 4 && own.count == 2 && near(own.first, 1, 1e-6) && near(own.last, 0.5.squareRoot(), 1e-6), "人脸对数量与余弦相似度")
        let many = S.pairs((0..<400).map { _ in [1, 0] }, (0..<400).map { $0 / 20 }, cap: 1000)
        check(many.same == 3800 && many.different == 76000 && many.samples.filter { !$0.positive }.count == 1000 && abs(many.samples.filter(\.positive).count - 1000) < 120, "对数过多时抽样, 并保留原始总数")

        print("\n分组与划分")
        let g = S.groups([["a"], ["b"], ["a", "b"], ["c"], [], []])
        check(g[0] == g[1] && g[1] == g[2] && Set(g).count == 4, "合照把两个人连成一组, 没有键的图各自成组")
        var keys: [[String]] = []
        for _ in 0..<300 { let n = 1 + random.below(2); keys.append((0..<n).map { _ in "\(random.below(400))" }) }
        let unit = S.groups(keys), half = S.calibration(unit)
        let left = Set(zip(keys, half).filter(\.1).flatMap(\.0)), right = Set(zip(keys, half).filter { !$0.1 }.flatMap(\.0))
        check(left.isDisjoint(with: right) && !left.isEmpty && !right.isEmpty && half == S.calibration(unit), "校准与测试没有共同的人, 且每次划分相同")
        let even = S.calibration(Array(0..<101)).filter { $0 }.count
        check(even == 50 || even == 51, "大小相同的组平分")

        print("\n清单")
        let here = URL(fileURLWithPath: "/m", isDirectory: true)
        func fails(_ s: String) -> Bool { (try? FaceManifest(text: s, folder: here)) == nil }
        let good = #"{"path":"a/1.jpg","group":"g","faces":[{"box":[0.1,0.2,0.3,0.4],"eyes":"closed","looking":false,"identity":"x"},{"box":[0.5,0.2,0.3,0.4],"gaze_yaw":3,"gaze_pitch":-4,"ignore":true}]}"# + "\n\n" + #"{"path":"/b.jpg"}"#
        if let f = try? FaceManifest(text: good, folder: here), let e = f.entries.first, let l = e.faces {
            check(f.entries.count == 2 && e.url.path == "/m/a/1.jpg" && e.keys == ["组 g", "人 x"] && l[0].closed == true && l[0].looking == false && l[0].box == CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), "读出路径、分组与标注")
            check(l[1].looks(limit: 5) == true && l[1].looks(limit: 4.9) == false && l[1].closed == nil && l[1].ignored && f.entries[1].faces == nil, "视线角度换算, 省略的标注保持为空")
        } else { check(false, "读取清单") }
        let bad = [#"{"path":"1.jpg","faces":[{"eye":"open"}]}"#, #"{"path":"1.jpg","faces":[{"eyes":"half"}]}"#, #"{"path":"1.jpg","faces":[{"box":[10,20,300,400]}]}"#, #"{"path":"1.jpg","faces":[{},{}]}"#,
                   "{\"path\":\"1.jpg\"}\n{\"path\":\"1.jpg\"}", #"{"path":"1.jpg","faces":[{"gaze_yaw":1}]}"#, ""]
        check(bad.allSatisfy(fails), "拼错的字段、无效取值、像素坐标、重复图片都会报错")

        do { try evaluation(check) } catch { check(false, "运行中断: \(error.localizedDescription)") }
        print(failures == 0 ? "\n全部通过" : "\n\(failures) 项失败")
        return failures == 0 ? 0 : 1
    }

    /// 虚构一批已知对错数目的分析结果, 走完真实的评判、聚类与整个报告流程
    private static func evaluation(_ check: (Bool, String) -> Void) throws {
        print("\n完整流程 (虚构的分析结果, 真实的评判与聚类)")
        let scratch = URL.temporaryDirectory.appending(path: "df-measure-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let box = CGRect(x: 0.3, y: 0.3, width: 0.2, height: 0.2)
        func face(_ r: CGRect, eyes: Float, gaze: Float, person: Int) -> FaceShot.Face {
            var v = [Float](repeating: 0, count: 40)
            v[person] = 1
            let item: [String: Any] = ["rect": [r.minX, r.minY, r.width, r.height].map { Double($0) }, "quality": 0.9, "eyes_open": Double(eyes), "gaze": Double(gaze), "sharp": 0.9, "embedding": v.base64]
            return FaceShot.Face(rect: r, quality: 0.9, eyesOpen: eyes, gaze: gaze, sharp: 0.9, raw: .init(yaw: 0, pitch: 0, ratios: [0.2, 0.2], widths: [30, 30], drift: 0), embedding: v, item: item)
        }
        // 20 人各 5 张: 第 0、1 张闭眼, 其余睁眼; 第 4 张没看镜头
        var shots: [FaceShot] = []
        for i in 0..<100 {
            let (person, k) = (i / 5, i % 5)
            // 闭眼漏判 4 张, 睁眼误判 3 张, 没看镜头漏判 5 张; 第 0、1 人的特征相同
            let eyes: Float = k < 2 ? (i < 20 && k == 0 ? 0.35 : 0.34) : (k == 2 && person < 3 ? 0.1 : 0.9)
            var faces = [face(box, eyes: eyes, gaze: k == 4 && person >= 5 ? 0.2 : 0.8, person: person == 1 ? 0 : person)]
            if i == 97 || i == 98 { faces = [] } // 没检出
            if i == 99 { faces[0].rect = box.offsetBy(dx: 0.09, dy: 0) } // 重合度约 0.38: 框偏, 但仍可对应
            if i == 0 { faces.append(face(CGRect(x: 0.8, y: 0.8, width: 0.04, height: 0.04), eyes: 0, gaze: 1, person: 39)) } // 误检的小脸
            var l = FaceManifest.Label()
            (l.box, l.closed, l.looking, l.identity) = (box, k < 2, k != 4, "p\(person)")
            var s = FaceShot(entry: .init(url: URL(fileURLWithPath: "/\(i).jpg"), group: nil, faces: [l]))
            (s.size, s.path, s.found, s.kept, s.faces) = (CGSize(width: 100, height: 100), .vision, faces.count, faces.count, faces)
            shots.append(s)
        }
        shots.append(FaceShot(entry: .init(url: URL(fileURLWithPath: "/bad.jpg"), group: "bad", faces: []))) // 读不出来
        try FaceMeasure.judge(&shots, scratch: scratch)
        var o = FaceEvaluation.Options()
        (o.rounds, o.split) = (200, true)
        let e = try FaceEvaluation(shots, o, scratch: scratch)
        func expect(_ s: String, _ m: String, _ v: Double, _ n: String) {
            let r = e.rows.first { $0.section == s && $0.subset == "全部" && $0.metric.hasPrefix(m) }
            check(r?.e.value.map { abs($0 - v) < 1e-6 } == true && r?.n == n, "\(s) \(m): \(r.map { FaceEvaluation.show($0.e) + " n=" + $0.n } ?? "缺失"), 应为 \(String(format: "%.3f", v)) n=\(n)")
        }
        expect("检测", "召回率", 0.97, "97/100")
        expect("检测", "精确率", 97.0 / 99, "97/99")
        expect("检测", "精确率, 脸长占画面 <5%", 0, "0/1")
        expect("检测", "完全没检出", 0.02, "2/100")
        expect("睁眼与闭眼", "睁眼误报率", 3.0 / 58, "3/58")
        expect("睁眼与闭眼", "闭眼检出率", 36.0 / 40, "36/40")
        expect("睁眼与闭眼", "整张图误报率", 3.0 / 60, "3/60")
        expect("视线", "看镜头误报率", 0, "0/78")
        expect("视线", "没看镜头检出率", 15.0 / 20, "15/20")
        // 0、1 两人被并成一类, 错 25 对; 最后一人只检出 3 张 (3 对), 其余 19 人各 10 对
        let same = 193.0
        expect("人物", "聚类成对精确率", same / (same + 25), "98 张脸")
        expect("人物", "聚类成对召回率 ", 1, "98 张脸")
        expect("人物", "聚类成对召回率, 未检出", same / 200, "100 张脸")
        expect("人物", "同一人判为同一人", 1, "193+4560")
        expect("人物", "不同人误判为同一人", 25.0 / 4560, "193+4560")
        check(e.text.contains("读不出 1 张"), "读不出的图单独列出")
        let people = Dictionary(grouping: e.shots.dropLast(), by: { $0.entry.faces![0].identity! })
        check(people.values.allSatisfy { Set($0.map(\.isCalibration)).count == 1 } && Set(e.shots.map(\.isCalibration)).count == 2, "同一人只在校准或测试一侧")
        let fitted = e.rows.filter { $0.metric.contains("(按") }
        check(!fitted.isEmpty && fitted.allSatisfy { $0.subset == "测试" }, "拟合出的阈值只在测试集上报告")
        check(e.shots.flatMap(\.faces).allSatisfy { $0.closed == ($0.eyesOpen < FaceEvaluation.flagThreshold) && $0.away == ($0.gaze < FaceEvaluation.flagThreshold) }, "阈值与 cull::evaluate 的真实输出一致 (含 0.35 与 0.34)")
        check((try? FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty) == true, "临时图库已清理")
    }
}
