import CDFCore
import Foundation

/// Rust 自动分析的封装: 影调、诊断、胶片推荐、自动美颜、追色。
enum AutoAdjust {
    struct FilmPick: Decodable, Hashable, Identifiable, Sendable {
        let film: String
        let paper: String?
        let filmEV: Float
        let score: Float
        let reason: String
        var id: String { film }
        enum CodingKeys: String, CodingKey { case film, paper, filmEV = "film_ev", score, reason }
    }
    struct Report: @unchecked Sendable {
        /// 可直接 Edit.merge
        var tone: [String: Any]
        var notes: [String]
        var clipHigh: Float
        var clipLow: Float
        var range: Float
        var films: [FilmPick]
        var beauty: Edit.Beauty?
    }

    static func analyze(_ s: RenderSource, id: Int64) async throws -> Report {
        let d = try await Catalog.shared.detail(id)
        let rects = s.faces.isEmpty ? (d?.faces.map(\.rect) ?? []) : s.faces.map(\.rect)
        let context: [String: Any] = [
            "raw": s.isRaw, "tags": d?.tags ?? [], "iso": d?.iso ?? 0,
            "faces": rects.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] },
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: context), as: UTF8.self)
        let a = try await Renderer.shared.analysisPixels(s, longEdge: 512)
        let data = try string(df_analyze(a.pixels, UInt32(a.width), UInt32(a.height), json))

        struct Raw: Decodable {
            struct D: Decodable { let clip_high, clip_low, range: Float; let notes: [String] }
            struct B: Decodable { let smooth, even, whiten, slim, eyes, eye_bright, teeth, dark_circles: Float }
            let diagnosis: D; let films: [FilmPick]; let beauty: B?
        }
        let r = try JSONDecoder().decode(Raw.self, from: data)
        let tone = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["tone"] as? [String: Any] ?? [:]
        let beauty = r.beauty.map { b in
            var o = Edit.Beauty()
            (o.smooth, o.even, o.whiten, o.slim, o.eyes) = (b.smooth, b.even, b.whiten, b.slim, b.eyes)
            (o.eyeBright, o.teeth, o.darkCircles) = (b.eye_bright, b.teeth, b.dark_circles)
            return o
        }
        return Report(tone: tone, notes: r.diagnosis.notes, clipHigh: r.diagnosis.clip_high, clipLow: r.diagnosis.clip_low, range: r.diagnosis.range, films: r.films, beauty: beauty)
    }

    /// 追色: 返回可 merge 进 Edit 的部分字段。
    static func match(_ s: RenderSource, to reference: RenderSource) async throws -> [String: Any] {
        let a = try await Renderer.shared.analysisPixels(s, longEdge: 384)
        let b = try await Renderer.shared.analysisPixels(reference, longEdge: 384)
        struct M: Decodable { let exposure, contrast, temp, tint, saturation: Float; let shadow_tint, highlight_tint: [Float] }
        let m = try JSONDecoder().decode(M.self, from: string(df_match(a.pixels, UInt32(a.width), UInt32(a.height), b.pixels, UInt32(b.width), UInt32(b.height))))
        // OkLab 偏移 → 色相/强度滑块; gradeUnit 是强度 100 时的色度偏移, 与 Develop.metal 一致
        func grade(_ t: [Float]) -> [String: Any] {
            guard t.count == 2 else { return [:] }
            let hue = atan2(t[1], t[0]) * 180 / .pi
            return ["hue": Double(hue < 0 ? hue + 360 : hue), "amount": Double(min(100, hypot(t[0], t[1]) / gradeUnit * 100))]
        }
        return ["exposure": Double(m.exposure), "contrast": Double(m.contrast), "temp": Double(m.temp), "tint": Double(m.tint), "saturation": Double(m.saturation),
                "gradeShadows": grade(m.shadow_tint), "gradeHighlights": grade(m.highlight_tint)]
    }
    static let gradeUnit: Float = 0.1

    private static func string(_ p: UnsafeMutablePointer<CChar>?) throws -> Data {
        guard let p else { throw CatalogError(message: "画面分析失败") }
        defer { df_string_free(p) }
        return Data(bytes: p, count: strlen(p))
    }
}


/// 自动美颜的分寸, 由用户选定后一直沿用 (批量处理同样适用)。
enum BeautyLevel: String, CaseIterable, Identifiable {
    case light = "轻", natural = "自然", polished = "精修"
    static let key = "beautyLevel"
    var id: String { rawValue }
    static var current: BeautyLevel { UserDefaults.standard.string(forKey: key).flatMap(BeautyLevel.init) ?? .natural }
    var skin: Float { switch self { case .light: 0.6; case .natural: 1; case .polished: 1.5 } }
    /// 脸型比皮肤更容易失真, 「轻」完全不动脸型
    var shape: Float { switch self { case .light: 0; case .natural: 1; case .polished: 1.4 } }
}

extension Edit.Beauty {
    func scaled(_ level: BeautyLevel) -> Edit.Beauty {
        var b = self
        for k in [\Edit.Beauty.smooth, \.even, \.whiten, \.eyeBright, \.teeth, \.darkCircles] { b[keyPath: k] = min(100, (b[keyPath: k] * level.skin).rounded()) }
        for k in [\Edit.Beauty.slim, \.eyes] { b[keyPath: k] = min(100, (b[keyPath: k] * level.shape).rounded()) }
        return b
    }
}
