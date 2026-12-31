import simd

/// 按厂商数据表标定的锐度与颗粒。来源、读图误差与推算方法见 docs/FILM_ENGINE.md「与真实胶片比」。
///
/// 锐度: 乳剂内散射用两个高斯表示, 逐层拟合到公布的 MTF 曲线 (已计入光晕与偶联剂的边缘增强)。
/// 颗粒: 乘在 spektrafilm 的颗粒上, 使 48 µm 圆孔的 RMS 颗粒度接近公布值; 只公布 Print Grain Index 的按它推算。
struct FilmCalibration {
    /// 宽高斯的能量占比, R/G/B
    let tail: SIMD3<Float>
    /// 两个高斯的 σ (µm)
    let core, wide: SIMD3<Float>
    let grain: SIMD3<Float>

    static func of(_ film: String) -> FilmCalibration { table[film] ?? table["kodak_portra_400"]! }

    // 注释为颗粒依据。rms: 单一数值; rms 曲线: 逐层读图; PGI: 由 Print Grain Index 推算, Portra 400 为基准
    // Gold 200 与 UltraMax 400 没有公布 MTF, 取柯达其余四款照相负片的平均; Portra 800 增感没有单独数据, 锐度以未增感的曲线为准, 颗粒系数相同
    static let table: [String: FilmCalibration] = [
        "fujifilm_c200": .init(tail: [0.45, 0.56, 0.59], core: [2.7, 2.9, 2.9], wide: [11.7, 17.3, 18.5], grain: [0.69, 0.69, 0.69]), // rms
        "fujifilm_pro_400h": .init(tail: [0.47, 0.54, 0.56], core: [2.7, 2.8, 2.9], wide: [12.9, 16.3, 16.9], grain: [1.09, 1.09, 1.09]), // rms
        "fujifilm_provia_100f": .init(tail: [0.37, 0.37, 0.41], core: [4.6, 4.6, 4.1], wide: [14.0, 14.4, 9.6], grain: [0.99, 0.99, 0.99]), // rms
        "fujifilm_velvia_100": .init(tail: [0.57, 0.57, 0.54], core: [2.4, 2.4, 2.3], wide: [11.4, 11.5, 10.2], grain: [0.97, 0.97, 0.97]), // rms
        "fujifilm_xtra_400": .init(tail: [0.46, 0.59, 0.62], core: [2.7, 2.9, 2.9], wide: [12.4, 18.5, 19.7], grain: [0.62, 0.62, 0.62]), // rms
        "kodak_ektachrome_100": .init(tail: [0.69, 0.58, 0.52], core: [3.2, 2.7, 2.2], wide: [11.5, 10.8, 9.2], grain: [0.88, 0.88, 0.88]), // rms
        "kodak_ektar_100": .init(tail: [0.73, 0.54, 0.66], core: [2.9, 3.2, 2.2], wide: [9.5, 17.4, 12.7], grain: [0.55, 0.55, 0.55]), // PGI
        "kodak_gold_200": .init(tail: [0.66, 0.49, 0.56], core: [3.0, 2.8, 2.4], wide: [9.7, 14.4, 14.4], grain: [1.36, 1.36, 1.36]), // PGI
        "kodak_kodachrome_64": .init(tail: [0.72, 0.67, 0.77], core: [3.1, 3.3, 2.8], wide: [7.1, 7.9, 6.6], grain: [1.15, 1.15, 1.15]), // rms
        "kodak_portra_160": .init(tail: [0.68, 0.46, 0.57], core: [3.0, 2.7, 2.6], wide: [10.4, 15.3, 16.5], grain: [0.92, 0.92, 0.92]), // PGI
        "kodak_portra_400": .init(tail: [0.59, 0.48, 0.54], core: [3.0, 2.7, 2.3], wide: [10.6, 15.0, 12.8], grain: [1.00, 1.00, 1.00]), // PGI
        "kodak_portra_800": .init(tail: [0.64, 0.54, 0.48], core: [3.2, 2.7, 2.4], wide: [11.7, 11.2, 17.5], grain: [1.40, 1.40, 1.40]), // PGI
        "kodak_portra_800_push1": .init(tail: [0.66, 0.57, 0.57], core: [3.3, 2.9, 2.5], wide: [13.3, 15.2, 20.6], grain: [1.40, 1.40, 1.40]), // PGI
        "kodak_portra_800_push2": .init(tail: [0.67, 0.62, 0.65], core: [3.4, 3.0, 2.5], wide: [15.0, 19.3, 22.9], grain: [1.40, 1.40, 1.40]), // PGI
        "kodak_ultramax_400": .init(tail: [0.65, 0.48, 0.55], core: [2.9, 2.8, 2.4], wide: [9.4, 13.6, 13.8], grain: [1.39, 1.39, 1.39]), // PGI
        "kodak_verita_200d": .init(tail: [0.61, 0.48, 0.59], core: [3.9, 3.4, 3.2], wide: [11.4, 15.9, 15.2], grain: [1.11, 1.15, 1.46]), // rms 曲线
        "kodak_vision3_200t": .init(tail: [0.66, 0.53, 0.38], core: [2.7, 2.5, 2.8], wide: [9.1, 11.1, 17.9], grain: [0.80, 1.18, 1.37]), // rms 曲线
        "kodak_vision3_250d": .init(tail: [0.64, 0.54, 0.47], core: [3.0, 2.5, 2.6], wide: [11.2, 14.8, 17.7], grain: [0.76, 0.95, 1.01]), // rms 曲线
        "kodak_vision3_500t": .init(tail: [0.62, 0.49, 0.47], core: [3.1, 3.0, 2.7], wide: [11.2, 14.1, 15.0], grain: [0.79, 1.26, 1.59]), // rms 曲线
        "kodak_vision3_50d": .init(tail: [0.57, 0.57, 0.60], core: [3.7, 3.1, 3.3], wide: [11.1, 14.0, 16.9], grain: [0.65, 0.82, 0.79]), // rms 曲线
    ]

    /// 着色器用的单边权重表: weights[i] 是距中心 i 个像素的权重, 已归一化。
    static let maxRadius = 48
    func weights(_ sigma: SIMD3<Float>, micronsPerPixel um: Float, radius: Int) -> [SIMD4<Float>] {
        var w = [SIMD4<Float>](repeating: .zero, count: Self.maxRadius + 1)
        for c in 0..<3 {
            let s = Self.sampledSigma(max(sigma[c] / um, 1e-3), micronsPerPixel: um)
            var sum: Float = 0
            for i in 0...radius {
                w[i][c] = exp(-Float(i * i) / (2 * s * s))
                sum += w[i][c] * (i == 0 ? 1 : 2)
            }
            for i in 0...radius { w[i][c] /= sum }
        }
        return w
    }
    /// σ 不到一个像素时, 逐像素取样的高斯比真实的高斯模糊得少。
    /// 换成在 40 线对/毫米处 (不超过 0.35 周/像素) 传递率正确的 σ; 权重始终非负, 高光旁不会出现黑边。
    static func sampledSigma(_ s: Float, micronsPerPixel um: Float) -> Float {
        guard s < 1.2 else { return s }
        let f = min(0.04 * um, 0.35)
        let want = exp(-2 * (Float.pi * s * f) * (Float.pi * s * f))
        func response(_ s: Float) -> Float {
            var sum: Float = 1, v: Float = 1
            for i in 1...8 {
                let w = 2 * exp(-Float(i * i) / (2 * s * s))
                sum += w
                v += w * cos(2 * .pi * f * Float(i))
            }
            return v / sum
        }
        var (lo, hi) = (Float(0.05), Float(2))
        for _ in 0..<24 {
            let m = (lo + hi) / 2
            if response(m) > want { lo = m } else { hi = m }
        }
        return (lo + hi) / 2
    }
    func radius(micronsPerPixel um: Float) -> Int {
        min(Self.maxRadius, max(2, Int((max(core.max(), wide.max()) / um * 3).rounded(.up))))
    }
}
