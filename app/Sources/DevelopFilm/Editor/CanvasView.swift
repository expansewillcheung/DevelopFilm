import AppKit
import CoreImage
import MetalKit
import SwiftUI

/// 把渲染结果贴到屏幕或转成 CGImage
final class TexturePresenter: Sendable {
    static let shared = TexturePresenter()
    static let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

    func image(_ texture: MTLTexture) async -> CGImage? {
        struct Box: @unchecked Sendable { let texture: MTLTexture }
        let box = Box(texture: texture)
        return await Task.detached(priority: .utility) {
            // 纹理首行在上, CIImage 原点在下, 转成 CGImage 时需要翻转
            guard let i = CIImage(mtlTexture: box.texture, options: [.colorSpace: Self.linearP3])?.oriented(.downMirrored) else { return nil }
            return Renderer.shared.ciContext.createCGImage(i, from: i.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!)
        }.value
    }
}

struct CanvasView: NSViewRepresentable {
    let session: EditSession
    /// 读取这些值只为触发光标刷新
    let tool: EditSession.Tool
    let isZoomed: Bool

    func makeNSView(context: Context) -> CanvasNSView { CanvasNSView() }
    func updateNSView(_ view: CanvasNSView, context: Context) {
        view.attach(session)
        view.window?.invalidateCursorRects(for: view)
    }
    static func dismantleNSView(_ view: CanvasNSView, coordinator: ()) { view.detach() }
}

/// 按需绘制的 EDR 画布, 兼管手势与按键。
final class CanvasNSView: MTKView, MTKViewDelegate {
    private var session: EditSession?
    private var monitor: Any?
    private var lastDestination: CGRect?
    private var lastDrag: CGPoint?
    private var isStroking = false
    private var isSpaceDown = false
    private var isHoldingCompare = false

    init() {
        super.init(frame: .zero, device: Renderer.shared.device)
        delegate = self
        isPaused = true
        enableSetNeedsDisplay = true
        colorPixelFormat = .rgba16Float
        colorspace = TexturePresenter.linearP3
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let metal = layer as? CAMetalLayer {
            metal.wantsExtendedDynamicRangeContent = true
            metal.isOpaque = false
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("照片")
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    func attach(_ s: EditSession) {
        guard session !== s else { return }
        session?.redraw = {}
        session = s
        lastDestination = nil
        isStroking = false
        s.redraw = { [weak self] in self?.needsDisplay = true }
        needsDisplay = true
        // 不在 SwiftUI 更新过程中改可观察状态
        DispatchQueue.main.async { [weak self] in self?.syncSize() }
    }

    func detach() {
        session?.redraw = {}
        session = nil
        removeMonitor()
    }

    private func syncSize() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        session?.resize(bounds.size, scale: window?.backingScaleFactor ?? 2)
    }

    // MARK: 绘制

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        DispatchQueue.main.async { [weak self] in self?.syncSize() }
    }

    /// 只画一个贴图矩形。这里在主线程上, 不经过 Core Image: 它编码更慢, 写入 drawable 时方向也相反。
    private static let pipeline: MTLRenderPipelineState? = {
        let device = Renderer.shared.device
        let d = MTLRenderPipelineDescriptor()
        let library = device.makeDefaultLibrary()
        d.vertexFunction = library?.makeFunction(name: "presentVertex")
        d.fragmentFunction = library?.makeFunction(name: "presentFragment")
        d.colorAttachments[0].pixelFormat = .rgba16Float
        return try? device.makeRenderPipelineState(descriptor: d)
    }()

    func draw(in view: MTKView) {
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable, let commands = Renderer.shared.queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let s = session, let f = s.frame, let pipeline = Self.pipeline {
            let rect = f.showFrame == s.showsFrame ? destination(f, s) : lastDestination ?? destination(f, s)
            lastDestination = rect
            let (w, h) = (CGFloat(drawable.texture.width), CGFloat(drawable.texture.height))
            var ndc = SIMD4<Float>(Float(rect.minX / w * 2 - 1), Float(1 - rect.minY / h * 2), Float(rect.width / w * 2), Float(-rect.height / h * 2))
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&ndc, length: MemoryLayout.size(ofValue: ndc), index: 0)
            encoder.setFragmentTexture(f.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        commands.present(drawable)
        commands.commit()
    }

    /// 帧在 drawable 中的像素位置。尺寸吻合时对齐整像素, 避免重采样发虚。
    private func destination(_ f: EditSession.Frame, _ s: EditSession) -> CGRect {
        let scale = bounds.width > 0 ? drawableSize.width / bounds.width : 2
        let r = s.imageRect
        var d = CGRect(x: (r.minX + f.viewport.minX * r.width) * scale, y: (r.minY + f.viewport.minY * r.height) * scale,
                       width: f.viewport.width * r.width * scale, height: f.viewport.height * r.height * scale)
        let (w, h) = (CGFloat(f.texture.width), CGFloat(f.texture.height))
        if abs(d.width - w) < 1.5, abs(d.height - h) < 1.5 {
            d = CGRect(x: d.minX.rounded(), y: d.minY.rounded(), width: w, height: h)
        }
        return d
    }

    // MARK: 鼠标与触控板

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 事件位置 → 左上原点的视图坐标
    private func location(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    /// 光标现在的位置; 不在画布上时为 nil
    private var cursor: CGPoint? {
        guard let window else { return nil }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(p) ? CGPoint(x: p.x, y: bounds.height - p.y) : nil
    }

    private var isPanning: Bool { session?.tool == .pan || isSpaceDown }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        guard let s = session else { return }
        let p = location(e)
        s.pointer = p
        if isPanning {
            if e.clickCount == 2 { return s.toggleZoom(at: p) }
            lastDrag = p
            if s.zoom > 1 { NSCursor.closedHand.set() }
        } else if s.hasSource {
            isStroking = true
            s.beginStroke(at: p)
        }
    }
    override func mouseDragged(with e: NSEvent) {
        guard let s = session else { return }
        let p = location(e)
        s.pointer = p
        if isStroking {
            s.continueStroke(to: p)
        } else if let l = lastDrag {
            s.pan(by: CGSize(width: p.x - l.x, height: p.y - l.y))
            lastDrag = p
        }
    }
    override func mouseUp(with e: NSEvent) {
        if isStroking { session?.endStroke() }
        isStroking = false
        lastDrag = nil
        window?.invalidateCursorRects(for: self)
    }

    override func mouseMoved(with e: NSEvent) { if session?.tool != .pan { session?.pointer = location(e) } }
    override func mouseExited(with e: NSEvent) { session?.pointer = nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }

    override func resetCursorRects() {
        guard let s = session else { return }
        if !isPanning { addCursorRect(bounds, cursor: .crosshair) } else if s.zoom > 1 { addCursorRect(bounds, cursor: .openHand) }
    }

    override func scrollWheel(with e: NSEvent) {
        guard let s = session else { return }
        let precise = e.hasPreciseScrollingDeltas
        let dy = precise ? e.scrollingDeltaY : e.scrollingDeltaY * 10
        if e.modifierFlags.contains(.command) || (!precise && isPanning) {
            s.setZoom(s.zoom * exp(dy * 0.01), at: location(e))
        } else if !isPanning, !precise || s.zoom <= 1 || e.modifierFlags.contains(.option) {
            s.scaleBrush(Float(exp(dy * 0.005)))
        } else {
            s.pan(by: CGSize(width: e.scrollingDeltaX, height: e.scrollingDeltaY))
        }
    }
    override func magnify(with e: NSEvent) {
        guard let s = session else { return }
        s.setZoom(s.zoom * (1 + e.magnification), at: location(e))
    }
    override func smartMagnify(with e: NSEvent) { session?.toggleZoom(at: location(e)) }

    // MARK: 键盘

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeMonitor()
        guard let window else { return }
        window.makeFirstResponder(self)
        // 焦点在检查器里时这些键也要有效, 所以用本地监听
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] e in
            let handled = MainActor.assumeIsolated { self?.handleKey(e) ?? false }
            return handled ? nil : e
        }
    }
    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        guard let s = session, let window, e.window === window, window.attachedSheet == nil,
              !(window.firstResponder is NSText) else { return false }
        let key = e.charactersIgnoringModifiers?.lowercased()
        if e.type == .keyUp { // 松开时不管修饰键, 避免卡在对比状态
            if e.keyCode == 42, isHoldingCompare { isHoldingCompare = false; s.setComparing(false); return true }
            if e.keyCode == 49, isSpaceDown { isSpaceDown = false; window.invalidateCursorRects(for: self); return true }
            return false
        }
        let plain = e.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if e.keyCode == 42 { isHoldingCompare = plain } // ⌘\ 是切换, 松开时不还原
        guard plain else { return false }
        if e.keyCode == 42 { s.setComparing(true); return true }
        if key == "z" { if !e.isARepeat { s.toggleZoom(at: cursor) }; return true }
        guard s.isEditing else { return false }
        let onCanvas = window.firstResponder === self
        switch e.keyCode {
        case 33 where s.tool != .pan: s.scaleBrush(1 / 1.12) // [
        case 30 where s.tool != .pan: s.scaleBrush(1.12) // ]
        case 53: // Esc: 先退出工具, 再退出编辑
            if s.tool != .pan { s.tool = .pan } else if s.selectedMask != nil { s.selectedMask = nil } else if s.selectedLight != nil { s.selectedLight = nil } else { LibraryStore.shared.isEditing = false }
        case 123 where onCanvas || s.loadError != nil: LibraryStore.shared.step(-1)
        case 124 where onCanvas || s.loadError != nil: LibraryStore.shared.step(1)
        case 36 where onCanvas, 76 where onCanvas: LibraryStore.shared.isEditing = false
        case 49 where onCanvas || s.tool != .pan: if !isSpaceDown { isSpaceDown = true; window.invalidateCursorRects(for: self) }
        case 51, 117:
            if s.tab == .portrait, s.tool != .heal { return false } // 祛瑕点没有显示, 不能误删
            return s.deleteSelection()
        default: return false
        }
        return true
    }

    override func resignFirstResponder() -> Bool { isSpaceDown = false; return super.resignFirstResponder() }
}
