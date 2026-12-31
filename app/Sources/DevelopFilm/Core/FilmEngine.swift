import CDFCore
import Foundation
import Metal

struct FilmProfile: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let positive: Bool
    let paper: Bool
    let usage: String
    let antihalation: String
    let targetPrint: String?
    let reference: String
    let viewing: String
    /// 可推冲 / 减冲的档数 [下限, 上限]; 没有或 [0, 0] 表示不提供
    let pushLimits: [Float]?
    let pushNote: String?

    var pushRange: ClosedRange<Float> {
        guard let r = pushLimits, r.count == 2, r[0] <= r[1] else { return 0...0 }
        return r[0]...r[1]
    }
    func clampedPush(_ v: Float) -> Float { min(max(v, pushRange.lowerBound), pushRange.upperBound) }

    private enum CodingKeys: String, CodingKey {
        case id, name, positive, paper, antihalation, reference, viewing
        case usage = "use"
        case targetPrint = "target_print"
        case pushLimits = "push_range"
        case pushNote = "push_note"
    }
}

/// 扫描仪。序号即 DFFilmParams.scanner
struct FilmScanner: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let note: String
}

/// Rust 核心内置的胶片、相纸与扫描仪目录。
enum FilmCatalog {
    static let all: [FilmProfile] = decode(df_film_profiles())
    static let scanners: [FilmScanner] = decode(df_film_scanners())
    private static func decode<T: Decodable>(_ raw: UnsafeMutablePointer<CChar>?) -> [T] {
        guard let raw else { return [] }
        defer { df_string_free(raw) }
        do {
            return try JSONDecoder().decode([T].self, from: Data(String(cString: raw).utf8))
        } catch {
            assertionFailure("胶片目录解析失败: \(error)")
            return []
        }
    }
    static let films = all.filter { !$0.paper }
    static let papers = all.filter(\.paper)
    private static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    static func profile(_ id: String) -> FilmProfile? { byID[id] }
    static func name(_ id: String) -> String { byID[id]?.name ?? id }
    /// 不认识的扫描仪用第一种
    static func scannerIndex(_ id: String) -> Int { scanners.firstIndex { $0.id == id } ?? 0 }
}

/// 一组胶片 + 相纸参数对应的 GPU 查找表。光谱积分全部由 Rust 预先算好。
final class FilmTables {
    struct Key: Hashable {
        var film: String
        var paper: String?
        var magenta, yellow, contrast, couplers, push: Float
        var output: Edit.FilmLook.Output
        var scanner: Int

        init(_ look: Edit.FilmLook) {
            film = look.film
            let profile = FilmCatalog.profile(look.film)
            output = look.output
            scanner = look.output == .scan ? FilmCatalog.scannerIndex(look.scanner) : 0
            push = profile?.clampedPush(look.push) ?? 0
            // 不起作用的参数归一以命中缓存
            if profile?.positive == true || look.output == .lightbox {
                // 直接看胶片, 没有印相或反相这一步
                (paper, magenta, yellow, contrast) = (nil, 0, 0, 1)
            } else {
                paper = look.output == .print ? look.paper ?? profile?.targetPrint : nil
                (magenta, yellow, contrast) = (look.magenta, look.yellow, look.contrast)
            }
            couplers = look.couplers
        }
    }

    let handle: OpaquePointer
    let exposureMap, curves, lut1, lut2: MTLTexture
    let sigmaHalation: Float
    private let sigmaScan: SIMD2<Float>
    private let base: DFFilmUniforms

    init(_ key: Key, device: MTLDevice) throws {
        let params = DFFilmParams(m_shift: key.magenta, y_shift: key.yellow, paper_gamma: key.contrast, couplers: key.couplers,
                                  push: key.push, output: UInt32(key.output.rawValue), scanner: UInt32(key.scanner))
        guard let h = df_film_build(key.film, key.paper, params) else { throw RendererError.film(key.film) }
        handle = h
        let v = df_film_view(h)

        func vec(_ t: (Float, Float, Float)) -> SIMD3<Float> { SIMD3(t.0, t.1, t.2) }
        func matrix(_ t: (Float, Float, Float, Float, Float, Float, Float, Float, Float)) -> simd_float3x3 {
            simd_float3x3(rows: [SIMD3(t.0, t.1, t.2), SIMD3(t.3, t.4, t.5), SIMD3(t.6, t.7, t.8)])
        }
        var u = DFFilmUniforms()
        u.rgbToXYZ = matrix(v.rgb_to_xyz)
        u.xyzToRGB = matrix(v.xyz_to_rgb)
        // Rust 按 [施主][受主] 存放, 着色器要 受主 = M · 施主
        u.couplers = matrix(v.couplers).transpose
        u.densityMax = vec(v.density_max)
        u.paperMax = vec(v.paper_max)
        u.halation = vec(v.halation)
        u.logE = SIMD2(v.log_e.0, v.log_e.1)
        u.paperLogE = SIMD2(v.paper_log_e.0, v.paper_log_e.1)
        u.positive = v.positive
        u.hasPaper = v.has_paper
        u.tailWeight = 0.06
        base = u
        sigmaHalation = v.halation_sigma_um
        sigmaScan = SIMD2(v.scan_sigma_um.0, v.scan_sigma_um.1)

        do {
            let paper = v.has_paper != 0
            exposureMap = try makeTable(device, v.exposure_map, 192, 192)
            var rows = [Float]()
            for p in [v.film_curve, v.film_curve0, v.grain, paper ? v.paper_curve : v.film_curve] {
                rows += UnsafeBufferPointer(start: p, count: 256 * 4)
            }
            curves = try rows.withUnsafeBufferPointer { try makeTable(device, $0.baseAddress, 256, 4) }
            lut1 = try makeTable(device, paper ? v.lut1 : v.lut2, 33, 33, 33)
            lut2 = try makeTable(device, v.lut2, 33, 33, 33)
        } catch {
            df_film_free(h)
            throw error
        }
    }

    deinit { df_film_free(handle) }

    /// 扫描仪光学模糊的 σ (底片上的 µm), 不扫描时为 0
    func scanSigma(format: Float) -> Float { format == 36 ? sigmaScan[0] : sigmaScan[1] }

    /// micronsPerPixel: 当前输出像素对应的底片尺寸, 光晕与颗粒都按物理尺度计算。
    func uniforms(_ look: Edit.FilmLook, micronsPerPixel: Float) -> DFFilmUniforms {
        var u = base
        u.exposure = exp2(look.filmEV)
        u.printOffset = df_film_print_offset(handle, look.filmEV) + look.printEV * log10(2)
        u.halation = base.halation * look.halation
        // 乳剂内散射: 指数拖尾的能量占比取自 spektrafilm, 随光晕滑块一起归零
        // 只用于旧标定; 新标定见 FilmCalibration
        u.scatter = SIMD3(0.78, 0.65, 0.67) * 0.5 * min(look.halation, 1)
        if look.emulsion >= 2 {
            let k = FilmCalibration.of(look.film)
            (u.scatter, u.grainScale) = (k.tail, k.grain)
        } else {
            u.grainScale = .one
        }
        u.grain = look.grain / max(micronsPerPixel, 0.5)
        u.amount = min(max(look.amount / 100, 0), 1)
        return u
    }
}

/// RGBA float 表 → 可线性过滤的 rgba16Float 纹理。(32 位浮点过滤并非所有 Apple GPU 都支持)
func makeTable(_ device: MTLDevice, _ p: UnsafePointer<Float>?, _ w: Int, _ h: Int, _ d: Int = 1) throws -> MTLTexture {
    guard let p else { throw RendererError.resource("胶片表") }
    let desc = MTLTextureDescriptor()
    desc.textureType = d > 1 ? .type3D : .type2D
    desc.pixelFormat = .rgba16Float
    (desc.width, desc.height, desc.depth) = (w, h, d)
    desc.usage = .shaderRead
    desc.storageMode = .shared
    guard let t = device.makeTexture(descriptor: desc) else { throw RendererError.resource("胶片表") }
    let half = UnsafeBufferPointer(start: p, count: w * h * d * 4).map { Float16($0) }
    half.withUnsafeBytes {
        t.replace(region: MTLRegionMake3D(0, 0, 0, w, h, d), mipmapLevel: 0, slice: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8, bytesPerImage: d > 1 ? w * h * 8 : 0)
    }
    return t
}