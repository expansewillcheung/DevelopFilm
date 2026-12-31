import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd

/// 虚拟打光所需的立体信息: 由蒙版、五官几何与亮度推算法线和高度。
/// 输出为原图画幅 rgba16Float: RG 法线 xy (y 向下), B 高度 (相对画面高度), A 主体权重。
/// 全程只用 CPU 且结果确定, 预览与导出一致。
enum ReliefBuilder {
    static let longEdge = 1024

    // MARK: 接入

    /// 需先完成 prepareRetouch。没有蒙版时按无主体处理。url 用于读取内嵌深度, 可省略。
    static func make(_ s: RenderSource, url: URL?) async throws -> MTLTexture {
        let image = try await ImageSupport.visionImage(s, longEdge: longEdge)
        let (w, h) = (image.width, image.height)
        let lum = luminance(image)
        var masks: [UInt8] = [], mw = 0, mh = 0
        if let t = s.masks, t.pixelFormat == .rgba8Unorm, t.storageMode != .private {
            (mw, mh) = (t.width, t.height)
            masks = [UInt8](repeating: 0, count: mw * mh * 4)
            masks.withUnsafeMutableBytes { p in
                guard let b = p.baseAddress else { return }
                t.getBytes(b, bytesPerRow: mw * 4, from: MTLRegionMake2D(0, 0, mw, mh), mipmapLevel: 0)
            }
        }
        let aspect = Float(s.fullSize.width / max(1, s.fullSize.height))
        let px = build(masks: masks, maskWidth: mw, maskHeight: mh, luminance: lum, faces: s.faces, disparity: url.flatMap(disparity),
                       aspect: aspect, width: w, height: h)
        let t = try Renderer.shared.device.workTexture(w, h, .rgba16Float, storage: .shared)
        t.label = "relief"
        px.withUnsafeBytes { p in
            guard let b = p.baseAddress else { return }
            t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: b, bytesPerRow: w * 8)
        }
        return t
    }

    /// 感知亮度 0...1, 首行为顶, 与图像同尺寸
    static func luminance(_ image: CGImage) -> [Float] {
        let (w, h) = (image.width, image.height)
        var gray = [UInt8](repeating: 0, count: w * h)
        gray.withUnsafeMutableBytes { p in
            guard let space = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
                  let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return gray.map { Float($0) / 255 }
    }

    /// 文件内嵌的视差 (越近越大), 已按拍摄方向摆正。深度会换算成视差。
    static func disparity(_ url: URL) -> (values: [Float], width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(src)
        for type in [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth] {
            guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, index, type) as? [AnyHashable: Any],
                  var depth = try? AVDepthData(fromDictionaryRepresentation: info) else { continue }
            let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any]
            if let raw = (props?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value, let o = CGImagePropertyOrientation(rawValue: raw), o != .up {
                depth = depth.applyingExifOrientation(o)
            }
            if depth.depthDataType != kCVPixelFormatType_DisparityFloat32 { depth = depth.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32) }
            let b = depth.depthDataMap
            guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { continue }
            defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(b) else { continue }
            let (w, h, row) = (CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), CVPixelBufferGetBytesPerRow(b))
            var out = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                let p = (base + y * row).assumingMemoryBound(to: Float.self)
                for x in 0..<w { out[y * w + x] = p[x] }
            }
            return (out, w, h)
        }
        return nil
    }

    // MARK: 合成

    /// luminance 为感知亮度, 尺寸须为 width × height; 尺寸不符的输入会被忽略。aspect = 宽 / 高。
    static func build(masks: [UInt8], maskWidth: Int, maskHeight: Int, luminance: [Float], faces: [FaceGeometry],
                      disparity: (values: [Float], width: Int, height: Int)?, aspect: Float, width: Int, height: Int) -> [Float16] {
        let (w, h) = (max(1, width), max(1, height))
        let aspect = aspect.isFinite && aspect > 0 ? aspect : Float(w) / Float(h)
        var out = [Float16](repeating: 0, count: w * h * 4)

        // 计算网格: 长边 512, 起伏本身是低频的
        let k = min(1, 512 / Float(max(w, h)))
        let (sw, sh) = (max(2, Int((Float(w) * k).rounded())), max(2, Int((Float(h) * k).rounded())))
        let lum = luminance.count == w * h ? Plane(w, h, luminance.map { $0.isFinite ? min(1, max(0, $0)) : 0 }) : Plane(w, h)
        let smallLum = lum.resized(sw, sh)

        var subject = Plane(w, h), sky = Plane(sw, sh)
        if maskWidth > 0, maskHeight > 0, masks.count == maskWidth * maskHeight * 4 {
            var s = Plane(maskWidth, maskHeight), a = s
            for i in 0..<(maskWidth * maskHeight) {
                s.v[i] = Float(max(masks[i * 4], masks[i * 4 + 1])) / 255
                a.v[i] = Float(masks[i * 4 + 3]) / 255
            }
            subject = refine(extendToBorder(s.resized(w, h)), lum, sw, sh)
            sky = a.resized(sw, sh)
        }
        let smallMask = subject.resized(sw, sh)

        // 躯干
        let hasSubject = smallMask.v.contains { $0 > 0.5 }
        var body = Field(sw, sh)
        if hasSubject {
            body = inflate(smallMask, aspect)
            if let d = disparity { body = shaped(body, by: d, smallMask, aspect) }
        }

        // 五官: 由远 (小) 到近 (大) 依次叠放
        let heads = faces.compactMap { Head($0, aspect: aspect, pixel: 1 / Float(h)) }.sorted { ($0.scale, $0.origin.y) < ($1.scale, $1.origin.y) }
        let fine = detail(smallLum, smallMask, sky, aspect)

        var full = Field(height: body.height.resized(w, h), gx: body.gx.resized(w, h), gy: body.gy.resized(w, h))
        var keep = Plane(w, h, 1) // 细节保留量, 脸上为 0
        for head in heads { head.apply(&full, &keep, subject, aspect) }

        let (fx, fy) = (fine.gx.resized(w, h), fine.gy.resized(w, h))
        out.withUnsafeMutableBufferPointer { o in
            let o = o.baseAddress!
            rows(h) { y in
                for i in (y * w)..<((y + 1) * w) {
                    let a = subject.v[i]
                    // 边缘处朝向渐回正面, 光不会在发丝和肩线外描出亮边
                    let edge = smooth(a, 0.05, 0.75)
                    var g = SIMD2(full.gx.v[i], full.gy.v[i]) * edge
                    g /= (1 + simd_length_squared(g) / 9).squareRoot() // 坡度上限 3
                    g += SIMD2(fx.v[i], fy.v[i]) * keep.v[i]
                    let n = SIMD2(-g.x, -g.y) / (1 + simd_length_squared(g)).squareRoot()
                    let z = full.height.v[i] * edge
                    let ok = n.x.isFinite && n.y.isFinite && z.isFinite
                    o[i * 4] = ok ? Float16(n.x) : 0
                    o[i * 4 + 1] = ok ? Float16(n.y) : 0
                    o[i * 4 + 2] = ok ? Float16(max(0, z)) : 0
                    o[i * 4 + 3] = Float16(min(1, max(0, a)))
                }
            }
        }
        return out
    }

    // MARK: 蒙版

    /// 分割结果常在画面最外几个像素衰减。被画面裁掉的身体要一直延伸到边缘, 否则会在边上收圆。
    /// 只补仍有残余蒙版的地方, 头顶离画面边缘很近但没有被裁时不受影响。
    private static func extendToBorder(_ m: Plane) -> Plane {
        var m = m
        let b = 4
        guard min(m.w, m.h) > b * 4 else { return m }
        func fill(_ at: (Int) -> Int) {
            let v = m.v[at(b)]
            guard v > 0.5, m.v[at(1)] > 0.5 else { return }
            for i in 0..<b { m.v[at(i)] = max(m.v[at(i)], v) }
        }
        for y in 0..<m.h {
            fill { y * m.w + $0 }
            fill { y * m.w + m.w - 1 - $0 }
        }
        for x in 0..<m.w {
            fill { $0 * m.w + x }
            fill { (m.h - 1 - $0) * m.w + x }
        }
        return m
    }

    /// 引导滤波: 蒙版边缘贴合图像边缘。系数在小图上求, 再乘全分辨率亮度。
    private static func refine(_ mask: Plane, _ lum: Plane, _ sw: Int, _ sh: Int) -> Plane {
        let (p, i) = (mask.resized(sw, sh), lum.resized(sw, sh))
        let r = max(1, max(sw, sh) / 100)
        let mi = i.blurred(r), mp = p.blurred(r), ii = zip(i, i, *).blurred(r), ip = zip(i, p, *).blurred(r)
        var a = Plane(sw, sh), b = a, c = a
        for j in 0..<(sw * sh) {
            let v = max(0, ii.v[j] - mi.v[j] * mi.v[j]), cov = ip.v[j] - mi.v[j] * mp.v[j]
            a.v[j] = cov / (v + 0.0008)
            b.v[j] = mp.v[j] - a.v[j] * mi.v[j]
            c.v[j] = v / (v + 0.0025) // 边缘两侧亮度接近时不可信, 保留原蒙版
        }
        let (fa, fb, fc) = (a.blurred(r).resized(mask.w, mask.h), b.blurred(r).resized(mask.w, mask.h), c.blurred(r).resized(mask.w, mask.h))
        var out = mask
        out.edit { o in
            rows(mask.h) { y in
                for j in (y * mask.w)..<((y + 1) * mask.w) {
                    let q = min(1, max(0, fa.v[j] * lum.v[j] + fb.v[j]))
                    let m = mask.v[j]
                    // 只在过渡带内改动, 主体内部的明暗不会变成破洞
                    let band = 4 * m * (1 - m)
                    o[j] = smooth(m + (q - m) * fc.v[j] * min(1, band * 1.5), 0.12, 0.88)
                }
            }
        }
        return out
    }

    // MARK: 躯干

    /// 解 ∇²φ - κφ = -c (主体内), 轮廓处 φ = 0, 画面边界为自由边; 高度 = √φ。
    /// 细长的部分截面近似椭圆, 大面积处由 κ 限制厚度。由粗到细逐层求解, 每层只需少量迭代。
    private static func inflate(_ mask: Plane, _ aspect: Float) -> Field {
        let c: Float = 2 * 0.8 * 0.8, kappa = c / (0.3 * 0.3)
        var levels = [mask]
        while let l = levels.last, min(l.w, l.h) > 10 { levels.append(l.resized((l.w + 1) / 2, (l.h + 1) / 2)) }
        var phi = Plane(levels[levels.count - 1].w, levels[levels.count - 1].h)
        for (n, m) in levels.enumerated().reversed() {
            if phi.w != m.w || phi.h != m.h { phi = phi.resized(m.w, m.h) }
            let (w, h) = (m.w, m.h)
            let ax = (Float(w) / aspect) * (Float(w) / aspect), ay = Float(h) * Float(h)
            var inv = m, src = m
            for i in 0..<(w * h) {
                let s = smooth(m.v[i], 0.3, 0.7)
                inv.v[i] = 1 / (2 * ax + 2 * ay + kappa + 40 * (ax + ay) * (1 - s))
                src.v[i] = c * s
            }
            var next = phi
            for _ in 0..<(n == levels.count - 1 ? 200 : n == 0 ? 16 : 40) {
                let cur = phi
                next.edit { o in
                    rows(h) { y in
                        let r = y * w, up = max(0, y - 1) * w, dn = min(h - 1, y + 1) * w
                        cur.v.withUnsafeBufferPointer { p in
                            inv.v.withUnsafeBufferPointer { inv in
                                src.v.withUnsafeBufferPointer { src in
                                    func step(_ x: Int, _ l: Int, _ rr: Int) {
                                        let v = (ax * (p[r + l] + p[r + rr]) + ay * (p[up + x] + p[dn + x]) + src[r + x]) * inv[r + x]
                                        o[r + x] = p[r + x] + (v - p[r + x]) * 0.8
                                    }
                                    step(0, 0, min(1, w - 1))
                                    if w > 2 { for x in 1..<(w - 1) { step(x, x - 1, x + 1) } }
                                    if w > 1 { step(w - 1, w - 2, w - 1) }
                                }
                            }
                        }
                    }
                }
                swap(&phi, &next)
            }
        }
        return Field(root: phi, aspect)
    }

    /// 有内嵌视差时, 大形取自视差, 轮廓附近仍用充气结果收圆。
    private static func shaped(_ f: Field, by d: (values: [Float], width: Int, height: Int), _ mask: Plane, _ aspect: Float) -> Field {
        guard d.width > 7, d.height > 7, d.values.count == d.width * d.height,
              abs(log(Float(d.width) / Float(d.height) / aspect)) < 0.06 else { return f } // 画幅对不上说明方向或裁切不同
        var valid = Plane(d.width, d.height), value = valid
        for i in 0..<d.values.count where d.values[i].isFinite && d.values[i] > 0 { (valid.v[i], value.v[i]) = (1, d.values[i]) }
        let (vs, ds) = (valid.resized(mask.w, mask.h), value.resized(mask.w, mask.h))
        // 只在主体内部平滑, 背景的视差不会渗进来
        var weight = mask, sum = mask
        for i in 0..<mask.v.count {
            weight.v[i] = smooth(mask.v[i], 0.6, 0.95) * vs.v[i] + 1e-6
            sum.v[i] = weight.v[i] * (vs.v[i] > 0.01 ? ds.v[i] / vs.v[i] : 0)
        }
        let r = max(2, max(mask.w, mask.h) / 85)
        (weight, sum) = (weight.blurred(r).blurred(r), sum.blurred(r).blurred(r))
        var inside: [Float] = [], tall: [Float] = []
        for i in 0..<mask.v.count where mask.v[i] > 0.9 && weight.v[i] > 0.3 {
            inside.append(sum.v[i] / weight.v[i])
            tall.append(f.height.v[i])
        }
        guard inside.count > 200 else { return f }
        inside.sort()
        tall.sort()
        func at(_ a: [Float], _ q: Float) -> Float { a[Int(Float(a.count - 1) * q)] }
        let (lo, hi, top) = (at(inside, 0.04), at(inside, 0.96), at(tall, 0.96))
        guard hi - lo > 0.01 * hi, top > 0.005 else { return f } // 主体内几乎没有起伏, 不如充气结果
        var phi = f.height
        for i in 0..<phi.v.count {
            let t = min(1.15, max(0, (sum.v[i] / weight.v[i] - lo) / (hi - lo)))
            let trust = smooth(weight.v[i], 0.05, 0.3)
            let own = f.height.v[i], shape = top * (0.35 + 0.65 * t)
            let rim = own / (own * own + top * top * 0.09).squareRoot() * 1.044
            let z = own + (shape * min(1, rim) - own) * trust
            phi.v[i] = z * z
        }
        return Field(root: phi, aspect)
    }

    // MARK: 细节

    /// 布褶一类的小起伏: 亮度的带通, 暗处视为凹陷。幅度很小, 平坦区域的噪点被压掉。
    private static func detail(_ lum: Plane, _ mask: Plane, _ sky: Plane, _ aspect: Float) -> Field {
        let r = max(1, max(lum.w, lum.h) / 100)
        let (a, b) = (lum.blurred(1).blurred(1), lum.blurred(r).blurred(r))
        var z = a
        for i in 0..<z.v.count {
            let d = a.v[i] - b.v[i]
            let core = d * d / (d * d + 0.00015)
            z.v[i] = 0.0011 * d * core / (0.08 + abs(d)) * (0.2 + 0.8 * mask.v[i]) * (1 - min(1, sky.v[i]))
        }
        var f = Field(slope: z, aspect)
        for i in 0..<z.v.count {
            let s = 1 / (1 + (f.gx.v[i] * f.gx.v[i] + f.gy.v[i] * f.gy.v[i]) / 0.05).squareRoot() // 坡度上限约 0.22
            f.gx.v[i] *= s
            f.gy.v[i] *= s
        }
        return f
    }

    // MARK: 头部

    /// 头部坐标: 原点为双眼中点, x 沿双眼连线, y 朝下巴, 长度以正面瞳距为 1。
    private struct Head {
        struct Bump { var x, y, left, right, up, down, amount: Float }
        var origin, axis, down: SIMD2<Float>
        /// 瞳距, 相对画面高度
        var scale: Float
        /// 转头的正弦, 正值朝画面右侧
        var turn: Float
        var strength: Float
        var center, half, bottom: Float
        var bumps: [Bump] = []
        var nose: (top: SIMD2<Float>, tip: SIMD2<Float>, left: Float, right: Float) = (.zero, .zero, 0, 0)
        var skull: (x: Float, y: Float, rx: Float, ry: Float, rz: Float) = (0, 0, 1, 1, 1)

        init?(_ f: FaceGeometry, aspect: Float, pixel: Float) {
            func p(_ q: CGPoint) -> SIMD2<Float> { SIMD2(Float(q.x) * aspect, Float(q.y)) }
            let (a, b, m) = (p(f.leftEye), p(f.rightEye), p(f.mouth))
            let gap = simd_length(b - a)
            guard gap.isFinite, gap > 1e-4 else { return nil }
            // 与 RendererUniforms 相同: 由双眼连线定轴, 由嘴定正反
            var ex = (b - a) / gap
            origin = (a + b) * 0.5
            if simd_dot(m - origin, SIMD2(-ex.y, ex.x)) < 0 { ex = -ex }
            let (o, x, y) = (origin, ex, SIMD2(-ex.y, ex.x))
            (axis, down) = (x, y)
            func local(_ q: SIMD2<Float>) -> SIMD2<Float> { SIMD2(simd_dot(q - o, x), simd_dot(q - o, y)) }
            var mouth = local(m), n = local(p(f.nose)), chin = local(p(f.chin))
            guard mouth.y > gap * 0.2, n.y.isFinite, chin.y.isFinite, mouth.x.isFinite else { return nil }

            // 转头角度: 鼻子偏离中线, 且脸部轮廓偏向另一侧。系数按 Vision 自报的角度标定
            let jaw = f.jaw.map { local(p($0)) }.filter { $0.x.isFinite && $0.y.isFinite }
            let mid = mouth.x * n.y / mouth.y
            var s = (n.x - mid) / gap / 0.26
            var sides: (l: Float, r: Float)?
            if jaw.count >= 5, let l = jaw.map(\.x).min(), let r = jaw.map(\.x).max(), l < 0, r > 0, r - l > gap * 1.2 {
                sides = (l, r)
                s = 0.4 * s - 0.6 * (l + r) / 2 / gap / 0.85
            }
            // 小角度多为关键点抖动
            turn = min(0.92, max(-0.92, s * smooth(abs(s), 0.02, 0.1)))
            let c = max(0.4, (1 - turn * turn).squareRoot())
            scale = max(gap / max(0.6, c), mouth.y * 0.88)
            (mouth, n, chin) = (mouth / scale, n / scale, chin / scale)
            let long = min(2.6, max(mouth.y + 0.45, chin.y > mouth.y ? chin.y : mouth.y * 1.72))
            let v = min(1.35, max(0.75, long / 1.85)) // 脸长相对标准比例
            if let q = sides { (center, half) = ((q.l + q.r) / 2 / scale, (q.r - q.l) / 2 / scale) } else { (center, half) = (-0.8 * turn, 1.08) }
            (half, bottom) = (min(1.6, max(0.8, half)), long)

            // 太小的脸只有几个像素, 五官没有意义; 接近侧面 (约 50° 起) 关键点不可靠, 逐渐退回轮廓充气的头形
            strength = smooth(scale / pixel, 5, 16) * (1 - smooth(abs(turn), 0.76, 0.92))
            let e = c

            let eyes = [local(a), local(b)].map { $0 / scale }.sorted { $0.x < $1.x }
            let side = eyes.map { max(0.3, abs($0.x) * 2) } // 远侧因透视变窄
            func add(_ x: Float, _ y: Float, _ l: Float, _ r: Float, _ u: Float, _ d: Float, _ k: Float) {
                bumps.append(Bump(x: x, y: y, left: l, right: r, up: u, down: d, amount: k * e))
            }
            for i in 0...1 {
                let (q, t, out) = (eyes[i], side[i], i == 0 ? Float(-1) : 1)
                add(q.x - out * 0.04 * t, q.y - 0.02, 0.27 * t, 0.27 * t, 0.17, 0.19, -0.115)      // 眼窝
                add(q.x, q.y + 0.01, 0.17 * t, 0.17 * t, 0.10, 0.10, 0.055)                        // 眼球
                add(q.x + out * 0.03 * t, q.y - 0.36, 0.34 * t, 0.34 * t, 0.16, 0.13, 0.04)        // 眉弓
                add(q.x + out * 0.24 * t, q.y + 0.52 * v, 0.34 * t, 0.34 * t, 0.24, 0.34, 0.07)    // 颧骨
            }
            let tip = SIMD2(n.x + 0.36 * turn, n.y + 0.09)
            nose = (SIMD2(0.10 * turn, -0.12), tip, max(0.06, 0.17 * c + 0.16 * turn), max(0.06, 0.17 * c - 0.16 * turn))
            let wing = n.x + 0.05 * turn
            add(wing - 0.2 * c, tip.y + 0.03, 0.09, 0.11, 0.11, 0.07, 0.09)                        // 鼻翼
            add(wing + 0.2 * c, tip.y + 0.03, 0.11, 0.09, 0.11, 0.07, 0.09)
            let mw = min(0.6, max(0.25, Float(f.mouthSize.width) * aspect / scale / 2)), mh = min(0.18, max(0.08, Float(f.mouthSize.height) / scale / 2))
            add(mouth.x, mouth.y, mw * 1.05, mw * 1.05, 0.30, 0.34, 0.07)                          // 口周隆起
            add(mouth.x, mouth.y - mh * 0.65, mw * 0.62, mw * 0.62, 0.07, 0.06, 0.04)              // 上唇
            add(mouth.x, mouth.y + mh * 0.75, mw * 0.55, mw * 0.55, 0.07, 0.08, 0.05)              // 下唇
            let cx = mouth.x + (chin.x - mouth.x) * 0.6, room = long - mouth.y
            add(cx, mouth.y + max(mh + 0.12, room * 0.45), 0.3, 0.3, 0.09, 0.09, -0.025)           // 颏唇沟
            add(cx, mouth.y + max(mh + 0.25, room * 0.76), 0.32, 0.32, 0.17, 0.2, 0.09)            // 下巴

            let rx = ((1.2 * c) * (1.2 * c) + (1.45 * turn) * (1.45 * turn)).squareRoot()
            skull = (center * 0.85, 0.12 * v, max(rx, half * 1.22), 1.88 * v, 1.05)
        }

        /// 头形加五官, 单位为瞳距
        private func surface(_ x: Float, _ y: Float) -> Float {
            let (u, v) = ((x - skull.x) / skull.rx, (y - skull.y) / skull.ry)
            let q = 1 - u * u - v * v
            var z = skull.rz * (0.5 * (q + (q * q + 0.03).squareRoot())).squareRoot()
            for b in bumps {
                let (dx, dy) = ((x - b.x) / (x < b.x ? b.left : b.right), (y - b.y) / (y < b.y ? b.up : b.down))
                let r = dx * dx + dy * dy
                if r < 12 { z += b.amount * exp(-r) * (1 - r / 12) }
            }
            // 鼻梁由眉心向鼻尖渐高渐宽, 鼻尖以下迅速收回
            do {
                let len = max(0.2, nose.tip.y - nose.top.y), t = (y - nose.top.y) / len
                let tt = min(1, max(0, t))
                let line = nose.top.x + (nose.tip.x - nose.top.x) * tt
                let w = (x < line ? nose.left : nose.right) * (0.72 + 0.4 * tt * tt)
                let rise = t < 1 ? smooth(t, -0.35, 1.05) : 1
                let fall = t > 0.9 ? 1 - smooth(t, 0.9, 1.34) : 1
                let d = (x - line) / w
                z += noseGain * (0.05 + 0.27 * rise * rise) * rise * fall * exp(-d * d)
            }
            return z
        }
        private var noseGain: Float { max(0.4, (1 - turn * turn).squareRoot()) }

        /// 到脸部椭圆的归一化距离, 1 = 轮廓
        private func distance(_ x: Float, _ y: Float) -> Float {
            let u = abs(x - center) / (half * 1.02), v = y > 0 ? y / bottom : -y / 1.3
            return pow(pow(u, 2.3) + pow(v, 2.3), 1 / 2.3)
        }

        func apply(_ f: inout Field, _ keep: inout Plane, _ mask: Plane, _ aspect: Float) {
            let (w, h) = (f.height.w, f.height.h)
            let reach = scale * 5
            let (px, py) = (Float(w) / aspect, Float(h))
            let x0 = max(0, Int((origin.x - reach) * px)), x1 = min(w, Int((origin.x + reach) * px) + 2)
            let y0 = max(0, Int((origin.y - reach) * py)), y1 = min(h, Int((origin.y + reach) * py) + 2)
            guard x1 - x0 > 2, y1 - y0 > 2 else { return }
            let (rw, rh) = (x1 - x0, y1 - y0)
            var z = Plane(rw, rh), blend = z, guardBand = z
            z.edit { z in
                blend.edit { blend in
                    guardBand.edit { guardBand in
                        rows(rh) { j in
                            for i in 0..<rw {
                                let q = SIMD2((Float(i + x0) + 0.5) / px, (Float(j + y0) + 0.5) / py) - origin
                                let (x, y) = (simd_dot(q, axis) / scale, simd_dot(q, down) / scale)
                                let d = distance(x, y), k = j * rw + i
                                // 下颌处收得快一些, 下巴才会从脖子前面突出来
                                let under = smooth(y / bottom, 0.45, 0.95)
                                blend[k] = 1 - smooth(d, 0.72 + 0.14 * under, 1.2 - 0.06 * under)
                                guardBand[k] = 1 - smooth(d, 1.0, 1.35)
                                z[k] = d < 1.35 ? surface(x, y) * scale : 0 // 比混合范围略宽, 供求差分
                            }
                        }
                    }
                }
            }
            var (seen, area) = (Float(0), Float(0))
            for j in 0..<rh {
                for i in 0..<rw where blend.v[j * rw + i] > 0 {
                    seen += blend.v[j * rw + i] * mask.v[(j + y0) * w + i + x0]
                    area += blend.v[j * rw + i]
                }
            }
            guard area > 0 else { return }
            // 即使不做五官, 脸上也不要亮度细节, 免得眉毛和痣变成凸起
            for j in 0..<rh {
                for i in 0..<rw {
                    let g = (j + y0) * w + i + x0
                    keep.v[g] = min(keep.v[g], 1 - guardBand.v[j * rw + i])
                }
            }
            // 蒙版没有认出这个人 (海报、雕像、误检) 时不做五官
            let trust = strength * smooth(seen / area, 0.3, 0.7)
            guard trust > 0 else { return }
            func spot(_ i: Int, _ j: Int) -> SIMD2<Float> {
                let q = SIMD2((Float(i + x0) + 0.5) / px, (Float(j + y0) + 0.5) / py) - origin
                return SIMD2(simd_dot(q, axis), simd_dot(q, down)) / scale
            }
            /// 过渡带内 躯干 - 头形 的平均差: 上半圈与下巴一侧
            func gaps() -> (top: Float, chin: Float, head: Float, neck: Float) {
                var (a, an, c, cn, t, tn, k0) = (Float(0), Float(1e-6), Float(0), Float(1e-6), Float(0), Float(1e-6), Float(0))
                for j in 0..<rh {
                    for i in 0..<rw {
                        let k = j * rw + i, b = blend.v[k], g = (j + y0) * w + i + x0
                        guard b > 0 else { continue }
                        let low = smooth(spot(i, j).y / bottom, 0.5, 0.95), e = b * (1 - b) * mask.v[g], d = f.height.v[g] - z.v[k]
                        a += e * (1 - low) * d; an += e * (1 - low)
                        c += e * low * d; cn += e * low; k0 += e * low * f.height.v[g]
                        t += b * mask.v[g] * f.height.v[g]; tn += b * mask.v[g]
                    }
                }
                return (a / an, c / cn, t / tn, k0 / cn)
            }
            // 充气得到的脖子和胸口比头高, 下巴会陷进去: 头部连同头发前抬, 脖子后收, 各承担一半。
            // 两者都是对高度乘系数, 轮廓处仍为 0
            let before = gaps()
            let need = (before.chin + 0.3 * scale - before.top) * 0.5
            if need > 0, before.head > 1e-4 {
                let up = min(0.5, need / before.head) * trust, cut = min(0.45, need / max(1e-4, before.neck)) * trust
                func factor(_ i: Int, _ j: Int) -> Float {
                    let p = spot(i, j), x = p.x - center * 0.7
                    let head = (1 - smooth(p.y / bottom, 0.4, 1.2)) * (1 - smooth(simd_length(SIMD2(x / 2.6, min(0, p.y) / 3.1)), 0.35, 1))
                    let t = (p.y - bottom - 0.25) / (p.y < bottom + 0.25 ? 0.5 : 1.05)
                    let neck = exp(-t * t) * (1 - smooth(abs(x) / 2.6, 0.2, 1))
                    return 1 + up * head - cut * neck
                }
                f.height.edit { fz in
                    f.gx.edit { gx in
                        f.gy.edit { gy in
                            rows(rh) { j in
                                for i in 0..<rw {
                                    let g = (j + y0) * w + i + x0, m = factor(i, j), v = fz[g]
                                    guard v > 0, m != 1 else { continue }
                                    gx[g] = gx[g] * m + v * (factor(i + 1, j) - factor(i - 1, j)) * 0.5 * px
                                    gy[g] = gy[g] * m + v * (factor(i, j + 1) - factor(i, j - 1)) * 0.5 * py
                                    fz[g] = v * m
                                }
                            }
                        }
                    }
                }
            }
            // 再用一个平面 (抬升量加轻微倾斜) 让头形贴合过渡带, 接缝处不留台阶
            var (m, rhs) = (simd_float3x3(diagonal: SIMD3(1e-6, 1e-6, 1e-6)), SIMD3<Float>.zero)
            var total: Float = 0
            for j in 0..<rh {
                for i in 0..<rw {
                    let k = j * rw + i, b = blend.v[k], g = (j + y0) * w + i + x0
                    let e = b * (1 - b) * mask.v[g]
                    guard e > 0 else { continue }
                    let p = spot(i, j), low = smooth(p.y / bottom, 0.5, 0.95)
                    let v = SIMD3(1, p.x, p.y), d = f.height.v[g] - z.v[k] + 0.15 * scale * low
                    m += simd_float3x3(v * e, v * (e * v.y), v * (e * v.z))
                    rhs += v * (e * d)
                    total += e
                }
            }
            guard total > 0 else { return }
            m[1][1] += total * 0.5 // 倾斜要付代价, 平移不用
            m[2][2] += total * 0.5
            var fit = m.inverse * rhs
            if !(fit.x.isFinite && fit.y.isFinite && fit.z.isFinite) { fit = SIMD3(before.top, 0, 0) }
            fit.y = min(0.2, max(-0.2, fit.y / scale)) * scale
            fit.z = min(0.2, max(-0.2, fit.z / scale)) * scale
            for j in 0..<rh {
                for i in 0..<rw {
                    let p = spot(i, j)
                    z.v[j * rw + i] += fit.x + fit.y * p.x + fit.z * p.y
                }
            }
            let old = f.height
            func height(_ i: Int, _ j: Int) -> Float { z.v[j * rw + i] }
            for j in 0..<rh {
                for i in 0..<rw {
                    let k = j * rw + i, g = (j + y0) * w + i + x0
                    let b = blend.v[k] * trust
                    guard b > 0 else { continue }
                    let (l, r, u, d) = (max(0, i - 1), min(rw - 1, i + 1), max(0, j - 1), min(rh - 1, j + 1))
                    // 乘积求导: 混合权重的变化也计入坡度
                    func slope(_ a: Float, _ b: Float, _ n: Int, _ per: Float) -> Float { (b - a) / Float(max(1, n)) * per }
                    let zx = slope(height(l, j), height(r, j), r - l, px)
                    let zy = slope(height(i, u), height(i, d), d - u, py)
                    let bx = slope(blend.v[j * rw + l], blend.v[j * rw + r], r - l, px) * trust
                    let by = slope(blend.v[u * rw + i], blend.v[d * rw + i], d - u, py) * trust
                    let step = height(i, j) - old.v[g]
                    f.gx.v[g] += (zx - f.gx.v[g]) * b + step * bx
                    f.gy.v[g] += (zy - f.gy.v[g]) * b + step * by
                    f.height.v[g] = old.v[g] + step * b
                }
            }
        }
    }

    // MARK: 数组工具

    static func smooth(_ x: Float, _ a: Float, _ b: Float) -> Float {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    /// 按行并行
    private static func rows(_ n: Int, _ body: (Int) -> Void) {
        let step = 16
        if n <= 64 { for y in 0..<n { body(y) } } else {
            DispatchQueue.concurrentPerform(iterations: (n + step - 1) / step) { c in
                for y in (c * step)..<min(n, (c + 1) * step) { body(y) }
            }
        }
    }

    private static func zip(_ a: Plane, _ b: Plane, _ op: (Float, Float) -> Float) -> Plane {
        var o = a
        for i in 0..<o.v.count { o.v[i] = op(a.v[i], b.v[i]) }
        return o
    }

    private struct Plane {
        var w, h: Int
        var v: [Float]
        init(_ w: Int, _ h: Int, _ fill: Float = 0) { (self.w, self.h, v) = (w, h, [Float](repeating: fill, count: w * h)) }
        init(_ w: Int, _ h: Int, _ v: [Float]) { (self.w, self.h, self.v) = (w, h, v) }

        mutating func edit(_ body: (UnsafeMutablePointer<Float>) -> Void) {
            v.withUnsafeMutableBufferPointer { p in if let b = p.baseAddress { body(b) } }
        }

        /// 每个目标像素取哪几个源像素: 缩小按面积平均, 放大按双线性。左右完全对称
        private static func taps(_ n: Int, _ m: Int) -> (start: [Int], count: Int, weight: [Float]) {
            let k = Double(n) / Double(m), reach = max(1, k)
            let count = Int(reach.rounded(.up)) * 2 + 1
            var start = [Int](repeating: 0, count: m), weight = [Float](repeating: 0, count: m * count)
            for i in 0..<m {
                let c = (Double(i) + 0.5) * k - 0.5
                let s = Int((c - Double(count / 2)).rounded())
                var sum = 0.0
                var t = [Double](repeating: 0, count: count)
                for j in 0..<count {
                    t[j] = max(0, reach - abs(Double(s + j) - c))
                    sum += t[j]
                }
                start[i] = s
                for j in 0..<count { weight[i * count + j] = Float(t[j] / sum) }
            }
            return (start, count, weight)
        }

        func resized(_ nw: Int, _ nh: Int) -> Plane {
            if nw == w, nh == h { return self }
            let (tx, ty) = (Self.taps(w, nw), Self.taps(h, nh))
            var mid = Plane(nw, h), out = Plane(nw, nh)
            mid.edit { o in
                rows(h) { y in
                    v.withUnsafeBufferPointer { p in
                        for x in 0..<nw {
                            var s: Float = 0
                            for j in 0..<tx.count {
                                let q = tx.weight[x * tx.count + j]
                                if q != 0 { s += q * p[y * w + min(w - 1, max(0, tx.start[x] + j))] }
                            }
                            o[y * nw + x] = s
                        }
                    }
                }
            }
            out.edit { o in
                rows(nh) { y in
                    mid.v.withUnsafeBufferPointer { p in
                        for j in 0..<ty.count {
                            let q = ty.weight[y * ty.count + j], r = min(h - 1, max(0, ty.start[y] + j)) * nw
                            if q != 0 { for x in 0..<nw { o[y * nw + x] += q * p[r + x] } }
                        }
                    }
                }
            }
            return out
        }

        /// 盒式模糊, 边缘按最外像素延伸
        func blurred(_ r: Int) -> Plane {
            var mid = self, out = self
            let k = 1 / Float(2 * r + 1)
            mid.edit { o in
                rows(h) { y in
                    v.withUnsafeBufferPointer { p in
                        let b = y * w
                        var s: Double = 0
                        for x in -r...r { s += Double(p[b + min(w - 1, max(0, x))]) }
                        for x in 0..<w {
                            o[b + x] = Float(s) * k
                            s += Double(p[b + min(w - 1, x + r + 1)]) - Double(p[b + max(0, x - r)])
                        }
                    }
                }
            }
            out.edit { o in
                rows(h) { y in
                    mid.v.withUnsafeBufferPointer { p in
                        let b = y * w
                        for x in 0..<w { o[b + x] = 0 }
                        for j in (y - r)...(y + r) {
                            let q = min(h - 1, max(0, j)) * w
                            for x in 0..<w { o[b + x] += p[q + x] * k }
                        }
                    }
                }
            }
            return out
        }
    }

    /// 高度及其坡度 (同为画面高度单位, 坡度无量纲)
    private struct Field {
        var height, gx, gy: Plane
        init(_ w: Int, _ h: Int) { (height, gx, gy) = (Plane(w, h), Plane(w, h), Plane(w, h)) }
        init(height: Plane, gx: Plane, gy: Plane) { (self.height, self.gx, self.gy) = (height, gx, gy) }
        init(slope z: Plane, _ aspect: Float) {
            self.init(z.w, z.h)
            height = z
            let (px, py) = (Float(z.w) / aspect, Float(z.h))
            for y in 0..<z.h {
                let (u, d) = (max(0, y - 1), min(z.h - 1, y + 1))
                for x in 0..<z.w {
                    let (l, r) = (max(0, x - 1), min(z.w - 1, x + 1))
                    gx.v[y * z.w + x] = (z.v[y * z.w + r] - z.v[y * z.w + l]) / Float(max(1, r - l)) * px
                    gy.v[y * z.w + x] = (z.v[d * z.w + x] - z.v[u * z.w + x]) / Float(max(1, d - u)) * py
                }
            }
        }
        /// 高度 = √φ。坡度由 ∇φ / 2√φ 得到, 避免在轮廓处对开方直接求差
        init(root phi: Plane, _ aspect: Float) {
            self.init(slope: phi, aspect)
            for i in 0..<phi.v.count {
                let z = max(0, phi.v[i]).squareRoot(), k = 0.5 / max(z, 0.004)
                var (x, y) = (gx.v[i] * k, gy.v[i] * k)
                let s = 1 / (1 + (x * x + y * y) / 16).squareRoot()
                (x, y) = (x * s, y * s)
                (height.v[i], gx.v[i], gy.v[i]) = (z, x, y)
            }
        }
    }
}

extension RawDecoder {
    private static let reliefGate = Gate(1)

    /// 推算一次后随解码结果缓存。失败时按平面打光, 不影响出图
    func prepareRelief(_ s: RenderSource, id: Int64) async {
        if s.relief != nil { return }
        await prepareRetouch(s, id: id)
        try? await Self.reliefGate.run {
            guard s.relief == nil, s.masks != nil else { return }
            let url = try await Catalog.shared.detail(id)?.url
            s.relief = try await ReliefBuilder.make(s, url: url)
        }
    }
}
