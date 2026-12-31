import CoreGraphics
import Foundation

/// 测量用的统计函数, 不依赖 Vision, 可用已知答案的数字单独验证。
enum FaceStats {
    /// 固定种子的随机数: 同一份数据每次得到同样的区间与划分
    struct Random {
        var state: UInt64
        init(_ seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { Int(next().multipliedFullWidth(by: UInt64(n)).high) }
        mutating func unit() -> Double { Double(next() >> 11) / 9_007_199_254_740_992 }
    }

    // MARK: 自助法

    struct Estimate {
        var value: Double?
        var low: Double?, high: Double?
        /// 比例恰为 0 或 1 时重抽样得不到宽度, 改用按组数计算的 Wilson 区间
        var isWilson = false
    }

    /// 以「组」(同一个人) 为单位有放回重抽样: 同一个人的多张照片彼此相关, 逐张重抽样会让区间过窄。
    /// stat 收到每组被抽中的次数, 可一次返回多个统计量
    static func bootstrap(units: Int, rounds: Int, seed: UInt64 = 1, _ stat: ([Double]) -> [Double?]) -> [Estimate] {
        let point = stat([Double](repeating: 1, count: units))
        var draws = [[Double]](repeating: [], count: point.count)
        var random = Random(seed)
        if units > 1 {
            for _ in 0..<rounds {
                var w = [Double](repeating: 0, count: units)
                for _ in 0..<units { w[random.below(units)] += 1 }
                for (i, v) in stat(w).enumerated() { if let v { draws[i].append(v) } }
            }
        }
        return point.enumerated().map { i, p in
            let d = draws[i].sorted()
            // 多数重抽样里算不出来 (例如只有一两个人闭眼), 或毫无变化时, 不给区间
            guard p != nil, d.count >= max(20, rounds / 2), d.last! - d.first! > 1e-12 else { return Estimate(value: p) }
            return Estimate(value: p, low: quantile(d, 0.025), high: quantile(d, 0.975))
        }
    }

    static func quantile(_ sorted: [Double], _ q: Double) -> Double {
        let x = q * Double(sorted.count - 1), i = Int(x)
        return i + 1 < sorted.count ? sorted[i] + (sorted[i + 1] - sorted[i]) * (x - Double(i)) : sorted[i]
    }

    static func wilson(_ p: Double, _ n: Int) -> (Double, Double) {
        let z = 1.959964, n = Double(n), d = 1 + z * z / n
        let c = (p + z * z / (2 * n)) / d, h = z * (p * (1 - p) / n + z * z / (4 * n * n)).squareRoot() / d
        return (max(0, c - h), min(1, c + h))
    }

    /// Σnum / Σden。准确率、召回率、误报率都是这种形式
    struct Part { var unit: Int; var num: Double; var den: Double }
    static func ratio(_ parts: [Part], units: Int, rounds: Int) -> Estimate {
        var num = [Double](repeating: 0, count: units), den = num
        for p in parts { num[p.unit] += p.num; den[p.unit] += p.den }
        let used = (0..<units).filter { den[$0] > 0 }
        var e = bootstrap(units: used.count, rounds: rounds) { w in
            var a = 0.0, b = 0.0
            for (k, u) in used.enumerated() { a += w[k] * num[u]; b += w[k] * den[u] }
            return [b > 0 ? a / b : nil]
        }[0]
        if let v = e.value, e.low == nil, v == 0 || v == 1 {
            let (l, h) = wilson(v, used.count)
            e = Estimate(value: v, low: l, high: h, isWilson: true)
        }
        return e
    }

    // MARK: 二分类

    /// 数值在阈值哪一侧判为阳性。与应用一致: 睁眼分 < 阈值为闭眼, 相似度 >= 阈值为同一人
    enum Side { case below, atLeast }

    struct Sample {
        var value: Float
        var positive: Bool
        var unit: Int
        /// 人脸对涉及的另一个人; -1 = 没有
        var other = -1
        func weight(_ w: [Double]) -> Double { other < 0 ? w[unit] : w[unit] * w[other] }
    }

    struct Confusion: Equatable {
        var tp = 0.0, fn = 0.0, fp = 0.0, tn = 0.0
        var recall: Double? { tp + fn > 0 ? tp / (tp + fn) : nil }
        var falseAlarm: Double? { fp + tn > 0 ? fp / (fp + tn) : nil }
        var balanced: Double? { recall.flatMap { r in falseAlarm.map { (r + 1 - $0) / 2 } } }
        mutating func add(positive: Bool, called: Bool, _ w: Double = 1) {
            switch (positive, called) {
            case (true, true): tp += w
            case (true, false): fn += w
            case (false, true): fp += w
            case (false, false): tn += w
            }
        }
    }

    static func called(_ v: Float, _ t: Float, _ side: Side) -> Bool { side == .below ? v < t : v >= t }

    static func confusion(_ s: [Sample], _ t: Float, _ side: Side, _ w: [Double]? = nil) -> Confusion {
        var c = Confusion()
        for x in s { c.add(positive: x.positive, called: called(x.value, t, side), w.map(x.weight) ?? 1) }
        return c
    }

    /// 阳性比阴性更偏向阳性一侧的概率, 相等算一半。samples 须已按 value 升序
    static func auc(sorted s: [Sample], _ side: Side, _ w: [Double]? = nil) -> Double? {
        var pos = 0.0, neg = 0.0, area = 0.0 // area = 阳性小于阴性的加权对数
        var i = 0
        while i < s.count {
            var (p, n) = (0.0, 0.0), j = i
            while j < s.count, s[j].value == s[i].value {
                let k = w.map(s[j].weight) ?? 1
                if s[j].positive { p += k } else { n += k }
                j += 1
            }
            area += n * (pos + p / 2)
            pos += p
            neg += n
            i = j
        }
        guard pos > 0, neg > 0 else { return nil }
        let a = area / (pos * neg)
        return side == .below ? a : 1 - a
    }

    /// 只能用于校准集。limit 为空: 平衡准确率最高; 否则在误报率不超过 limit 的前提下检出最多
    static func fit(_ s: [Sample], _ grid: [Float], _ side: Side, limit: Double? = nil) -> Float? {
        var best: (t: Float, score: Double, alarm: Double)?
        for t in grid {
            let c = confusion(s, t, side)
            guard let r = c.recall, let f = c.falseAlarm, let b = c.balanced else { return nil }
            if let limit, f > limit { continue }
            let v = limit == nil ? b : r
            // 同分时取误报更低的
            if best == nil || v > best!.score + 1e-12 || (abs(v - best!.score) <= 1e-12 && f < best!.alarm) { best = (t, v, f) }
        }
        return best?.t
    }

    // MARK: 框匹配

    static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let both = i.width * i.height
        return Double(both / max(a.width * a.height + b.width * b.height - both, 1e-12))
    }

    /// 一对一匹配, 重合最多的先配。返回每个标注框对应的检出序号
    static func match(_ labels: [CGRect], _ found: [CGRect], floor: Double) -> [(index: Int, iou: Double)?] {
        var out = [(index: Int, iou: Double)?](repeating: nil, count: labels.count)
        var pairs: [(l: Int, f: Int, v: Double)] = []
        for (l, a) in labels.enumerated() { for (f, b) in found.enumerated() { let v = iou(a, b); if v >= floor { pairs.append((l, f, v)) } } }
        var used = Set<Int>()
        for p in pairs.sorted(by: { ($1.v, $0.l, $0.f) < ($0.v, $1.l, $1.f) }) where out[p.l] == nil && !used.contains(p.f) {
            out[p.l] = (p.f, p.v)
            used.insert(p.f)
        }
        return out
    }

    // MARK: 人物

    /// 人脸对。数量随人脸数平方增长, 每类超过 cap 时随机抽样; total 为抽样前的总数
    static func pairs(_ v: [[Float]], _ person: [Int], cap: Int) -> (samples: [Sample], same: Int, different: Int) {
        let unit = v.map { x -> [Float] in
            let n = x.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return n > 0 ? x.map { $0 / n } : x
        }
        func make(_ i: Int, _ j: Int) -> Sample {
            var d: Float = 0
            if unit[i].count == unit[j].count { for k in unit[i].indices { d += unit[i][k] * unit[j][k] } }
            return person[i] == person[j] ? Sample(value: d, positive: true, unit: person[i]) : Sample(value: d, positive: false, unit: person[i], other: person[j])
        }
        var out: [Sample] = [], random = Random(2)
        let groups = Dictionary(grouping: person.indices, by: { person[$0] }).sorted { $0.key < $1.key }.map(\.value)
        let same = groups.reduce(0) { $0 + $1.count * ($1.count - 1) / 2 }
        let different = person.count * (person.count - 1) / 2 - same
        for g in groups { for a in g.indices { for b in g.indices.dropFirst(a + 1) where same <= cap || random.unit() < Double(cap) / Double(same) { out.append(make(g[a], g[b])) } } }
        if different <= cap {
            for i in person.indices { for j in person.indices.dropFirst(i + 1) where person[i] != person[j] { out.append(make(i, j)) } }
        } else {
            var n = 0
            while n < cap {
                let (i, j) = (random.below(person.count), random.below(person.count))
                if person[i] != person[j] { out.append(make(i, j)); n += 1 }
            }
        }
        return (out, same, different)
    }

    /// 聚类的成对精确率与召回率。cluster 为 -1 = 没进入任何类 (未检出), 自成一类。
    /// 加权含义: 某人被抽中 w 次就当作 w 个不同的人, 不同副本之间不成对
    struct Clustering {
        private var cells: [(person: Int, n: Double)] = [], ranges: [Range<Int>] = []
        private var sizes: [Int: Double] = [:]

        init(person: [Int], cluster: [Int]) {
            for p in person { sizes[p, default: 0] += 1 }
            var table: [Int: [Int: Double]] = [:]
            for (p, c) in zip(person, cluster) where c >= 0 { table[c, default: [:]][p, default: 0] += 1 }
            for c in table.keys.sorted() {
                let start = cells.count
                cells += table[c]!.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
                ranges.append(start..<cells.count)
            }
        }
        func score(_ w: [Double]) -> (precision: Double?, recall: Double?, f1: Double?) {
            var hit = 0.0, called = 0.0, truth = 0.0
            for r in ranges {
                var sum = 0.0, squares = 0.0
                for c in cells[r] {
                    let k = w[c.person], own = k * c.n * (c.n - 1) / 2
                    hit += own
                    called += own
                    sum += k * c.n
                    squares += k * k * c.n * c.n
                }
                called += (sum * sum - squares) / 2
            }
            for (p, n) in sizes { truth += w[p] * n * (n - 1) / 2 }
            let p = called > 0 ? hit / called : nil, r = truth > 0 ? hit / truth : nil
            return (p, r, truth > 0 ? 2 * hit / (called + truth) : nil)
        }
    }

    // MARK: 分组

    /// 键有交集的图片归为一组 (合照会把几个人连在一起)。没有键的图片各自成组
    static func groups(_ keys: [[String]]) -> [Int] {
        var parent = Array(keys.indices), owner: [String: Int] = [:]
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        for (i, k) in keys.enumerated() {
            for key in k {
                if let o = owner[key] {
                    let (a, b) = (root(o), root(i))
                    parent[max(a, b)] = min(a, b)
                } else { owner[key] = i }
            }
        }
        var names: [Int: Int] = [:]
        return keys.indices.map { i in let r = root(i), n = names.count; return names[r] ?? { names[r] = n; return n }() }
    }

    /// 整组划入校准或测试: 大组先放, 每次放进图片较少的一半; 同样大小的按固定种子打乱
    static func calibration(_ unit: [Int]) -> [Bool] {
        let n = (unit.max() ?? -1) + 1
        var size = [Int](repeating: 0, count: n), random = Random(3)
        for u in unit { size[u] += 1 }
        let tie = (0..<n).map { _ in random.next() }
        var half = [Bool](repeating: false, count: n), a = 0, b = 0
        for u in (0..<n).sorted(by: { (size[$1], tie[$0]) < (size[$0], tie[$1]) }) {
            half[u] = a <= b
            if half[u] { a += size[u] } else { b += size[u] }
        }
        return unit.map { half[$0] }
    }
}
