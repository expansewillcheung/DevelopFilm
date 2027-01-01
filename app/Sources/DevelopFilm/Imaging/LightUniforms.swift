import CDFCore
import CoreGraphics
import Foundation
import simd

/// 打光滑块 → 物理量。手感全部集中在这里; 距离单位是画面高度。
extension Uniforms {
    /// 立体纹理的坐标系
    enum ReliefSpace {
        /// 与输出同一 UV。视口以外的遮挡物看不到, 投影会随平移和分块变化
        case output
        /// 覆盖整张原图 (warpRelief 用单位变换生成)。投影与视口、分块无关
        case source
    }

    static func lighting(_ e: Edit, transform: CGAffineTransform, aspect: Float) -> DFLightingUniforms {
        lighting(e, transform: transform, aspect: aspect, relief: .output)
    }

    static func lighting(_ e: Edit, transform: CGAffineTransform, aspect: Float, relief: ReliefSpace) -> DFLightingUniforms {
        var u = DFLightingUniforms()
        (u.m, u.t) = affine(transform)
        u.aspect = max(aspect, 1e-3)
        // -100 = -3 EV
        u.ambient = exp2(3 * unit(e.lighting.ambient, -100...0, 0))
        // 60 = 识别结果原样
        u.relief = unit(e.lighting.relief, 0...100, 60) / 0.6
        switch relief {
        case .output:
            u.reliefM = SIMD4(1, 0, 0, 1)
            (u.sourceM, u.sourceT) = (u.m, u.t)
            let det = u.m.x * u.m.w - u.m.y * u.m.z
            u.reliefJ = abs(det) > 1e-12 ? SIMD4(u.m.w, -u.m.y, -u.m.z, u.m.x) / det : .zero
        case .source:
            (u.reliefM, u.reliefT) = (u.m, u.t)
            u.reliefJ = SIMD4(1, 0, 0, 1)
            u.sourceM = SIMD4(1, 0, 0, 1)
        }

        let lights = e.lighting.lights.filter { $0.isOn && $0.intensity > 0 }.prefix(Int(DF_MAX_LIGHTS))
        u.count = UInt32(lights.count)
        withUnsafeMutableBytes(of: &u.lights) { raw in
            for (i, l) in lights.enumerated() {
                raw.storeBytes(of: light(l, aspect: u.aspect, monochrome: e.monochrome), toByteOffset: i * MemoryLayout<DFLightUniforms>.stride, as: DFLightUniforms.self)
            }
        }
        return u
    }

    private static func light(_ l: Edit.Light, aspect: Float, monochrome: Bool) -> DFLightUniforms {
        var v = DFLightUniforms()
        // 灯正下方: 50 ≈ +1.2 EV, 100 ≈ +2.5 EV
        let gain = 4.66 * pow(unit(l.intensity, 0...100, 0), 1.8)
        let color = monochrome ? SIMD3<Float>(repeating: 1) : kelvinColor(l.kelvin)
        v.color = SIMD4(color * gain, unit(l.shadow, 0...100, 0))

        let x = clean(l.x, -1...2, 0.5), y = clean(l.y, -1...2, 0.5)
        let height = unit(l.height, -100...100, 40)
        if l.kind == .directional {
            v.directional = 1
            v.position = SIMD2((x - 0.5) * aspect, y - 0.5)
            v.z = 1.45 * height
        } else {
            v.position = SIMD2(x * aspect, y)
            // 0 = 与主体同一平面 (高度约 0.15), 100 = 前方 1.6, -100 = 后方
            v.z = 0.15 + (height > 0 ? 1.45 : 1.2) * height
            // 范围 5 → 0.11, 50 → 0.39, 100 → 1.5; 灯抬高时光斑也随之变大
            let reach = 0.1 * pow(15, unit(l.range, 5...100, 50))
            v.invReach2 = 1 / (reach * reach + 0.25 * v.z * v.z)
        }
        // 0 → -30 由正面光平滑过渡为轮廓光
        let back = min(max(-height / 0.3, 0), 1)
        v.rim = back * back * (3 - 2 * back)

        let soft = unit(l.softness, 0...100, 50)
        v.wrap = 0.5 * soft
        v.size = 0.02 + 0.25 * soft
        v.penumbra = 0.06 + 0.8 * soft

        switch l.target {
        case .all: (v.targetBase, v.targetScale) = (1, 0)
        case .subject: (v.targetBase, v.targetScale) = (0, 1)
        case .background: (v.targetBase, v.targetScale) = (1, -1)
        }
        return v
    }

    /// 色温 → 线性 Rec.2020 颜色, 亮度为 1; 5600 K 恰为 (1, 1, 1)。
    static func kelvinColor(_ kelvin: Float) -> SIMD3<Float> {
        let k = clean(kelvin, 2000...12000, 5600)
        guard k != 5600 else { return SIMD3(repeating: 1) }
        let c = planckian(k) / planckian(5600)
        return c / simd_dot(c, SIMD3(0.2627, 0.6780, 0.0593))
    }

    /// 黑体轨迹 (Krystek 1985, 全程一条光滑曲线) → 线性 Rec.2020
    private static func planckian(_ t: Float) -> SIMD3<Float> {
        let u = (0.860117757 + 1.54118254e-4 * t + 1.28641212e-7 * t * t) / (1 + 8.42420235e-4 * t + 7.08145163e-7 * t * t)
        let v = (0.317398726 + 4.22806245e-5 * t + 4.20481691e-8 * t * t) / (1 - 2.89741816e-5 * t + 1.61456053e-7 * t * t)
        let d = 2 * u - 8 * v + 4
        let x = 3 * u / d, y = 2 * v / d
        let xyz = SIMD3<Float>(x / y, 1, (1 - x - y) / y)
        let rgb = SIMD3(simd_dot(xyz, SIMD3(1.7166512, -0.3556708, -0.2533663)),
                        simd_dot(xyz, SIMD3(-0.6666844, 1.6164812, 0.0157685)),
                        simd_dot(xyz, SIMD3(0.0176399, -0.0427706, 0.9421031)))
        return simd_max(rgb, SIMD3(repeating: 0.01))
    }

    private static func clean(_ x: Float, _ r: ClosedRange<Float>, _ fallback: Float) -> Float {
        x.isFinite ? min(max(x, r.lowerBound), r.upperBound) : fallback
    }
    private static func unit(_ x: Float, _ r: ClosedRange<Float>, _ fallback: Float) -> Float { clean(x, r, fallback) / 100 }
}
