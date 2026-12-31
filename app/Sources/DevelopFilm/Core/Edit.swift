import CoreGraphics
import Foundation

/// 一张照片的全部非破坏性编辑。以 JSON 存进图库数据库。
/// 滑块除注明外均为 -100...100 或 0...100。
struct Edit: Codable, Hashable, Sendable {
    /// 数值含义的版本, 随编辑保存。含义变了就加一, 并在 `upgrade` 里换算旧值, 让已有照片保持原样。
    static let currentModel = 3
    var model = currentModel

    // 影调与色彩
    var exposure: Float = 0 // EV, -5...5
    var contrast: Float = 0
    var highlights: Float = 0
    var shadows: Float = 0
    var whites: Float = 0
    var blacks: Float = 0
    var temp: Float = 0 // + 偏暖
    var tint: Float = 0 // + 偏洋红
    var vibrance: Float = 0
    var saturation: Float = 0
    var texture: Float = 0
    var clarity: Float = 0
    var dehaze: Float = 0
    var sharpen: Float = 0 // 0...100
    var noise: Float = 0 { didSet { if noise != oldValue { noiseScale = 2 } } } // 0...100, 亮度降噪 (解码阶段)
    var colorNoise: Float = 0 { didSet { if colorNoise != oldValue { colorNoiseScale = 2 } } } // 0...100
    /// 两个降噪滑块的刻度。1 = 直接当作强度, 小于解码器默认强度时反而比 0 更花; 2 = 从默认强度往上加。
    /// 旧照片保持 1, 重新拖动那个滑块后换成新的。
    var noiseScale = 2
    var colorNoiseScale = 2
    var vignette: Float = 0
    var glow: Float = 0 // 0...100, 柔光镜
    var curve: [CurvePoint] = []
    var curveR: [CurvePoint] = []
    var curveG: [CurvePoint] = []
    var curveB: [CurvePoint] = []
    var hsl: [HSL] = Array(repeating: HSL(), count: 8) // 红橙黄绿青蓝紫洋红
    var gradeShadows = Grade()
    var gradeMidtones = Grade()
    var gradeHighlights = Grade()
    var monochrome = false
    /// 黑白时各色相的明度权重来自 hsl[].l

    var film: FilmLook? = nil
    var lut: LUTLook? = nil
    var beauty = Beauty()
    var strokes: [LiquifyStroke] = []
    var spots: [Spot] = []
    var masks: [LocalMask] = []
    var lighting = Lighting()
    var crop = Crop()

    /// 解码结果取决于这些值, 任何一项变了都要重新解码
    struct Denoise: Hashable, Sendable { var noise, color: Float; var noiseScale, colorScale: Int }
    var denoise: Denoise { Denoise(noise: noise, color: colorNoise, noiseScale: noiseScale, colorScale: colorNoiseScale) }

    static let neutral = Edit()
    var isNeutral: Bool { self == .neutral }

    struct CurvePoint: Codable, Hashable, Sendable { var x: Float; var y: Float }
    struct HSL: Codable, Hashable, Sendable { var h: Float = 0; var s: Float = 0; var l: Float = 0 }
    /// hue 0...360 (OkLab 角度), amount 0...100, lum -100...100
    struct Grade: Codable, Hashable, Sendable { var hue: Float = 0; var amount: Float = 0; var lum: Float = 0 }

    struct FilmLook: Codable, Hashable, Sendable {
        var film = "kodak_portra_400"
        /// nil = 反转片直接观看
        var paper: String? = "kodak_portra_endura"
        var filmEV: Float = 0 // -3...4
        var printEV: Float = 0 // -2...2, + 更暗 (相纸曝光)
        var magenta: Float = 0 // -40...40 CC
        var yellow: Float = 0
        var contrast: Float = 1 // 0.6...1.6
        var couplers: Float = 1 // 0...2
        var grain: Float = 1 // 0...3
        var halation: Float = 1 // 0...5
        /// 底片长边 (mm): 36 = 135, 56 = 6x6/645, 84 = 6x9
        var format: Float = 36
        /// 0...100, 与未加胶片的画面混合
        var amount: Float = 100
        /// 锐度与颗粒的标定。1 = 0.7.0 build 9 及以前, 2 = 按厂商数据表。旧照片保持 1, 重新选胶片或重置质感后换成新的。
        var emulsion = 2
        /// 推冲 (+) / 减冲 (-) 档数, -1...2
        var push: Float = 0
        /// 显影后怎么看: 印相 (反转片直接观看), 扫描仪, 观片台。数值与 dfcore.h 的 DF_OUTPUT_* 一致
        enum Output: Int, Codable, Sendable, CaseIterable { case print, scan, lightbox }
        var output = Output.print
        /// 扫描仪 id, 只在扫描时有用
        var scanner = "standard"
    }
    struct LUTLook: Codable, Hashable, Sendable { var name = ""; var amount: Float = 100 }

    struct Beauty: Codable, Hashable, Sendable { // 全部 0...100
        var smooth: Float = 0 // 中性灰磨皮
        var pores: Float = 80 // 纹理保留
        var even: Float = 0 // 匀肤
        var whiten: Float = 0
        var slim: Float = 0
        var jaw: Float = 0
        var chin: Float = 0 // -100...100
        var eyes: Float = 0
        var nose: Float = 0
        var eyeBright: Float = 0
        var teeth: Float = 0
        var darkCircles: Float = 0
        var lips: Float = 0
        static let neutral = Beauty()
        var isNeutral: Bool { var b = self; b.pores = 80; return b == .neutral }
    }

    /// 坐标均为原图归一化 UV (左上原点); radius 相对原图长边。
    struct LiquifyStroke: Codable, Hashable, Sendable {
        enum Tool: Int, Codable, Sendable, CaseIterable { case push, bloat, pinch, restore }
        var tool = Tool.push
        var radius: Float = 0.05
        var strength: Float = 0.5 // 0...1
        /// 平铺的 [x0, y0, x1, y1, ...]
        var points: [Float] = []
    }
    struct Spot: Codable, Hashable, Sendable {
        var x: Float, y: Float, radius: Float
        var sourceX: Float, sourceY: Float
    }
    struct LocalMask: Codable, Hashable, Sendable, Identifiable {
        enum Kind: Int, Codable, Sendable, CaseIterable { case subject, background, person, skin, sky, linear, radial }
        var id = UUID()
        var kind = Kind.subject
        var inverted = false
        /// linear: a→b 为 0→1 过渡; radial: a = 圆心, b = 半径 (x, y), 均为原图 UV
        var ax: Float = 0.5, ay: Float = 0.5, bx: Float = 0.3, by: Float = 0.3
        var feather: Float = 50
        var exposure: Float = 0 // EV
        var contrast: Float = 0
        var highlights: Float = 0
        var shadows: Float = 0
        var temp: Float = 0
        var tint: Float = 0
        var saturation: Float = 0
        var clarity: Float = 0
    }
    /// 虚拟打光, 在全部调整之后、柔光与胶片之前
    struct Lighting: Codable, Hashable, Sendable {
        var ambient: Float = 0 // -100...0, 压暗原有光线; -100 = -3 EV
        var relief: Float = 60 // 0...100, 立体感
        var lights: [Light] = []
        static let neutral = Lighting()
        var needsRelief: Bool { lights.contains { $0.isOn && $0.intensity > 0 } }
        var isActive: Bool { ambient != 0 || needsRelief }
    }
    /// 坐标为原图 UV, 可略超出画面 (-0.5...1.5)。平行光由 (x, y) 射向画面中心
    struct Light: Codable, Hashable, Sendable, Identifiable {
        enum Kind: Int, Codable, Sendable, CaseIterable { case point, directional }
        enum Target: Int, Codable, Sendable, CaseIterable { case all, subject, background }
        var id = UUID()
        var kind = Kind.point
        var target = Target.all
        var isOn = true
        var x: Float = 0.3, y: Float = 0.25
        var height: Float = 40 // -100...100, 在主体前方多远; 负值 = 后方 (轮廓光)
        var intensity: Float = 50 // 0...100
        var kelvin: Float = 5600 // 2000...12000, 5600 为中性, 越低越暖
        var softness: Float = 50 // 0...100
        var range: Float = 50 // 5...100, 仅点光
        var shadow: Float = 40 // 0...100, 投影浓度
    }
    /// 顺序: 翻转 → 90° 旋转 → 拉直 (绕画面中心) → 裁剪矩形 (归一化, 左上原点)
    struct Crop: Codable, Hashable, Sendable {
        var x: Float = 0, y: Float = 0, w: Float = 1, h: Float = 1
        var angle: Float = 0 // 度, 顺时针为正, -45...45
        var turns = 0 // 顺时针 90° 次数, 0...3
        var flipped = false // 水平翻转
    }
}

extension Edit {
    var json: String {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        // 万一混进 NaN, 只损失那一个字段 (读取时跳过), 不能让整份编辑变成空的
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return (try? e.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// 宽松解码: 旧版本缺少的字段取默认值, 单个字段损坏也不丢掉其余编辑。
    init(json: String?) {
        self = .neutral
        guard let json, let saved = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return }
        merge(saved)
        upgrade(from: (saved["model"] as? NSNumber)?.intValue ?? 1)
        // 按有没有这一项判断, 不看 model。值为 0 时两种刻度相同, 不留标记, 照片才不会显示为已编辑
        if saved["noiseScale"] == nil, noise != 0 { noiseScale = 1 }
        if saved["colorNoiseScale"] == nil, colorNoise != 0 { colorNoiseScale = 1 }
    }

    /// 旧编辑换算成现在的数值, 画面不变。
    private mutating func upgrade(from old: Int) {
        if old < 2 {
            // 1 → 2: 颗粒 1 改为 spektrafilm 的强度 (原来偏强 2.24 倍); 分级色相改为与色轮一致的 OkLab 角度
            if let grain = film?.grain { film?.grain = grain * 2.24 }
            for zone in [\Edit.gradeShadows, \.gradeMidtones, \.gradeHighlights] where self[keyPath: zone].amount != 0 {
                let h = Self.labHue(self[keyPath: zone].hue) * 180 / .pi
                self[keyPath: zone].hue = h >= 360 ? h - 360 : h
            }
        }
        // 2 → 3: 新胶片按厂商数据标定; 已有的保留原来的锐度与颗粒
        if old < 3 { film?.emulsion = 1 }
        model = Self.currentModel
    }

    /// 版本 1 的分级色相 (按 HSV 理解, 0...360) → OkLab 弧度
    private static func labHue(_ hue: Float) -> Float {
        let deg: [Float] = [0, 30, 60, 120, 180, 240, 270, 300, 360]
        let rad: [Float] = [0.506, 0.960, 1.833, 2.478, 3.403, 4.538, 5.236, 5.934, 0.506 + 2 * .pi]
        let h = hue - (hue / 360).rounded(.down) * 360
        let i = deg.firstIndex { h < $0 } ?? 8
        return rad[i - 1] + (rad[i] - rad[i - 1]) * (h - deg[i - 1]) / (deg[i] - deg[i - 1])
    }

    /// 用部分字段覆盖 (自动调整、预设都走这里)。
    mutating func merge(_ partial: [String: Any]) {
        guard var base = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any] else { return }
        // 可选子结构缺字段时用默认值补齐; paper 除外, 缺省即表示反转片直接观看
        if base["film"] == nil, partial["film"] is [String: Any] {
            var film = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(FilmLook()))) as? [String: Any] ?? [:]
            film["paper"] = nil
            base["film"] = film
        }
        for (k, v) in partial {
            var next = base
            if let old = base[k] as? [String: Any], let new = v as? [String: Any] {
                next[k] = old.merging(new) { $1 }
            } else {
                next[k] = v
            }
            if let d = try? JSONSerialization.data(withJSONObject: next), let e = try? JSONDecoder().decode(Edit.self, from: d) {
                self = e
                base = next
            }
        }
    }

    /// 可安全批量同步到其他照片的部分 (排除裁剪、液化、祛瑕等逐张内容)。
    func applyingLook(of other: Edit) -> Edit {
        var e = other
        (e.crop, e.strokes, e.spots) = (crop, strokes, spots)
        return e
    }
}

/// 输出 UV ↔ 原图 UV 的仿射变换, 渲染器与界面共用, 保证画笔落点与像素一致。
struct Geometry {
    let source: CGSize // 已按 EXIF 方向摆正的原图像素尺寸
    let crop: Edit.Crop

    /// 旋转 90° 后的画幅
    var frame: CGSize { crop.turns % 2 == 0 ? source : CGSize(width: source.height, height: source.width) }
    /// 裁剪后的像素尺寸
    var output: CGSize { CGSize(width: max(1, frame.width * CGFloat(crop.w)), height: max(1, frame.height * CGFloat(crop.h))) }

    /// 裁剪后画面 UV (0...1) → 原图 UV
    var outputToSource: CGAffineTransform { cropToFrame.concatenating(frameToSource) }
    var sourceToOutput: CGAffineTransform { outputToSource.inverted() }

    /// 裁剪 UV → 画幅 UV
    var cropToFrame: CGAffineTransform {
        CGAffineTransform(a: CGFloat(crop.w), b: 0, c: 0, d: CGFloat(crop.h), tx: CGFloat(crop.x), ty: CGFloat(crop.y))
    }
    /// 画幅 UV → 原图 UV (裁剪界面显示整个画幅时单独使用)
    var frameToSource: CGAffineTransform {
        CGAffineTransform(translationX: -0.5, y: -0.5)
            .concatenating(CGAffineTransform(scaleX: frame.width, y: frame.height))
            .concatenating(CGAffineTransform(rotationAngle: -CGFloat(crop.angle) * .pi / 180))
            .concatenating(CGAffineTransform(rotationAngle: -CGFloat(crop.turns) * .pi / 2))
            .concatenating(CGAffineTransform(scaleX: (crop.flipped ? -1 : 1) / source.width, y: 1 / source.height))
            .concatenating(CGAffineTransform(translationX: 0.5, y: 0.5))
    }
    /// 拉直后不露出空白角的最大同比例居中裁剪
    static func inscribed(source: CGSize, crop: Edit.Crop, aspect: CGFloat? = nil) -> Edit.Crop {
        var c = crop
        let f = Geometry(source: source, crop: crop).frame
        let r = aspect ?? f.width / f.height
        let a = abs(CGFloat(crop.angle)) * .pi / 180
        // 高为 1、宽为 r 的矩形旋转后的外接框必须落在画幅内
        let k = min(f.width / (r * cos(a) + sin(a)), f.height / (r * sin(a) + cos(a)))
        c.w = Float(min(1, k * r / f.width)); c.h = Float(min(1, k / f.height))
        c.x = (1 - c.w) / 2; c.y = (1 - c.h) / 2
        return c
    }
}
