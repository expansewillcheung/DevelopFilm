import CDFCore
import CoreGraphics
import Foundation
import Metal
import MetalPerformanceShaders

/// 解码后的原图。
final class RenderSource: @unchecked Sendable {
    /// rgba16Float, 线性 Rec.2020, 已摆正。可以是缩小版 (代理)。
    let texture: MTLTexture
    /// 摆正后的全分辨率像素尺寸
    let fullSize: CGSize
    /// false: 显示参照 (JPEG/HEIF), 渲染器自行做逆色调映射
    let isRaw: Bool
    /// 画面里的脸多于 faces 收下的 (DF_MAX_FACES)
    var hasMoreFaces: Bool {
        get { lock.withLock { _hasMoreFaces } }
        set { lock.withLock { _hasMoreFaces = newValue } }
    }
    /// 可后补, 改动后重新渲染即可
    var faces: [FaceGeometry] {
        get { lock.withLock { _faces } }
        set { lock.withLock { _faces = newValue } }
    }
    /// rgba8Unorm, 原图画幅: R 人物, G 主体, B 皮肤 (RAW 内嵌), A 天空
    var masks: MTLTexture? {
        get { lock.withLock { _masks } }
        set { lock.withLock { _masks = newValue } }
    }
    /// 打光用的立体信息, 格式见 ReliefBuilder。没有时按平面处理
    var relief: MTLTexture? {
        get { lock.withLock { _relief } }
        set { lock.withLock { _relief = newValue } }
    }

    private let lock = NSLock()
    private var _faces: [FaceGeometry]
    private var _hasMoreFaces = false
    private var _masks: MTLTexture?
    private var _relief: MTLTexture?

    init(texture: MTLTexture, fullSize: CGSize, isRaw: Bool, faces: [FaceGeometry] = [], masks: MTLTexture? = nil) {
        self.texture = texture
        self.fullSize = fullSize
        self.isRaw = isRaw
        _faces = faces
        _masks = masks
    }
}

/// 五官几何, 原图 UV (左上原点)。
struct FaceGeometry: Codable, Hashable, Sendable {
    var rect: CGRect
    var leftEye, rightEye, nose, mouth, chin: CGPoint
    /// 相对原图高度
    var eyeRadius: CGFloat
    var mouthSize: CGSize
    /// 脸部轮廓, 从左到右
    var jaw: [CGPoint]
    /// 弧度
    var roll: CGFloat
}

enum RendererError: LocalizedError {
    case resource(String)
    case film(String)
    case tooLarge(Int)
    case gpu(String)

    var errorDescription: String? {
        switch self {
        case .resource(let what): "无法分配显存资源: \(what)"
        case .film(let id): "找不到胶片或相纸数据: \(id)"
        case .tooLarge(let edge): "长边 \(edge) 像素超过 GPU 纹理上限 16384, 请选择较小的导出尺寸"
        case .gpu(let message): "GPU 渲染失败: \(message)"
        }
    }
}

/// 某一阶段的常驻纹理与内容版本。输入键不变就不重算。
struct Stage {
    var key: AnyHashable?
    var version = 0
}

/// 一张照片在某一用途下的中间结果。只在渲染队列上访问。
final class StageCache {
    /// 不用对象地址作标识: 释放后地址可能被新对象重用
    let id: Int
    private nonisolated(unsafe) static var count = 0
    weak var source: RenderSource?
    var stages: [String: Stage] = [:]
    let textures = TextureSet()
    /// 已写入液化位移场的印章, 以及当前有效的是 field0 还是 field1
    var stamps: [DFStampUniforms] = []
    var fieldIndex = 0
    /// 各灯的投影, 每通道一盏
    var shadows: MTLTexture?

    init(_ source: RenderSource) {
        self.source = source
        Self.count += 1
        id = Self.count
    }

    /// 键变化时返回 true 并递增版本; 下游把上游版本并入自己的键。
    func needsUpdate(_ name: String, _ key: AnyHashable) -> Bool {
        var s = stages[name] ?? Stage()
        if s.key == key { return false }
        s.key = key
        s.version += 1
        stages[name] = s
        return true
    }
    func version(_ name: String) -> Int { stages[name]?.version ?? 0 }
}

/// 按名字复用的纹理。所有命令走同一队列且启用自动危险追踪, 覆盖正在被前一帧读取的纹理是安全的。
final class TextureSet {
    private var items: [String: MTLTexture] = [:]

    func get(_ name: String, _ w: Int, _ h: Int, _ format: MTLPixelFormat, _ device: MTLDevice) throws -> MTLTexture {
        if let t = items[name], t.width == w, t.height == h, t.pixelFormat == format { return t }
        items[name] = nil
        let t = try device.workTexture(w, h, format)
        t.label = name
        items[name] = t
        return t
    }
    func removeAll() { items.removeAll() }
}

extension MTLDevice {
    func workTexture(_ w: Int, _ h: Int, _ format: MTLPixelFormat, storage: MTLStorageMode = .private) throws -> MTLTexture {
        guard max(w, h) <= ImageSupport.maxEdge else { throw RendererError.tooLarge(max(w, h)) }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(w, 1), height: max(h, 1), mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = storage
        guard let t = makeTexture(descriptor: d) else { throw RendererError.resource("\(w)×\(h) 纹理") }
        return t
    }
}

extension MTLDevice {
    /// 打光投影: 两层四通道, 共 DF_MAX_LIGHTS 盏灯
    func shadowTexture(_ w: Int, _ h: Int) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.textureType = .type2DArray
        d.arrayLength = (Int(DF_MAX_LIGHTS) + 3) / 4
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = makeTexture(descriptor: d) else { throw RendererError.resource("投影纹理") }
        return t
    }
}

/// 对命令缓冲的薄封装: 计算编码器按需开合, 与 MPS 交错使用。
final class Pass {
    let commands: MTLCommandBuffer
    private let pipelines: [String: MTLComputePipelineState]
    private var encoder: MTLComputeCommandEncoder?

    init(_ commands: MTLCommandBuffer, _ pipelines: [String: MTLComputePipelineState]) {
        self.commands = commands
        self.pipelines = pipelines
    }

    func run(_ name: String, _ textures: [MTLTexture], width: Int, height: Int, _ setup: (MTLComputeCommandEncoder) -> Void = { _ in }) throws {
        guard let p = pipelines[name] else { throw RendererError.resource("着色器 \(name)") }
        if encoder == nil { encoder = commands.makeComputeCommandEncoder() }
        guard let e = encoder else { throw RendererError.resource("计算编码器") }
        e.pushDebugGroup(name)
        e.setComputePipelineState(p)
        for (i, t) in textures.enumerated() { e.setTexture(t, index: i) }
        setup(e)
        let w = p.threadExecutionWidth
        e.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: w, height: max(1, p.maxTotalThreadsPerThreadgroup / w), depth: 1))
        e.popDebugGroup()
    }

    func mps(_ kernel: MPSUnaryImageKernel, _ src: MTLTexture, _ dst: MTLTexture) {
        end()
        kernel.edgeMode = .clamp
        kernel.encode(commandBuffer: commands, sourceTexture: src, destinationTexture: dst)
    }

    func blit(_ body: (MTLBlitCommandEncoder) -> Void) throws {
        end()
        guard let b = commands.makeBlitCommandEncoder() else { throw RendererError.resource("拷贝编码器") }
        body(b)
        b.endEncoding()
    }

    func end() {
        encoder?.endEncoding()
        encoder = nil
    }
}

extension MTLComputeCommandEncoder {
    func set<T>(_ value: T, _ index: Int) {
        withUnsafeBytes(of: value) { setBytes($0.baseAddress!, length: $0.count, index: index) }
    }
    /// 4 KB 以内走 setBytes, 更长的列表建缓冲。
    func set<T>(array: [T], _ index: Int) {
        let n = array.count * MemoryLayout<T>.stride
        array.withUnsafeBytes { raw in
            guard n > 0, let p = raw.baseAddress else {
                var zero = [UInt8](repeating: 0, count: max(MemoryLayout<T>.stride, 16))
                setBytes(&zero, length: zero.count, index: index)
                return
            }
            if n <= 4096 {
                setBytes(p, length: n, index: index)
            } else {
                setBuffer(device.makeBuffer(bytes: p, length: n, options: .storageModeShared), offset: 0, index: index)
            }
        }
    }
}
