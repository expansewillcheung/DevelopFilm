import CDFCore
import CoreImage
import Foundation
import Metal
import Vision

/// 人像修饰与局部调整所需的几何与蒙版。
extension RawDecoder {
    /// landmarks: 五官点位的来源版本。旧缓存没有这一项, 解码失败即重新计算 (曾存下全部重合在一点的五官)
    private struct Saved: Codable { var width: Int; var height: Int; var faces: [FaceGeometry]; var landmarks: Int; var more: Bool? }
    private static let retouchGate = Gate(1)

    func prepareRetouch(_ s: RenderSource, id: Int64) async {
        if s.masks != nil { return }
        try? await Self.retouchGate.run {
            if s.masks != nil { return }
            guard let d = try await Catalog.shared.detail(id) else { return }
            let limit = Int(DF_MAX_FACES)
            // 键含文件大小与修改时间, 原文件被替换后不会用到旧蒙版
            let m = (try? FileManager.default.attributesOfItem(atPath: d.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let base = Catalog.cacheDirectory.appending(path: "retouch/\(id & 255)/\(id)-\(d.size)-\(Int(m))-\(s.isRaw ? 1 : 0)")
            let (meta, blob) = (base.appendingPathExtension("json"), base.appendingPathExtension("mask"))
            if let j = try? Data(contentsOf: meta), let v = try? JSONDecoder().decode(Saved.self, from: j), v.more != nil || v.faces.count < limit, // 旧缓存没记是否还有更多的脸
               let z = try? Data(contentsOf: blob), let px = try? (z as NSData).decompressed(using: .lzfse) as Data, px.count == v.width * v.height * 4,
               let t = Self.maskTexture(px, v.width, v.height) {
                s.faces = v.faces
                s.hasMoreFaces = v.more ?? false
                s.masks = t
                return
            }
            let image = try await ImageSupport.visionImage(s, longEdge: 1600)
            let handler = ImageRequestHandler(image)
            let faces = await FaceAnalyzer.analyze(image, handler: handler, limit: limit).map(\.geometry)
            var more = false
            if faces.count == limit { more = await FaceAnalyzer.analyze(image, handler: handler).count > limit }
            let (w, h) = (image.width * 1024 / max(image.width, image.height), image.height * 1024 / max(image.width, image.height))
            let px = await Self.masks(image, handler, d.url, max(1, w), max(1, h))
            guard let t = Self.maskTexture(px, max(1, w), max(1, h)) else { return }
            s.faces = faces
            s.hasMoreFaces = more
            s.masks = t
            try? FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let z = try? (px as NSData).compressed(using: .lzfse) as Data, (try? z.write(to: blob, options: .atomic)) != nil {
                try? JSONEncoder().encode(Saved(width: max(1, w), height: max(1, h), faces: faces, landmarks: 3, more: more)).write(to: meta, options: .atomic)
            }
        }
    }

    private static func maskTexture(_ px: Data, _ w: Int, _ h: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .shared
        guard let t = Renderer.shared.device.makeTexture(descriptor: d) else { return nil }
        px.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
        return t
    }

    /// R 人物, G 主体, B 皮肤 (仅文件内嵌时有), A 天空
    private static func masks(_ image: CGImage, _ handler: ImageRequestHandler, _ url: URL, _ w: Int, _ h: Int) async -> Data {
        let seg = GeneratePersonSegmentationRequest()
        seg.qualityLevel = .accurate
        let raw: [CIImageOption: Any] = [.colorSpace: NSNull()]
        let person = (try? await handler.perform(seg).cgImage).map { gray(CIImage(cgImage: $0, options: raw), w, h) }
        var subject: [UInt8]?
        let found: InstanceMaskObservation? = try? await handler.perform(GenerateForegroundInstanceMaskRequest())
        if let found, let b = try? found.generateMask(for: found.allInstances) {
            subject = gray(CIImage(cvPixelBuffer: b, options: raw), w, h)
        }
        var skin: [UInt8]?, sky: [UInt8]?
        if ImageSupport.isRaw(url) {
            if let f = CIRAWFilter(imageURL: url) {
                skin = f.semanticSegmentationSkinMatte.map { gray($0, w, h) }
                sky = f.semanticSegmentationSkyMatte.map { gray($0, w, h) }
            }
        } else {
            skin = CIImage(contentsOf: url, options: [.auxiliarySemanticSegmentationSkinMatte: true, .applyOrientationProperty: true]).map { gray($0, w, h) }
            sky = CIImage(contentsOf: url, options: [.auxiliarySemanticSegmentationSkyMatte: true, .applyOrientationProperty: true]).map { gray($0, w, h) }
        }
        let guess = sky ?? estimateSky(image, w, h, avoiding: subject)
        var out = Data(count: w * h * 4)
        out.withUnsafeMutableBytes { p in
            for i in 0..<(w * h) {
                p[i * 4] = person?[i] ?? 0
                p[i * 4 + 1] = subject?[i] ?? person?[i] ?? 0 // 没识别到前景时用人物代替
                p[i * 4 + 2] = skin?[i] ?? 0
                p[i * 4 + 3] = guess[i]
            }
        }
        return out
    }

    /// 单通道图缩放为 w×h 的 8 位灰度, 首行为顶。
    private static func gray(_ im: CIImage, _ w: Int, _ h: Int) -> [UInt8] {
        let e = im.extent
        guard !e.isEmpty, !e.isInfinite else { return [UInt8](repeating: 0, count: w * h) }
        let s = im.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).transformed(by: CGAffineTransform(scaleX: CGFloat(w) / e.width, y: CGFloat(h) / e.height), highQualityDownsample: true)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        maskContext.render(s, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: nil)
        return (0..<(w * h)).map { px[$0 * 4] }
    }
    private static let maskContext = CIContext(mtlDevice: Renderer.shared.device, options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    /// 系统没有公开的天空分割接口: 从画面顶部按颜色连续性生长, 遇到纹理或主体即停。
    private static func estimateSky(_ image: CGImage, _ w: Int, _ h: Int, avoiding subject: [UInt8]?) -> [UInt8] {
        let gw = max(8, w / 4), gh = max(8, h / 4)
        guard let c = ImageSupport.bitmap(gw, gh, ImageSupport.sRGB) else { return [UInt8](repeating: 0, count: w * h) }
        c.interpolationQuality = .medium
        c.draw(image, in: CGRect(x: 0, y: 0, width: gw, height: gh))
        guard let p = c.data?.assumingMemoryBound(to: UInt8.self) else { return [UInt8](repeating: 0, count: w * h) }
        func px(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let q = p + y * c.bytesPerRow + x * 4
            return SIMD3(Float(q[0]), Float(q[1]), Float(q[2])) / 255
        }
        func plausible(_ v: SIMD3<Float>) -> Bool {
            let l = (v.x + v.y + v.z) / 3
            return l > 0.25 && (v.z >= v.x * 0.95 || l > 0.75 || (v.x > v.z && l > 0.45 && v.x > 0.6)) && v.y < max(v.x, v.z) * 1.05 // 蓝天、亮云、晚霞, 排除绿植
        }
        func blocked(_ x: Int, _ y: Int) -> Bool { subject.map { $0[min(h - 1, y * h / gh) * w + min(w - 1, x * w / gw)] > 100 } ?? false }
        var mask = [Float](repeating: 0, count: gw * gh)
        var stack: [Int] = []
        for x in 0..<gw where plausible(px(x, 0)) && !blocked(x, 0) { mask[x] = 1; stack.append(x) }
        while let i = stack.popLast() {
            let (x, y) = (i % gw, i / gw)
            let v = px(x, y)
            for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < gw && ny < gh {
                let j = ny * gw + nx
                let d = px(nx, ny) - v
                if mask[j] == 0, plausible(px(nx, ny)), !blocked(nx, ny), (d * d).sum() < 0.0035 { mask[j] = 1; stack.append(j) }
            }
        }
        // 面积过小多半是误检
        if mask.reduce(0, +) < Float(gw * gh) * 0.03 { return [UInt8](repeating: 0, count: w * h) }
        // 双线性放大, 边缘自然过渡
        return (0..<(w * h)).map { i in
            let fx = max(0, (Float(i % w) + 0.5) * Float(gw) / Float(w) - 0.5), fy = max(0, (Float(i / w) + 0.5) * Float(gh) / Float(h) - 0.5)
            let x0 = min(gw - 1, Int(fx)), y0 = min(gh - 1, Int(fy)), x1 = min(gw - 1, x0 + 1), y1 = min(gh - 1, y0 + 1)
            let (a, b) = (fx - Float(x0), fy - Float(y0))
            let v = (mask[y0 * gw + x0] * (1 - a) + mask[y0 * gw + x1] * a) * (1 - b) + (mask[y1 * gw + x0] * (1 - a) + mask[y1 * gw + x1] * a) * b
            return UInt8(v * 255)
        }
    }
}
