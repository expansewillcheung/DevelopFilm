import CDFCore
import Metal
import SwiftUI

/// 一键布光。左右上下均以眼前的画面为准。
enum LightPreset: String, CaseIterable, Identifiable {
    case rembrandt, butterfly, side, rim, window, sunset
    var id: Self { self }
    var title: String {
        switch self {
        case .rembrandt: "伦勃朗光"
        case .butterfly: "蝴蝶光"
        case .side: "侧光"
        case .rim: "轮廓光"
        case .window: "窗光"
        case .sunset: "暖色夕阳"
        }
    }
    var symbol: String {
        switch self {
        case .rembrandt: "light.overhead.left"
        case .butterfly: "light.max"
        case .side: "circle.lefthalf.filled"
        case .rim: "circle.dashed"
        case .window: "window.vertical.open"
        case .sunset: "sunset.fill"
        }
    }
    var hint: String {
        switch self {
        case .rembrandt: "左前上方 45° 的主光, 暗侧脸颊留一块三角光"
        case .butterfly: "正前上方的柔光, 下方少量补光"
        case .side: "左侧硬光, 明暗各半"
        case .rim: "主体后方左右两盏灯, 勾出边缘"
        case .window: "左侧大面积柔和的窗光"
        case .sunset: "右侧低角度的暖阳"
        }
    }
    /// 新灯是叠加上去的, 先压暗原有光线才看得出光位, 也不会过曝
    var ambient: Float {
        switch self {
        case .rembrandt, .window: -35
        case .butterfly, .sunset: -25
        case .side: -45
        case .rim: -20
        }
    }
}

extension Edit.Light {
    static let positions: ClosedRange<CGFloat> = -0.5...1.5

    // 滑块 ↔ 长度 (以原图高度为单位)。与 LightUniforms.swift 是同一套换算, 改一处须同时改另一处

    /// 点光相对主体平面的前后距离, 负值在后方
    static func height(depth: CGFloat) -> Float { Float(min(max(depth / (depth > 0 ? 1.45 : 1.2) * 100, -100), 100)) }
    /// 平行光: 朝向灯的纵深分量, 与到画面中心的横向距离相比决定仰角
    static func height(elevation: CGFloat) -> Float { Float(min(max(elevation / 1.45 * 100, -100), 100)) }
    static func range(reach: CGFloat) -> Float { Float(min(max(log(max(reach, 0.01) / 0.1) / log(15) * 100, 5), 100)) }
    /// 亮度降到一半的半径, 灯抬高时随之变大
    var radius: CGFloat {
        let h = CGFloat(height) / 100
        let z = 0.15 + (h > 0 ? 1.45 : 1.2) * h, reach = 0.1 * pow(15, CGFloat(range) / 100)
        return sqrt(reach * reach + 0.25 * z * z)
    }

    /// 按当前光色给界面上色的近似值, 5600 K 为白
    var tint: Color {
        let k = Double(kelvin)
        if k <= 5600 {
            let t = min(1, (5600 - k) / 3600)
            return Color(red: 1, green: 1 - 0.45 * t, blue: 1 - 0.8 * t)
        }
        let t = min(1, (k - 5600) / 6400)
        return Color(red: 1 - 0.45 * t, green: 1 - 0.2 * t, blue: 1)
    }
}

extension Edit.Light.Kind {
    var title: String { self == .point ? "点光" : "平行光" }
    var symbol: String { self == .point ? "lightbulb.fill" : "sun.max.fill" }
}

extension Edit.Light.Target {
    var title: String {
        switch self {
        case .all: "全部"
        case .subject: "主体"
        case .background: "背景"
        }
    }
}

extension EditSession {
    static let maxLights = Int(DF_MAX_LIGHTS)

    var canAddLight: Bool { edit.lighting.lights.count < Self.maxLights }
    /// 识别已完成但没有人物或主体: 灯光只能照在平面上
    var isLightingFlat: Bool { isPeopleReady && !hasSubject }

    /// 画面内最大的一张脸; 被裁掉的不算
    var mainFace: FaceGeometry? {
        let t = geometry.sourceToOutput
        return source?.faces.filter {
            let c = CGPoint(x: $0.rect.midX, y: $0.rect.midY).applying(t)
            return (0...1).contains(c.x) && (0...1).contains(c.y)
        }.max { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
    }

    // MARK: 增删

    func addLight(_ kind: Edit.Light.Kind) {
        guard canAddLight else { return }
        // 画面坐标; 避开已有的灯, 手柄不会叠在一起
        let spots: [CGPoint] = [(0.3, 0.25), (0.7, 0.25), (0.3, 0.7), (0.7, 0.7), (0.5, 0.2), (0.5, 0.8), (0.15, 0.5), (0.85, 0.5)].map { CGPoint(x: $0.0, y: $0.1) }
        let t = geometry.sourceToOutput
        let used = edit.lighting.lights.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)).applying(t) }
        let free = spots.first { s in used.allSatisfy { hypot($0.x - s.x, $0.y - s.y) > 0.05 } } ?? spots[0]
        var l = Edit.Light()
        l.kind = kind
        l.place(at: free.applying(geometry.outputToSource))
        update("addLight") { $0.lighting.lights.append(l) }
        endGesture()
        selectedLight = l.id
    }

    func duplicateLight(_ id: UUID) {
        guard canAddLight, let i = edit.lighting.lights.firstIndex(where: { $0.id == id }) else { return }
        var l = edit.lighting.lights[i]
        l.id = UUID()
        // 朝画面中心错开一点, 不会被边界挡回原处
        var p = CGPoint(x: CGFloat(l.x), y: CGFloat(l.y)).applying(geometry.sourceToOutput)
        p.x += p.x < 0.5 ? 0.06 : -0.06
        p.y += p.y < 0.5 ? 0.06 : -0.06
        l.place(at: p.applying(geometry.outputToSource))
        update("duplicateLight") { $0.lighting.lights.insert(l, at: i + 1) }
        endGesture()
        selectedLight = l.id
    }

    func deleteLight(_ id: UUID) {
        if selectedLight == id { selectedLight = nil }
        update("deleteLight") { $0.lighting.lights.removeAll { $0.id == id } }
        endGesture()
    }

    func updateLight(_ id: UUID, _ field: String, _ change: (inout Edit.Light) -> Void) {
        update("light\(id)\(field)") { e in
            if let i = e.lighting.lights.firstIndex(where: { $0.id == id }) { change(&e.lighting.lights[i]) }
        }
    }

    // MARK: 预设

    /// 替换现有灯光并压暗原有光线, 合为一步撤销; 立体感不变
    func applyPreset(_ preset: LightPreset) {
        guard hasSource else { return }
        let lights = Self.lights(for: preset, face: mainFace, source: sourceSize, geometry: geometry)
        update("lightPreset") { ($0.lighting.lights, $0.lighting.ambient) = (lights, preset.ambient) }
        endGesture()
        selectedLight = lights.first?.id
    }

    /// 先在眼前画面的像素空间里摆灯, 再换算回原图 UV, 所以裁剪、旋转、翻转后左仍是左。
    static func lights(for preset: LightPreset, face: FaceGeometry?, source: CGSize, geometry: Geometry) -> [Edit.Light] {
        let (out, toSource) = (geometry.output, geometry.outputToSource)
        /// 画面像素位移 → 原图 UV 位移
        func offset(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let (o, p) = (CGPoint.zero.applying(toSource), CGPoint(x: x / out.width, y: y / out.height).applying(toSource))
            return CGPoint(x: p.x - o.x, y: p.y - o.y)
        }
        let anchor = face.map { CGPoint(x: $0.rect.midX, y: $0.rect.midY) } ?? CGPoint(x: 0.5, y: 0.5).applying(toSource)
        // 面积开方得到的边长不随旋转变化; 没有脸时按常见的半身构图估计
        let size = face.map { sqrt(max(0, $0.rect.width * source.width * $0.rect.height * source.height)) } ?? min(out.width, out.height) * 0.28

        /// x, y, z 以脸的大小为单位: 右、下、朝向相机为正
        func point(_ x: CGFloat, _ y: CGFloat, _ z: CGFloat, _ intensity: Float, softness: Float, shadow: Float) -> Edit.Light {
            let d = offset(x * size, y * size)
            // 超出允许范围时沿原方向整体拉近, 光的角度不变
            func room(_ d: CGFloat, _ a: CGFloat) -> CGFloat {
                let r = Edit.Light.positions
                return abs(d) < 1e-9 ? 1 : max(0, (d > 0 ? r.upperBound - a : a - r.lowerBound) / abs(d))
            }
            let k = min(1, room(d.x, anchor.x), room(d.y, anchor.y))
            var l = Edit.Light()
            l.place(at: CGPoint(x: anchor.x + d.x * k, y: anchor.y + d.y * k))
            l.height = Edit.Light.height(depth: z * k * size / source.height).rounded()
            // 照到脸的另一侧还有余量
            let reach = (sqrt(x * x + y * y + z * z) * k + 1.2) * size
            l.range = Edit.Light.range(reach: reach / source.height).rounded()
            (l.intensity, l.softness, l.shadow) = (intensity, softness, shadow)
            return l
        }
        /// 平行光只看朝原图中心的方向; 手柄放在接近画幅边缘处。z 与横向距离之比决定仰角, 不随画幅比例变化
        func directional(_ x: CGFloat, _ y: CGFloat, _ z: CGFloat, _ intensity: Float, kelvin: Float, softness: Float, shadow: Float) -> Edit.Light {
            let f = geometry.frame
            let k = 0.42 / max(abs(x) / f.width, abs(y) / f.height)
            let d = offset(x * k, y * k)
            var l = Edit.Light()
            l.kind = .directional
            l.place(at: CGPoint(x: 0.5 + d.x, y: 0.5 + d.y))
            l.height = Edit.Light.height(elevation: z * k * hypot(x, y) / source.height).rounded()
            (l.intensity, l.kelvin, l.softness, l.shadow) = (intensity, kelvin, softness, shadow)
            return l
        }

        switch preset {
        case .rembrandt:
            return [point(-1.4, -1.3, 1.4, 60, softness: 40, shadow: 60)]
        case .butterfly:
            return [point(0, -1.6, 1.6, 50, softness: 50, shadow: 45), point(0, 1.5, 1.6, 15, softness: 90, shadow: 0)]
        case .side:
            return [point(-2, -0.1, 0.4, 65, softness: 30, shadow: 60)]
        case .rim:
            return [point(-1.4, -1, -0.8, 70, softness: 25, shadow: 0), point(1.4, -1, -0.8, 50, softness: 25, shadow: 0)].map {
                var l = $0
                l.target = .subject
                l.height = min(l.height, -35) // -30 以后才完全是轮廓光
                return l
            }
        case .window:
            return [directional(-1, -0.35, 1, 42, kelvin: 6200, softness: 85, shadow: 30)]
        case .sunset:
            return [directional(1, -0.25, 0.45, 50, kelvin: 3000, softness: 25, shadow: 45)]
        }
    }
}

extension Edit.Light {
    /// 原图 UV, 超出允许范围时收回
    mutating func place(at p: CGPoint) {
        guard p.x.isFinite, p.y.isFinite else { return }
        let r = Self.positions
        (x, y) = (Float(min(max(p.x, r.lowerBound), r.upperBound)), Float(min(max(p.y, r.lowerBound), r.upperBound)))
    }
}

extension RenderSource {
    /// 蒙版里有没有人物或前景主体, 判断标准与立体信息一致
    var containsSubject: Bool {
        guard let t = masks, t.pixelFormat == .rgba8Unorm, t.storageMode != .private else { return false }
        var px = [UInt8](repeating: 0, count: t.width * t.height * 4)
        px.withUnsafeMutableBytes { p in
            guard let b = p.baseAddress else { return }
            t.getBytes(b, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
        }
        // 零星几个像素不算
        let least = max(1, t.width * t.height / 1000)
        var n = 0
        for i in stride(from: 0, to: px.count, by: 4) where max(px[i], px[i + 1]) > 127 {
            n += 1
            if n >= least { return true }
        }
        return false
    }
}
