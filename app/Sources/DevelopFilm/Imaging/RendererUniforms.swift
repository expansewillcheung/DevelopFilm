import CDFCore
import CoreGraphics
import Foundation
import simd

/// Edit → 着色器常量的换算。滑块的手感 (量程、斜率) 集中在这里和 .metal 里。
enum Uniforms {
    /// 与 core/src/auto.rs 的 TEMP_GAIN / TINT_GAIN 一致, 否则自动白平衡会偏
    static let tempGain: Float = 0.6
    static let tintGain: Float = 0.4

    static func affine(_ t: CGAffineTransform) -> (m: SIMD4<Float>, t: SIMD2<Float>) {
        (SIMD4(Float(t.a), Float(t.b), Float(t.c), Float(t.d)), SIMD2(Float(t.tx), Float(t.ty)))
    }

    /// 裁剪后的视口 UV → 原图 UV
    static func transform(_ g: Geometry, viewport: CGRect, showFrame: Bool) -> CGAffineTransform {
        CGAffineTransform(a: viewport.width, b: 0, c: 0, d: viewport.height, tx: viewport.minX, ty: viewport.minY)
            .concatenating(showFrame ? g.frameToSource : g.outputToSource)
    }

    static func face(_ f: FaceGeometry, aspect: CGFloat) -> DFFaceUniforms {
        func p(_ q: CGPoint) -> SIMD2<Float> { SIMD2(Float(q.x * aspect), Float(q.y)) }
        var u = DFFaceUniforms()
        u.center = p(CGPoint(x: f.rect.midX, y: f.rect.midY))
        u.size = SIMD2(Float(f.rect.width * aspect), Float(f.rect.height))
        (u.eyeL, u.eyeR) = (p(f.leftEye), p(f.rightEye))
        (u.nose, u.mouth, u.chin) = (p(f.nose), p(f.mouth), p(f.chin))
        u.eyeRadius = Float(f.eyeRadius)
        u.mouthSize = SIMD2(Float(f.mouthSize.width * aspect), Float(f.mouthSize.height))

        // 横轴由双眼连线得出, 再用嘴的位置确定正反, 不依赖检测器对左右和滚转角的约定
        let d = u.eyeR - u.eyeL
        var axis = simd_length(d) > 1e-4 ? simd_normalize(d) : SIMD2(Float(cos(f.roll)), Float(sin(f.roll)))
        let toMouth = u.mouth - (u.eyeL + u.eyeR) * 0.5
        if simd_dot(toMouth, SIMD2(-axis.y, axis.x)) < 0 { axis = -axis }
        u.axis = axis

        var outline = f.jaw.map(p)
        if outline.count < 3 {
            // 没有轮廓点: 用脸框内接椭圆的下半部
            let down = SIMD2(-axis.y, axis.x)
            outline = (0...8).map { i in
                let t = Float.pi * (1 - Float(i) / 8)
                return u.center + axis * cos(t) * u.size.x * 0.5 + down * sin(t) * u.size.y * 0.5
            }
        }
        if simd_dot(outline[outline.count - 1] - outline[0], axis) < 0 { outline.reverse() }
        let even = resample(outline, count: 8)
        withUnsafeMutableBytes(of: &u.jaw) { raw in
            for (i, q) in even.enumerated() { raw.storeBytes(of: q, toByteOffset: i * MemoryLayout<SIMD2<Float>>.stride, as: SIMD2<Float>.self) }
        }
        return u
    }

    /// 折线按弧长等距重采样
    static func resample(_ pts: [SIMD2<Float>], count: Int) -> [SIMD2<Float>] {
        var acc: [Float] = [0]
        for i in 1..<pts.count { acc.append(acc[i - 1] + simd_distance(pts[i], pts[i - 1])) }
        let total = acc[acc.count - 1]
        guard total > 1e-6 else { return Array(repeating: pts[0], count: count) }
        var j = 1
        return (0..<count).map { k in
            let s = total * Float(k) / Float(count - 1)
            while j < pts.count - 1, acc[j] < s { j += 1 }
            let span = max(acc[j] - acc[j - 1], 1e-9)
            return pts[j - 1] + (pts[j] - pts[j - 1]) * min(max((s - acc[j - 1]) / span, 0), 1)
        }
    }

    /// 笔画 → 等距印章。逐段展开, 因此续画时已有印章不变, 位移场可以增量更新。
    static func stamps(_ strokes: [Edit.LiquifyStroke], aspect: Float) -> [DFStampUniforms] {
        var out: [DFStampUniforms] = []
        for s in strokes {
            let radius = max(s.radius, 0.001) * max(aspect, 1) // 相对长边 → 相对高度
            let pts = stride(from: 0, to: s.points.count - 1, by: 2).map { SIMD2(s.points[$0], s.points[$0 + 1]) }
            func stamp(_ c: SIMD2<Float>, _ d: SIMD2<Float>) {
                var u = DFStampUniforms()
                (u.center, u.delta, u.radius, u.aspect) = (c, d, radius, aspect)
                (u.strength, u.tool) = (s.strength, UInt32(s.tool.rawValue))
                out.append(u)
            }
            if s.tool != .push, let first = pts.first { stamp(first, .zero) }
            for (a, b) in zip(pts, pts.dropFirst()) {
                let d = b - a
                let n = max(1, Int((simd_length(d * SIMD2(aspect, 1)) / (radius * 0.25)).rounded(.up)))
                for i in 1...n { stamp(a + d * (Float(i) / Float(n)), d / Float(n)) }
            }
        }
        return out
    }

    /// 界面色相 (HSV, 0...360) → OkLab 角度; 锚点与 Develop.metal 的 kHue 相同
    static func labHue(_ hue: Float) -> Float {
        let deg: [Float] = [0, 30, 60, 120, 180, 240, 270, 300, 360]
        let rad: [Float] = [0.506, 0.960, 1.833, 2.478, 3.403, 4.538, 5.236, 5.934, 0.506 + 2 * .pi]
        let h = hue - (hue / 360).rounded(.down) * 360
        let i = (deg.firstIndex { h < $0 } ?? 8)
        return rad[i - 1] + (rad[i] - rad[i - 1]) * (h - deg[i - 1]) / (deg[i] - deg[i - 1])
    }

    static func develop(_ e: Edit, transform t: CGAffineTransform, aspect: Float, pixelScale: Float, hasPeople: Bool) -> DFDevelopUniforms {
        var u = DFDevelopUniforms()
        (u.m, u.t) = affine(t)
        u.aspect = aspect
        u.exposure = e.exposure
        u.contrast = e.contrast / 100
        u.highlights = e.highlights / 100
        u.shadows = e.shadows / 100
        u.whites = e.whites / 100
        u.blacks = e.blacks / 100
        u.temp = e.temp / 100
        u.tint = e.tint / 100
        u.vibrance = e.vibrance / 100
        u.saturation = e.saturation / 100
        u.texture = e.texture / 100
        u.clarity = e.clarity / 100
        u.dehaze = e.dehaze / 100
        u.detailRadius = max(1, 3 * pixelScale)
        (u.tempGain, u.tintGain) = (tempGain, tintGain)
        u.monochrome = e.monochrome ? 1 : 0

        let b = e.beauty
        u.smooth = b.smooth / 100
        u.pores = b.pores / 100
        u.even = b.even / 100
        u.whiten = b.whiten / 100
        u.eyeBright = b.eyeBright / 100
        u.teeth = b.teeth / 100
        u.darkCircles = b.darkCircles / 100
        u.lips = b.lips / 100
        u.hasSkin = hasPeople && usesSkinBands(b) ? 1 : 0

        func grade(_ g: Edit.Grade) -> SIMD4<Float> {
            let a = labHue(g.hue), r = g.amount / 100 * 0.14
            return SIMD4(cos(a) * r, sin(a) * r, g.lum / 100, 0)
        }
        u.gradeShadows = grade(e.gradeShadows)
        u.gradeMidtones = grade(e.gradeMidtones)
        u.gradeHighlights = grade(e.gradeHighlights)

        withUnsafeMutableBytes(of: &u.hsl) { raw in
            for (i, c) in e.hsl.prefix(8).enumerated() {
                raw.storeBytes(of: SIMD4<Float>(c.h / 100 * 0.52, c.s / 100, c.l / 100, 0), toByteOffset: i * 16, as: SIMD4<Float>.self)
            }
        }
        let locals = e.masks.prefix(Int(DF_MAX_LOCALS))
        u.localCount = UInt32(locals.count)
        withUnsafeMutableBytes(of: &u.locals) { raw in
            for (i, m) in locals.enumerated() {
                var l = DFLocalUniforms()
                (l.a, l.b) = (SIMD2(m.ax, m.ay), SIMD2(m.bx, m.by))
                l.feather = m.feather
                l.exposure = m.exposure
                l.contrast = m.contrast / 100
                l.highlights = m.highlights / 100
                l.shadows = m.shadows / 100
                l.temp = m.temp / 100
                l.tint = m.tint / 100
                l.saturation = m.saturation / 100
                l.clarity = m.clarity / 100
                l.kind = UInt32(m.kind.rawValue)
                l.inverted = m.inverted ? 1 : 0
                raw.storeBytes(of: l, toByteOffset: i * MemoryLayout<DFLocalUniforms>.stride, as: DFLocalUniforms.self)
            }
        }
        return u
    }

    static func usesSkinBands(_ b: Edit.Beauty) -> Bool { b.smooth > 0 || b.even > 0 || b.darkCircles > 0 }
    static func reshapes(_ b: Edit.Beauty) -> Bool { b.slim > 0 || b.jaw > 0 || b.chin != 0 || b.eyes > 0 || b.nose > 0 }
    /// 是否有依赖大尺度底层的调整
    static func usesGuide(_ e: Edit) -> Bool {
        e.contrast != 0 || e.highlights != 0 || e.shadows != 0 || e.clarity != 0 || e.dehaze != 0 || e.texture != 0
            || e.beauty.eyeBright > 0 || !e.masks.isEmpty
    }
}
