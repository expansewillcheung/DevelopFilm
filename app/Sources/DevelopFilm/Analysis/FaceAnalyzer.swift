import CoreGraphics
import CoreImage
import CoreML
import Foundation
import Vision

/// Vision 人脸分析。所有输出坐标均为图像 UV, 左上原点。
enum FaceAnalyzer {
    struct Result: Sendable {
        var geometry: FaceGeometry
        var quality: Float
        var eyesOpen: Float
        var gaze: Float
        /// 套用阈值之前的测量值, 只供测量工具读取
        var raw: FaceTrace.Raw?
    }

    static func analyze(_ image: CGImage, handler: ImageRequestHandler, limit: Int = 24) async -> [Result] {
        // Vision 的人脸模型只能在神经引擎上运行, 不可用时退回 Core Image 的经典检测器
        guard ImageSupport.hasNeuralEngine, var boxes = try? await handler.perform(DetectFaceRectanglesRequest()) else { return await classic(image, limit: limit) }
        FaceTrace.current?.note(.vision, found: boxes.count, limit: limit)
        guard !boxes.isEmpty else { return [] }
        boxes.sort { $0.boundingBox.width * $0.boundingBox.height > $1.boundingBox.width * $1.boundingBox.height }
        boxes = Array(boxes.prefix(limit))
        var qr = DetectFaceCaptureQualityRequest()
        qr.inputFaceObservations = boxes
        let size = CGSize(width: image.width, height: image.height)
        let marks = await landmarks(handler, boxes, size)
        let quals = (try? await handler.perform(qr)) ?? []
        return marks.compactMap { f in
            let box = f.boundingBox.toImageCoordinates(size, origin: .upperLeft)
            let q = quals.max { iou($0, f, size) < iou($1, f, size) }
            return make(f, box, q?.captureQuality?.score ?? 0.5, size)
        }
    }

    /// 明确指定 revision 3, 不用默认的最新版: macOS 27.4 (26D5036l) 上 revision 4 不报错, 却把 98 个点全部放在脸框外的同一处,
    /// 曾使所有人都被判成闭眼。阈值也是按 revision 3 的点位定的。点位不合理时才换另一版再试
    private static func landmarks(_ handler: ImageRequestHandler, _ boxes: [FaceObservation], _ size: CGSize) async -> [FaceObservation] {
        for revision in [DetectFaceLandmarksRequest.Revision.revision3, .revision4] {
            var r = DetectFaceLandmarksRequest(revision)
            r.inputFaceObservations = boxes
            if let found = try? await handler.perform(r), found.contains(where: { eyes($0, size) != nil }) { return found }
        }
        return boxes
    }

    /// 画面左、右眼的轮廓与瞳孔 (像素)。位置不可信时返回 nil
    private static func eyes(_ f: FaceObservation, _ size: CGSize) -> [(outline: [CGPoint], pupil: [CGPoint])]? {
        guard let l = f.landmarks else { return nil }
        func pts(_ r: FaceObservation.Landmarks2D.Region) -> [CGPoint] { r.pointsInImageCoordinates(size, origin: .upperLeft) }
        // Vision 的左右以被摄者为准; 这里统一成画面左右
        let e = [(outline: pts(l.leftEye), pupil: pts(l.leftPupil)), (pts(l.rightEye), pts(l.rightPupil))].sorted { center($0.outline).x < center($1.outline).x }
        return plausible(e.map(\.outline), in: f.boundingBox.toImageCoordinates(size, origin: .upperLeft)) ? e : nil
    }
    /// 两眼都落在脸上, 且至少一只有正常的宽度 (侧脸时远端那只可以很窄)
    static func plausible(_ eyes: [[CGPoint]], in box: CGRect) -> Bool {
        let near = box.insetBy(dx: -box.width * 0.25, dy: -box.height * 0.25)
        let width = eyes.compactMap { e in e.map(\.x).max().flatMap { m in e.map(\.x).min().map { m - $0 } } }.max() ?? 0
        return eyes.count == 2 && eyes.allSatisfy { $0.count >= 4 && near.contains(center($0)) } && width > box.width * 0.05 && width < box.width * 0.6
    }

    private static let detector = CIDetector(ofType: CIDetectorTypeFace, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh, CIDetectorMinFeatureSize: 0.05])

    private static let detectorQueue = DispatchQueue(label: "DevelopFilm.faces", qos: .utility)
    /// 检测器会同步等待系统后台任务。直接在 Swift 并发线程上调用时, 几张照片同时分析会占满全部线程, 互相等待而永久卡死
    private static func detect(_ image: CGImage) async -> [CIFaceFeature] {
        await withCheckedContinuation { c in
            detectorQueue.async {
                let found = detector?.features(in: CIImage(cgImage: image), options: [CIDetectorEyeBlink: true]) ?? []
                c.resume(returning: found.compactMap { $0 as? CIFaceFeature })
            }
        }
    }

    /// 只有双眼与嘴的位置, 其余五官按脸部平均比例推算
    static func classic(_ image: CGImage, limit: Int) async -> [Result] {
        let (w, h) = (CGFloat(image.width), CGFloat(image.height))
        let found = await detect(image)
        FaceTrace.current?.note(.classic, found: found.count, limit: limit)
        return found.sorted { $0.bounds.width > $1.bounds.width }.prefix(limit).compactMap { f in
            guard f.hasLeftEyePosition, f.hasRightEyePosition, f.hasMouthPosition else { return nil }
            func top(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: h - p.y) }
            func uv(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / w, y: p.y / h) }
            let eyes = [top(f.leftEyePosition), top(f.rightEyePosition)].sorted { $0.x < $1.x }
            let (a, b, mouth) = (eyes[0], eyes[1], top(f.mouthPosition))
            let gap = hypot(b.x - a.x, b.y - a.y), roll = atan2(b.y - a.y, b.x - a.x)
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            let down = CGVector(dx: mouth.x - mid.x, dy: mouth.y - mid.y)
            let drop = hypot(down.dx, down.dy)
            guard gap > 4, drop > 4 else { return nil }
            func along(_ k: CGFloat) -> CGPoint { CGPoint(x: mid.x + down.dx * k, y: mid.y + down.dy * k) }
            // 下半张脸近似半个椭圆: 从左颊经下巴到右颊
            let jaw = (0...16).map { i -> CGPoint in
                let t = CGFloat.pi * (1 - CGFloat(i) / 16)
                let c = along(0.35), side = cos(t) * gap * 1.12, depth = sin(t) * 1.3
                return CGPoint(x: c.x + side * cos(roll) + down.dx * depth, y: c.y + side * sin(roll) + down.dy * depth)
            }
            let r = CGRect(x: f.bounds.minX / w, y: 1 - f.bounds.maxY / h, width: f.bounds.width / w, height: f.bounds.height / h)
            let g = FaceGeometry(rect: r, leftEye: uv(a), rightEye: uv(b), nose: uv(along(0.55)), mouth: uv(mouth), chin: uv(along(1.65)),
                                 eyeRadius: gap * 0.23 / h, mouthSize: CGSize(width: gap * 0.78 / w, height: gap * 0.28 / h), jaw: jaw.map(uv), roll: roll)
            let open: Float = (f.leftEyeClosed ? 0 : 0.5) + (f.rightEyeClosed ? 0 : 0.5)
            return Result(geometry: g, quality: 0.6, eyesOpen: open, gaze: 1)
        }
    }

    private static func iou(_ a: FaceObservation, _ b: FaceObservation, _ s: CGSize) -> CGFloat {
        let (x, y) = (a.boundingBox.toImageCoordinates(s, origin: .upperLeft), b.boundingBox.toImageCoordinates(s, origin: .upperLeft))
        let i = x.intersection(y)
        return i.isNull ? 0 : i.width * i.height / max(1, x.width * x.height + y.width * y.height - i.width * i.height)
    }

    private static func center(_ p: [CGPoint]) -> CGPoint {
        let n = CGFloat(max(1, p.count))
        return p.reduce(.zero) { CGPoint(x: $0.x + $1.x / n, y: $0.y + $1.y / n) }
    }

    private static func make(_ f: FaceObservation, _ box: CGRect, _ quality: Float, _ size: CGSize) -> Result? {
        guard box.width > 4, box.height > 4 else { return nil }
        func uv(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / size.width, y: p.y / size.height) }
        let rect = CGRect(x: box.minX / size.width, y: box.minY / size.height, width: box.width / size.width, height: box.height / size.height)
        let yaw = f.yaw.converted(to: .degrees).value, pitch = f.pitch.converted(to: .degrees).value

        guard let l = f.landmarks, let eyes = eyes(f, size) else {
            // 没有可信的关键点时用脸框比例估计, 睁眼等判断按「正常」处理, 避免误杀
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y) }
            let g = FaceGeometry(rect: rect, leftEye: at(0.3, 0.38), rightEye: at(0.7, 0.38), nose: at(0.5, 0.6), mouth: at(0.5, 0.78), chin: at(0.5, 1),
                                 eyeRadius: rect.height * 0.08, mouthSize: CGSize(width: rect.width * 0.36, height: rect.height * 0.12), jaw: [], roll: 0)
            return Result(geometry: g, quality: quality, eyesOpen: 1, gaze: gazeScore(yaw, pitch, 0), raw: .init(yaw: yaw, pitch: pitch))
        }
        func pts(_ r: FaceObservation.Landmarks2D.Region) -> [CGPoint] { r.pointsInImageCoordinates(size, origin: .upperLeft) }
        let (a, b) = (center(eyes[0].outline), center(eyes[1].outline))
        let roll = atan2(b.y - a.y, b.x - a.x) // 由双眼连线得到, 不受 Vision 角度符号约定影响

        func measure(_ p: [CGPoint]) -> (w: CGFloat, h: CGFloat) {
            let r = p.map { CGPoint(x: $0.x * cos(roll) + $0.y * sin(roll), y: -$0.x * sin(roll) + $0.y * cos(roll)) }
            return (r.map(\.x).max()! - r.map(\.x).min()!, r.map(\.y).max()! - r.map(\.y).min()!)
        }
        var open: [Float] = [], ratios: [Float] = [], shift: [CGFloat] = [], widths: [CGFloat] = []
        for (e, pupil) in eyes {
            let m = measure(e)
            widths.append(m.w)
            ratios.append(Float(m.h / max(m.w, 1))) // 眼部纵横比
            open.append(smooth(ratios.last!, 0.12, 0.26))
            if let p = pupil.first {
                let c = center(e)
                shift.append(((p.x - c.x) * cos(roll) + (p.y - c.y) * sin(roll)) / max(m.w, 1))
            }
        }
        // 侧脸时远端眼睛的关键点不可靠, 只看较大的那只
        // 眼睛只有几个像素宽时, 点位偏一像素就足以从睁变闭, 无从判断, 按「正常」处理
        let eyesOpen = widths.max()! < minEyeWidth ? 1 : abs(yaw) > 30 ? open[widths[0] > widths[1] ? 0 : 1] : (open[0] + open[1]) / 2
        let drift = shift.isEmpty ? 0 : abs(shift.reduce(0, +) / CGFloat(shift.count))

        let lips = pts(l.outerLips), contour = pts(l.faceContour).sorted { $0.x < $1.x }
        let mouth = lips.isEmpty ? CGPoint(x: box.midX, y: box.minY + box.height * 0.78) : center(lips)
        let ms: (CGFloat, CGFloat) = lips.count > 2 ? measure(lips) : (box.width * 0.36, box.height * 0.12)
        let nose = pts(l.nose)
        // 下巴 = 轮廓上沿脸部「向下」方向最远的点
        let chin = contour.max { -$0.x * sin(roll) + $0.y * cos(roll) < -$1.x * sin(roll) + $1.y * cos(roll) } ?? CGPoint(x: box.midX, y: box.maxY)
        let g = FaceGeometry(rect: rect, leftEye: uv(a), rightEye: uv(b), nose: uv(nose.isEmpty ? CGPoint(x: box.midX, y: box.midY) : center(nose)), mouth: uv(mouth), chin: uv(chin),
                             eyeRadius: (widths[0] + widths[1]) / 4 / size.height, mouthSize: CGSize(width: ms.0 / size.width, height: ms.1 / size.height), jaw: contour.map(uv), roll: roll)
        return Result(geometry: g, quality: quality, eyesOpen: eyesOpen, gaze: gazeScore(yaw, pitch, Double(drift)),
                      raw: .init(yaw: yaw, pitch: pitch, ratios: ratios, widths: widths.map { Float($0) }, drift: shift.isEmpty ? nil : Double(drift)))
    }

    private static func gazeScore(_ yaw: Double, _ pitch: Double, _ drift: Double) -> Float {
        let turn = 1 - smooth(Float(hypot(yaw, pitch * 0.8)), 15, 45)
        return min(turn, 1 - smooth(Float(drift), 0.12, 0.28))
    }

    private static let minEyeWidth: CGFloat = 10

    static func smooth(_ x: Float, _ a: Float, _ b: Float) -> Float {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    /// 按双眼对齐裁出正脸小图, 供嵌入模型使用。
    static func alignedCrop(_ image: CGImage, _ g: FaceGeometry, side: Int = 224) -> CGImage? {
        let (w, h) = (CGFloat(image.width), CGFloat(image.height))
        let c = CGPoint(x: g.rect.midX * w, y: g.rect.midY * h)
        let extent = max(g.rect.width * w, g.rect.height * h) * 1.2
        guard extent > 24, let ctx = ImageSupport.bitmap(side, side, ImageSupport.sRGB) else { return nil }
        let k = CGFloat(side) / extent
        ctx.interpolationQuality = .high
        ctx.translateBy(x: CGFloat(side) / 2, y: CGFloat(side) / 2)
        ctx.rotate(by: g.roll) // CG 的 y 轴向上, 正角度正好抵消画面中的顺时针倾斜
        ctx.scaleBy(x: k, y: k)
        ctx.draw(image, in: CGRect(x: -c.x, y: -(h - c.y), width: w, height: h))
        return ctx.makeImage()
    }
}

/// 人脸嵌入。系统没有公开的人脸身份模型: 默认用 Vision 图像特征近似 (同场次衣着相近时效果可用),
/// 放入自备的 Core ML 模型后即自动改用真正的人脸识别特征。
final class FaceEmbedder: @unchecked Sendable {
    static let shared = FaceEmbedder()
    static let modelDirectory = Catalog.supportDirectory.appending(path: "Models", directoryHint: .isDirectory)

    private let loading: Task<Result<MLModel, Error>?, Never>
    let hasCustomModel: Bool
    /// 记在每张脸上, 不同模型的特征不会拿来互相比较。0 = 系统特征
    let modelID: Int64
    /// 余弦相似度阈值: 通用特征整体相似度偏高, 专用人脸模型 (ArcFace 类) 约 0.45
    var clusterThreshold: Float { hasCustomModel ? 0.45 : 0.88 }

    init(directory: URL = FaceEmbedder.modelDirectory) {
        let fm = FileManager.default
        let compiled = directory.appending(path: "FaceEmbedding.mlmodelc")
        let package = directory.appending(path: "FaceEmbedding.mlpackage")
        let found = [compiled, package].first { fm.fileExists(atPath: $0.path(percentEncoded: false)) }
        hasCustomModel = found != nil
        modelID = found.map(Self.fingerprint) ?? 0
        loading = Task.detached(priority: .utility) {
            guard let found else { return nil }
            let c = MLModelConfiguration()
            c.computeUnits = .all
            do {
                let url = found == package ? try await MLModel.compileModel(at: package) : compiled
                return .success(try await MLModel.load(contentsOf: url, configuration: c))
            } catch {
                NSLog("FaceEmbedding 模型加载失败: %@", error.localizedDescription)
                return .failure(error)
            }
        }
    }

    /// 按内容而不是修改时间辨认, 换电脑或还原备份后不会误当成新模型。只读每个文件的首尾, 权重很大也不慢
    private static func fingerprint(_ url: URL) -> Int64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ d: some Sequence<UInt8>) { for b in d { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 } }
        let base = url.path(percentEncoded: false)
        for name in ((try? FileManager.default.subpathsOfDirectory(atPath: base)) ?? []).sorted() where !name.hasSuffix(".DS_Store") {
            guard let f = try? FileHandle(forReadingFrom: url.appending(path: name)), let size = try? f.seekToEnd() else { continue }
            defer { try? f.close() }
            mix(name.utf8)
            mix(String(size).utf8)
            for at in [0, size > 65536 ? size - 65536 : 0] {
                try? f.seek(toOffset: at)
                if let d = try? f.read(upToCount: 65536) { mix(d) }
            }
        }
        return max(1, Int64(h >> 1))
    }

    /// 新分析的脸记下的模型: -1 = 模型没能载入, 没有特征, 修好后需要重新分析
    var effectiveModel: Int64 {
        get async { if case .failure = await loading.value { -1 } else { modelID } }
    }

    /// 需要告诉用户的事: 模型载入失败, 或图库里还有别的模型留下的脸
    func notice(_ catalog: Catalog = .shared) async -> String? {
        if case .failure(let e) = await loading.value {
            return "自备的人脸模型无法载入: \(e.localizedDescription)\n新分析的照片暂时不会归入人物, 原有人物不受影响。请更换或移走模型并重新打开应用, 再重新分析全部照片。"
        }
        guard let n = try? await catalog.staleFaces(model: modelID), n > 0 else { return nil }
        return "\(n) 张照片里的人脸不是用当前模型识别的, 暂不参与自动分组, 原有人物保持不变。请到「设置 › 选片与 AI」重新分析全部照片。"
    }

    func embed(_ face: CGImage) async -> [Float] {
        if hasCustomModel {
            // 自备模型失败时返回空, 不与系统特征混用: 两者维度和度量都不同
            guard case .success(let m) = await loading.value, let box = try? CoreMLModelContainer(model: m) else { return [] }
            var r = CoreMLRequest(model: box)
            r.cropAndScaleAction = .scaleToFill
            guard let o = try? await r.perform(on: face, orientation: nil) else { return [] }
            for case let v as CoreMLFeatureValueObservation in o {
                if let a = v.featureValue.shapedArrayValue(of: Float.self) { return Array(a.scalars) }
                if let a = v.featureValue.shapedArrayValue(of: Float16.self) { return a.scalars.map(Float.init) }
            }
            return []
        }
        guard let p = try? await GenerateImageFeaturePrintRequest().perform(on: face, orientation: nil) else { return [] }
        return p.floats
    }
}

extension FeaturePrintObservation {
    var floats: [Float] {
        guard elementCount > 0 else { return [] }
        return data.withUnsafeBytes { p in
            switch data.count / elementCount {
            case 4: (0..<elementCount).map { p.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
            case 8: (0..<elementCount).map { Float(p.loadUnaligned(fromByteOffset: $0 * 8, as: Double.self)) }
            default: []
            }
        }
    }
}
extension [Float] {
    var base64: String { withUnsafeBytes { Data($0) }.base64EncodedString() }
}
