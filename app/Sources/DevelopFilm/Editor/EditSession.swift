import AppKit
import CDFCore
import Metal
import Observation
import SwiftUI

/// 一张照片的编辑会话。会话与照片一一对应且 id 不可变, 切图时新建会话,
/// 因此迟到的解码或保存不可能落到另一张照片上。
@MainActor @Observable
final class EditSession {
    private(set) static weak var current: EditSession?

    enum Tab: String, CaseIterable, Identifiable {
        case adjust, film, portrait, light, crop
        var id: Self { self }
        var title: String {
            switch self {
            case .adjust: "调整"
            case .film: "胶片"
            case .portrait: "人像"
            case .light: "打光"
            case .crop: "裁剪"
            }
        }
    }
    enum Tool: Equatable { case pan, liquify, heal }

    let assetID: Int64
    private(set) var detail: AssetDetail?
    private(set) var edit = Edit.neutral
    private(set) var isLoaded = false
    private(set) var isDecoding = false
    private(set) var busy: String?
    /// 原文件打不开的原因, 由画布说明
    private(set) var loadError: String?
    private(set) var placeholder: CGImage?

    // 画面
    @ObservationIgnored private(set) var source: RenderSource?
    @ObservationIgnored private var fullSource: RenderSource?
    /// 原图尺寸进入观察系统, 供裁剪层等重新布局
    private(set) var sourceSize = CGSize.zero
    /// source 不参与观察, 界面用它判断是否可操作
    var hasSource: Bool { sourceSize != .zero }
    private(set) var histogram: [UInt32]?
    /// 每帧都变, 不参与界面观察: 画布由 redraw 通知重绘
    @ObservationIgnored private(set) var gpuMilliseconds = 0.0
    @ObservationIgnored private(set) var frame: Frame?
    @ObservationIgnored private(set) var renderedFrames = 0
    /// 从提交到拿到结果的总耗时 (含排队与编码)
    @ObservationIgnored private(set) var renderMilliseconds = 0.0
    @ObservationIgnored private var histogramTime = 0.0
    private(set) var hasFrame = false
    private(set) var canUndo = false
    private(set) var canRedo = false

    /// 一帧渲染结果及其在画面中的位置; 平移缩放时先挪旧帧, 新帧到了再替换
    struct Frame {
        let texture: MTLTexture
        let viewport: CGRect
        let showFrame: Bool
    }

    // 视图状态
    var tab = Tab.adjust { didSet { if tab != oldValue { tabChanged() } } }
    var isEditing = false {
        didSet {
            guard isEditing != oldValue else { return }
            if isEditing { editingBase = isLoaded ? edit : nil } else { handOffUndo() }
            tabChanged()
        }
    }
    private(set) var isComparing = false
    private(set) var zoom: CGFloat = 1
    private(set) var center = CGPoint(x: 0.5, y: 0.5)
    private(set) var viewSize = CGSize.zero
    @ObservationIgnored private var backingScale: CGFloat = 2

    // 工具
    var tool = Tool.pan
    var brush = Edit.LiquifyStroke.Tool.push
    var brushRadius: Float = 0.05
    var brushStrength: Float = 0.5
    var healRadius: Float = 0.012
    var pointer: CGPoint?
    var selectedMask: UUID?
    var selectedLight: UUID?
    var selectedSpot: Int?
    var cropAspect: CGFloat? // 输出画面宽高比, nil = 自由

    // 分析
    private(set) var report: AutoAdjust.Report? { didSet { if isEditing, tab == .film { refreshFilmPreviews() } } }
    private(set) var decoderName = ""
    private(set) var asShotKelvin: Float?
    private(set) var filmPreviews: [String: CGImage] = [:]
    private(set) var pickPreviews: [String: CGImage] = [:]
    private(set) var hasPeople = false
    private(set) var hasMoreFaces = false
    private(set) var hasSubject = false

    @ObservationIgnored var redraw: () -> Void = {}
    /// 一步撤销: 本张之前的编辑, 或一次「同步到所选」改动的其他照片
    private struct Step { var edit: Edit; var synced: [(id: Int64, before: Edit, after: Edit)] = [] }
    @ObservationIgnored private var undoStack: [Step] = []
    @ObservationIgnored private var redoStack: [Step] = []
    /// 进入编辑时的状态; 离开后整段编辑交给图库的撤销, ⌘Z 才不会跳过它
    @ObservationIgnored private var editingBase: Edit?
    @ObservationIgnored private var lastChange: (key: String, time: TimeInterval) = ("", 0)
    @ObservationIgnored private var savedEdit = Edit.neutral
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var fullTask: Task<Void, Never>?
    @ObservationIgnored private var decodeTask: Task<Void, Never>?
    @ObservationIgnored private var retouchTask: Task<Void, Never>?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewKey: Int?
    @ObservationIgnored private var pickTask: Task<Void, Never>?
    @ObservationIgnored private var pickKey: Int?
    @ObservationIgnored private var renderDirty = false
    @ObservationIgnored private var inFlight = 0
    @ObservationIgnored private var submitted = 0
    @ObservationIgnored private var shown = 0
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var cropBase: Edit.Crop?
    /// 所有会话的保存串行执行, 保证同一张照片先发的编辑先落盘
    private static var saveChain: Task<Void, Never>?

    init(assetID: Int64) {
        self.assetID = assetID
    }

    // MARK: 生命周期

    func open() {
        Self.current = self
        closed = false
        guard loadTask == nil else { return }
        loadTask = Task { await load() }
    }

    func close() {
        handOffUndo()
        flush()
        closed = true
        for t in [loadTask, fullTask, decodeTask, retouchTask, previewTask, pickTask] { t?.cancel() }
        loadTask = nil
        if Self.current === self { Self.current = nil }
    }

    var proxyPixels: CGFloat {
        // 打开瞬间视图可能还没布局, 用屏幕尺寸估计
        let screen = NSScreen.main?.frame.size ?? .zero
        let v = viewSize.width > 1 ? max(viewSize.width, viewSize.height) * backingScale : max(screen.width, screen.height) * 2
        return v > 2560 ? 3840 : 2560
    }

    private func load() async {
        do {
            guard let d = try await Catalog.shared.detail(assetID), !Task.isCancelled else { return }
            detail = d
            placeholder = ThumbnailService.shared.cached(id: assetID, version: d.version, pixel: 512)
            await Self.saveChain?.value // 刚离开又回来: 等上一次保存写完再读
            let e = try await Catalog.shared.edit(for: assetID)
            guard !Task.isCancelled else { return }
            edit = e
            savedEdit = e
            isLoaded = true
            if isEditing { editingBase = e }
            isDecoding = true
            defer { isDecoding = false }
            if placeholder == nil {
                // 与解码同时进行; 编辑过的 RAW 只取现成的, 现做要先解一遍 RAW, 比内嵌预览慢得多
                let ready = !e.isNeutral && ImageSupport.isRaw(d.url)
                Task { [weak self, id = assetID] in
                    let p = await ThumbnailService.shared.image(id: id, version: d.version, isEdited: !e.isNeutral, pixel: 512, onlyReady: ready)
                    if let self, !self.closed, !self.hasFrame { self.placeholder = p }
                }
            }
            for try await s in RawDecoder.shared.sources(id: assetID, path: d.path, edit: e, maxPixel: proxyPixels) {
                guard !Task.isCancelled else { return }
                adopt(s)
            }
            let info = await RawDecoder.shared.info(path: d.path)
            guard !Task.isCancelled else { return }
            (decoderName, asShotKelvin) = (info.decoder, info.kelvin)
            if needsPeople { ensureRetouch() }
            if isEditing { tabChanged() }
        } catch is CancellationError {
        } catch {
            // 原文件打不开时在画布上说明, 逐张翻看不必每张都关一次提示框
            if isLoaded, source == nil { loadError = error.localizedDescription } else { LibraryStore.shared.present(error) }
        }
    }

    private func adopt(_ s: RenderSource) {
        if let old = source { // 换更清晰的源时保留已算好的人脸与蒙版 (都以 UV 存储)
            if s.faces.isEmpty { (s.faces, s.hasMoreFaces) = (old.faces, old.hasMoreFaces) }
            if s.masks == nil { s.masks = old.masks }
            if s.relief == nil { s.relief = old.relief }
        }
        source = s
        sourceSize = s.fullSize
        loadError = nil
        requestRender()
    }

    // MARK: 修改与撤销

    /// `key` 相同且间隔很短的修改合并成一步撤销 (一次拖动 = 一步)。
    func update(_ key: String, _ change: (inout Edit) -> Void) {
        guard isLoaded else { return }
        var e = edit
        change(&e)
        guard e != edit else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if key != lastChange.key || now - lastChange.time > 1.2 {
            undoStack.append(Step(edit: edit))
            if undoStack.count > 200 { undoStack.removeFirst() }
            // 只是查看时, ⌘Z 走图库的撤销记录, 与标记、评分按先后排在一起
            if !isEditing { LibraryStore.shared.registerEditUndo(Self.titles[key] ?? "编辑", [(assetID, edit)]) }
        }
        lastChange = (key, now)
        redoStack = []
        apply(e)
    }

    func endGesture() { lastChange.key = "" }

    private func apply(_ e: Edit) {
        let old = edit
        edit = e
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        if let m = selectedMask, !e.masks.contains(where: { $0.id == m }) { selectedMask = nil }
        if let s = selectedSpot, s >= e.spots.count { selectedSpot = nil }
        if let l = selectedLight, !e.lighting.lights.contains(where: { $0.id == l }) { selectedLight = nil }
        if e.denoise != old.denoise { redecode() }
        if needsPeople { ensureRetouch() }
        requestRender()
        scheduleSave()
        if isEditing, tab == .film { refreshFilmPreviews() }
    }

    private static let titles = ["auto": "自动调整", "autoBeauty": "自动美颜", "paste": "粘贴编辑", "reset": "还原编辑"]

    func undo() {
        guard let s = undoStack.popLast() else { return }
        redoStack.append(s.synced.isEmpty ? Step(edit: edit) : s)
        step(s) { $0.before }
    }

    func redo() {
        guard let s = redoStack.popLast() else { return }
        undoStack.append(s.synced.isEmpty ? Step(edit: edit) : s)
        step(s) { $0.after }
    }

    private func step(_ s: Step, _ side: @escaping ((id: Int64, before: Edit, after: Edit)) -> Edit) {
        lastChange.key = ""
        guard !s.synced.isEmpty else {
            cropBase = nil
            return apply(s.edit)
        }
        (canUndo, canRedo) = (!undoStack.isEmpty, !redoStack.isEmpty)
        // 与保存排在同一条队列上, 连续撤销与重做不会乱序
        let previous = Self.saveChain
        Self.saveChain = Task.detached(priority: .userInitiated) {
            await previous?.value
            var failed: [Error] = []
            for x in s.synced {
                let e = side(x)
                do { try await Catalog.shared.saveEdit(e.isNeutral ? nil : e, for: [x.id]) } catch { failed.append(error) }
            }
            if let e = CatalogError(failed) { await MainActor.run { LibraryStore.shared.present(e) } }
        }
    }

    /// 图库撤销改到了正打开的这张
    func replace(_ e: Edit) {
        (undoStack, redoStack) = ([], [])
        lastChange.key = ""
        cropBase = nil
        apply(e)
    }

    private func handOffUndo() {
        defer { editingBase = nil }
        // 整段编辑连同其间的同步合成一步; 同一张同步过多次时, 退回最早的状态
        var back: [(Int64, Edit)] = []
        for x in undoStack.flatMap(\.synced) where !back.contains(where: { $0.0 == x.id }) { back.append((x.id, x.before)) }
        undoStack.removeAll { !$0.synced.isEmpty }
        redoStack.removeAll { !$0.synced.isEmpty }
        (canUndo, canRedo) = (!undoStack.isEmpty, !redoStack.isEmpty)
        if isLoaded, let base = editingBase, base != edit { back.append((assetID, base)) }
        if !back.isEmpty { LibraryStore.shared.registerEditUndo("编辑", back) }
    }

    static func waitForSaves() async { await saveChain?.value }

    /// 从会话之外改一张照片 (批量、同步、迟到的自动结果)。正打开着就改会话里的, 否则写库;
    /// `change` 计算期间用户又改过时, 按最新的编辑重算, 两边的修改都保留。没有变化时返回 nil
    static func rewrite(_ id: Int64, _ change: (Edit) async throws -> Edit) async throws -> (before: Edit, after: Edit)? {
        func opened() -> EditSession? { current.flatMap { $0.assetID == id && $0.isLoaded ? $0 : nil } }
        while true {
            try Task.checkCancellation()
            var before = opened()?.edit
            if before == nil {
                await saveChain?.value
                before = try await Catalog.shared.edit(for: id)
            }
            guard let before else { continue }
            let after = try await change(before)
            if let s = opened() {
                guard s.edit.json == before.json else { continue } // 比较 JSON: 混进 NaN 时 == 永远不成立
                guard after != before else { return nil }
                s.accept(after)
                await s.flush()?.value
                return (before, after)
            }
            guard after != before else { return nil }
            let previous = saveChain
            let t = Task.detached(priority: .userInitiated) {
                await previous?.value
                guard try await Catalog.shared.edit(for: id) == before else { return false }
                try await Catalog.shared.saveEdit(after.isNeutral ? nil : after, for: [id])
                return true
            }
            saveChain = Task.detached { _ = await t.result }
            guard try await t.value else { continue }
            if let s = opened(), s.edit.json == before.json { s.accept(after) } // 写的同时刚好打开, 读到的是旧的
            return (before, after)
        }
    }
    private func accept(_ e: Edit) { if isEditing { update("rewrite") { $0 = e } } else { replace(e) } }

    /// 自动结果算好时可能已经切走, 甚至又打开了同一张; 那时不能再用这个会话里的旧编辑去写
    private func finish(_ key: String, _ change: @escaping (inout Edit) -> Void) async throws {
        guard closed else { update(key, change); return endGesture() }
        let r = try await Self.rewrite(assetID) { var e = $0; change(&e); return e }
        if let r { LibraryStore.shared.registerEditUndo(Self.titles[key] ?? "编辑", [(assetID, r.before)]) }
    }

    func resetEdit() { cropBase = nil; update("reset") { $0 = .neutral } }

    func binding<V>(_ path: WritableKeyPath<Edit, V>, key: String? = nil) -> Binding<V> {
        let key = key ?? "\(path.hashValue)"
        return Binding(get: { self.edit[keyPath: path] }, set: { v in self.update(key) { $0[keyPath: path] = v } })
    }

    // MARK: 保存

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            flush()
        }
    }

    @discardableResult
    func flush() -> Task<Void, Never>? {
        saveTask?.cancel()
        saveTask = nil
        guard isLoaded, edit != savedEdit else { return Self.saveChain }
        let (id, e, last, previous) = (assetID, edit, savedEdit, Self.saveChain)
        savedEdit = e
        let t = Task.detached(priority: .userInitiated) {
            await previous?.value
            do {
                try await Catalog.shared.saveEdit(e.isNeutral ? nil : e, for: [id])
            } catch {
                await MainActor.run {
                    if self.savedEdit == e { self.savedEdit = last } // 没写进去: 下次保存、切走或退出时再试
                    LibraryStore.shared.present(error)
                }
            }
        }
        Self.saveChain = t
        return t
    }

    /// 退出前同步等待落盘。保存任务不依赖主线程, 所以可以阻塞; 超时兜底防止退不出去。
    /// 刚离开单张视图时会话已关闭, 但保存可能还在进行, 所以没有当前会话也要等
    static func flushBlocking() {
        LibraryStore.shared.finishChanges(within: 3)
        guard let t = current?.flush() ?? saveChain else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached { await t.value; done.signal() }
        _ = done.wait(timeout: .now() + 3)
    }

    // MARK: 渲染

    var showsFrame: Bool { isEditing && tab == .crop }

    /// 当前画布对应的几何: 裁剪界面显示整个画幅, 其余显示裁剪结果
    var geometry: Geometry {
        var c = edit.crop
        if showsFrame { (c.x, c.y, c.w, c.h) = (0, 0, 1, 1) }
        return Geometry(source: sourceSize == .zero ? CGSize(width: 3, height: 2) : sourceSize, crop: c)
    }

    private var padding: CGFloat { showsFrame ? 44 : isEditing ? 20 : 0 }
    private var fitScale: CGFloat {
        let o = geometry.output
        return max(1e-6, min((viewSize.width - padding * 2) / o.width, (viewSize.height - padding * 2) / o.height))
    }
    /// 100% 时一个图像像素对应一个屏幕像素
    var actualZoom: CGFloat { max(1, 1 / backingScale / fitScale) }
    var percent: Int { Int((fitScale * zoom * backingScale * 100).rounded()) }

    /// 整幅画面在视图中的位置 (点, 左上原点), 放大后会超出视图
    var imageRect: CGRect {
        let o = geometry.output
        let k = fitScale * zoom
        let (w, h) = (o.width * k, o.height * k)
        func origin(_ size: CGFloat, _ view: CGFloat, _ c: CGFloat) -> CGFloat {
            size <= view ? (view - size) / 2 : min(0, max(view - size, view / 2 - c * size))
        }
        return CGRect(x: origin(w, viewSize.width, center.x), y: origin(h, viewSize.height, center.y), width: w, height: h)
    }

    func toSource(_ p: CGPoint) -> CGPoint { toOutput(p).applying(geometry.outputToSource) }
    func toOutput(_ p: CGPoint) -> CGPoint {
        let r = imageRect
        return CGPoint(x: (p.x - r.minX) / r.width, y: (p.y - r.minY) / r.height)
    }
    func toView(source p: CGPoint) -> CGPoint {
        let o = p.applying(geometry.sourceToOutput)
        let r = imageRect
        return CGPoint(x: r.minX + o.x * r.width, y: r.minY + o.y * r.height)
    }
    /// 相对原图长边的半径 → 视图点数
    func viewRadius(_ r: Float) -> CGFloat { CGFloat(r) * max(sourceSize.width, sourceSize.height) * fitScale * zoom }

    func resize(_ size: CGSize, scale: CGFloat) {
        guard size != viewSize || scale != backingScale else { return }
        viewSize = size
        backingScale = scale
        requestRender()
    }

    func lutChanged(_ name: String) { if edit.lut?.name == name { requestRender() } }

    func requestRender() {
        redraw() // 先用旧帧跟手
        renderDirty = true
        guard inFlight < 2 else { return }
        inFlight += 1
        Task { await renderLoop() }
    }

    /// 最多两帧在途, 省掉「等 GPU 完成再编码下一帧」的空档; 期间的新请求合并, 只渲染最新状态。
    private func renderLoop() async {
        defer { inFlight -= 1 }
        while renderDirty, !closed {
            renderDirty = false
            guard let proxy = source, viewSize.width > 1, viewSize.height > 1 else { return }
            let r = imageRect
            let visible = r.intersection(CGRect(origin: .zero, size: viewSize))
            guard !visible.isNull, visible.width > 0.5, visible.height > 0.5 else { return }
            let viewport = CGRect(x: (visible.minX - r.minX) / r.width, y: (visible.minY - r.minY) / r.height, width: visible.width / r.width, height: visible.height / r.height)
            let size = CGSize(width: max(1, (visible.width * backingScale).rounded()), height: max(1, (visible.height * backingScale).rounded()))
            let frameMode = showsFrame
            var e = edit
            if isComparing { e = .neutral; e.crop = edit.crop }
            let needsFull = wantsFull
            if needsFull { loadFull() }
            let s = needsFull ? fullSource ?? proxy : proxy
            let started = ProcessInfo.processInfo.systemUptime
            submitted += 1
            let ticket = submitted
            do {
                let out = try await Renderer.shared.render(s, edit: e, viewport: viewport, size: size, showFrame: frameMode, histogram: isEditing)
                guard !closed else { return }
                // 旧帧晚到时丢弃, 画面不会倒退
                guard ticket > shown else { continue }
                shown = ticket
                frame = Frame(texture: out.texture, viewport: viewport, showFrame: frameMode)
                renderedFrames += 1
                if !hasFrame { hasFrame = true }
                if placeholder != nil { placeholder = nil }
                // 拖动时每秒更新约 12 次就够看, 每帧重画直方图会拖慢滑块
                let now = ProcessInfo.processInfo.systemUptime
                renderMilliseconds = (now - started) * 1000
                if let h = out.histogram, !renderDirty || now - histogramTime > 0.08 { histogram = h; histogramTime = now }
                gpuMilliseconds = out.gpuMilliseconds
                redraw()
            } catch is CancellationError {
            } catch {
                LibraryStore.shared.present(error)
                return
            }
        }
    }

    // MARK: 解码

    private var wantsFull: Bool {
        guard let s = source, zoom > 1 else { return false }
        let full = max(sourceSize.width, sourceSize.height)
        let proxy = CGFloat(max(s.texture.width, s.texture.height))
        return proxy < full * 0.98 && fitScale * zoom * backingScale * full > proxy * 1.1
    }

    private func loadFull() {
        guard fullSource == nil, fullTask == nil, let path = detail?.path else { return }
        isDecoding = true
        let e = edit
        fullTask = Task {
            defer { isDecoding = false; fullTask = nil }
            guard let s = try? await RawDecoder.shared.source(id: assetID, path: path, edit: e, maxPixel: nil), !Task.isCancelled else { return }
            guard e.denoise == edit.denoise else { return requestRender() }
            s.faces = source?.faces ?? s.faces
            s.masks = source?.masks ?? s.masks
            s.relief = source?.relief ?? s.relief
            fullSource = s
            requestRender()
        }
    }

    /// 降噪在 RAW 解码阶段完成, 停手 300ms 后再重新解码
    private func redecode() {
        decodeTask?.cancel()
        guard let path = detail?.path else { return }
        decodeTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            isDecoding = true
            defer { isDecoding = false }
            if let s = try? await RawDecoder.shared.source(id: assetID, path: path, edit: edit, maxPixel: proxyPixels), !Task.isCancelled {
                fullSource = nil
                adopt(s)
            }
        }
    }

    private var needsPeople: Bool {
        !edit.beauty.isNeutral || edit.lighting.needsRelief || edit.masks.contains { $0.kind.needsAnalysis }
    }

    private var retouchReady = false
    var isPeopleReady: Bool { retouchReady }

    private func ensureRetouch() {
        guard !retouchReady, retouchTask == nil, source != nil else { return }
        retouchTask = Task { await prepareRetouch(); retouchTask = nil }
    }

    /// Vision 只跑一次, 结果同时给代理图和全尺寸图用
    private func prepareRetouch() async {
        guard !retouchReady, let s = source else { return }
        busy = "正在识别人物…"
        await RawDecoder.shared.prepareRetouch(s, id: assetID)
        await RawDecoder.shared.prepareRelief(s, id: assetID)
        busy = nil
        guard !Task.isCancelled else { return }
        retouchReady = true
        hasPeople = !s.faces.isEmpty
        hasMoreFaces = s.hasMoreFaces
        hasSubject = s.containsSubject
        for t in [source, fullSource].compactMap({ $0 }) where t !== s {
            (t.faces, t.hasMoreFaces) = (s.faces, s.hasMoreFaces)
            t.masks = s.masks
            t.relief = s.relief
        }
        requestRender()
    }

    // MARK: 缩放与平移

    func setZoom(_ z: CGFloat, at p: CGPoint? = nil) {
        guard !showsFrame else { return }
        let p = p ?? CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
        let anchor = toOutput(p)
        zoom = min(max(1, z), max(actualZoom * 8, 8))
        // 让光标下的像素保持不动
        let o = geometry.output
        let k = fitScale * zoom
        center = CGPoint(x: anchor.x + (viewSize.width / 2 - p.x) / (o.width * k), y: anchor.y + (viewSize.height / 2 - p.y) / (o.height * k))
        clampCenter()
        if zoom == 1 { fullTask?.cancel(); fullSource = nil }
        requestRender()
    }

    func toggleZoom(at p: CGPoint? = nil) { setZoom(zoom > 1.01 ? 1 : max(actualZoom, 2), at: p) }

    func pan(by d: CGSize) {
        guard zoom > 1 else { return }
        let r = imageRect
        center.x -= d.width / r.width
        center.y -= d.height / r.height
        clampCenter()
        requestRender()
    }

    private func clampCenter() {
        let o = geometry.output
        let k = fitScale * zoom
        func c(_ v: CGFloat, _ size: CGFloat, _ view: CGFloat) -> CGFloat {
            let half = min(0.5, view / 2 / size)
            return min(max(v, half), 1 - half)
        }
        center = CGPoint(x: c(center.x, o.width * k, viewSize.width), y: c(center.y, o.height * k, viewSize.height))
    }

    private func tabChanged() {
        if !isEditing || tab != .portrait { tool = .pan }
        if !isEditing || tab != .adjust { selectedMask = nil }
        if !isEditing || tab != .light { selectedLight = nil }
        if showsFrame { zoom = 1; center = CGPoint(x: 0.5, y: 0.5) }
        if isEditing, source != nil {
            if tab == .portrait || tab == .light { ensureRetouch() }
            if tab == .film { refreshFilmPreviews() }
            analyzeIfNeeded()
        }
        requestRender()
    }

    // MARK: 自动

    private func analyzeIfNeeded() {
        guard report == nil, let s = source else { return }
        Task { if let r = try? await AutoAdjust.analyze(s, id: assetID) { report = r } }
    }

    func setComparing(_ on: Bool) {
        guard on != isComparing else { return }
        isComparing = on
        requestRender()
    }
    func toggleCompare() { setComparing(!isComparing) }

    private func run(_ title: String, _ work: @escaping @MainActor (RenderSource) async throws -> Void) {
        guard isLoaded, busy == nil, let s = source else { return }
        busy = title
        Task {
            defer { busy = nil }
            do { try await work(s) } catch { LibraryStore.shared.present(error) }
        }
    }

    func autoAdjust() {
        run("自动调整…") { [self] s in
            let r = try await AutoAdjust.analyze(s, id: assetID)
            report = r
            try await finish("auto") { $0.merge(r.tone) }
        }
    }

    func autoBeauty() {
        run("分析皮肤…") { [self] _ in
            await prepareRetouch()
            guard let s = source else { return }
            let r = try await AutoAdjust.analyze(s, id: assetID)
            report = r
            guard let b = r.beauty else { return LibraryStore.shared.present(EditorMessage("没有找到清晰的人脸")) }
            try await finish("autoBeauty") { $0.beauty = b.scaled(BeautyLevel.current) }
        }
    }

    func matchLook(to url: URL) {
        run("正在追色…") { [self] s in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            // 参考图不在图库中, 用负 id 避免与真实照片共用解码缓存
            let id = -Int64(truncatingIfNeeded: url.path.hashValue & 0x7fff_ffff) - 1
            let ref = try await RawDecoder.shared.source(id: id, path: url.path, edit: .neutral, maxPixel: 1024)
            let m = try await AutoAdjust.match(s, to: ref)
            try await finish("match") { $0.merge(m) }
        }
    }

    // MARK: 复制与同步

    func copyEdit() { LibraryStore.shared.copiedEdit = edit }
    func pasteEdit() {
        guard let c = LibraryStore.shared.copiedEdit else { return }
        update("paste") { $0 = $0.applyingLook(of: c) }
        endGesture()
    }

    var syncTargets: [Int64] { LibraryStore.shared.selection.filter { $0 != assetID }.sorted() }

    /// 同步影调/胶片/美颜到其他所选照片; 裁剪、液化、祛瑕按各自照片保留。
    func syncToSelection() {
        let (ids, look) = (syncTargets, edit)
        guard !ids.isEmpty else { return }
        busy = "正在同步 \(ids.count) 张…"
        Task {
            defer { busy = nil }
            await Self.waitForSaves()
            var done: [(id: Int64, before: Edit, after: Edit)] = []
            var failed: [Error] = []
            for id in ids {
                do {
                    if let r = try await Self.rewrite(id, { $0.applyingLook(of: look) }) { done.append((id, r.before, r.after)) }
                } catch { failed.append(error) }
            }
            if let e = CatalogError(failed) { LibraryStore.shared.present(e) }
            guard !done.isEmpty else { return }
            // 中途失败时, 已改动的部分也能撤销
            guard isEditing, !closed else { return LibraryStore.shared.registerEditUndo("同步编辑", done.map { ($0.id, $0.before) }) }
            undoStack.append(Step(edit: edit, synced: done))
            redoStack = []
            endGesture()
            (canUndo, canRedo) = (true, false)
        }
    }

    // MARK: 胶片预览

    /// 用独立的小尺寸源渲染, 不冲掉主画面的中间结果缓存
    func refreshFilmPreviews() {
        guard let path = detail?.path, isLoaded else { return }
        var base = edit
        base.film = nil
        base.lut = nil
        base.strokes = []
        base.spots = []
        base.beauty = .neutral
        base.masks = []
        base.lighting = .neutral
        base.noise = 0
        base.colorNoise = 0
        if base.hashValue != previewKey {
            previewKey = base.hashValue
            previewTask?.cancel()
            previewTask = Task {
                if await !renderPreviews(path, base, FilmCatalog.films.map(Self.defaultLook), { filmPreviews[$0] = $1 }) { previewKey = nil }
            }
        }
        // 推荐条目另用推荐的相纸与曝光, 与点选后的画面一致
        let picks = (report?.films ?? []).prefix(3).compactMap { p in FilmCatalog.profile(p.film).map { pickLook($0, p) } }
        var h = Hasher()
        h.combine(base)
        h.combine(picks)
        let key = h.finalize()
        guard !picks.isEmpty, key != pickKey else { return }
        pickKey = key
        pickTask?.cancel()
        pickTask = Task {
            if await !renderPreviews(path, base, picks, { pickPreviews[$0] = $1 }) { pickKey = nil }
        }
    }

    /// 返回 false = 解码失败, 下次要重试
    private func renderPreviews(_ path: String, _ base: Edit, _ looks: [Edit.FilmLook], _ show: (String, CGImage) -> Void) async -> Bool {
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled, let s = try? await RawDecoder.shared.source(id: assetID, path: path, edit: base, maxPixel: 512) else { return Task.isCancelled }
        let out = Geometry(source: s.fullSize, crop: base.crop).output
        let k = 320 / max(out.width, out.height)
        let size = CGSize(width: max(1, (out.width * k).rounded()), height: max(1, (out.height * k).rounded()))
        for look in looks {
            guard !Task.isCancelled else { return true }
            var e = base
            e.film = look
            if let o = try? await Renderer.shared.render(s, edit: e, viewport: CGRect(x: 0, y: 0, width: 1, height: 1), size: size, showFrame: false, histogram: false),
               let image = await TexturePresenter.shared.image(o.texture), !Task.isCancelled {
                show(look.film, image)
            }
        }
        return true
    }

    /// 点选推荐后会得到的胶片设置, 须与 chooseFilm 一致 (testPickPreviewUsesRecommendedLook 对照)
    private func pickLook(_ f: FilmProfile, _ p: AutoAdjust.FilmPick) -> Edit.FilmLook {
        var l = Self.defaultLook(f)
        if let old = edit.film {
            (l.grain, l.halation, l.format, l.couplers, l.amount) = (old.grain, old.halation, old.format, old.couplers, old.amount)
            (l.output, l.scanner, l.push) = (old.output, old.scanner, f.clampedPush(old.push))
            if old.emulsion < l.emulsion, abs(old.grain - 2.24) < 0.001 { l.grain = 1 }
        }
        (l.paper, l.filmEV) = (p.paper, Float(p.filmEV))
        return l
    }

    static func defaultLook(_ f: FilmProfile) -> Edit.FilmLook {
        var l = Edit.FilmLook()
        l.film = f.id
        l.paper = f.positive ? nil : f.targetPrint ?? FilmCatalog.papers.first?.id
        return l
    }

    func chooseFilm(_ f: FilmProfile, pick: AutoAdjust.FilmPick? = nil) {
        update("film") { e in
            var l = Self.defaultLook(f)
            if let old = e.film { // 保留与片种无关的质感设置
                (l.grain, l.halation, l.format, l.couplers, l.amount) = (old.grain, old.halation, old.format, old.couplers, old.amount)
                (l.output, l.scanner, l.push) = (old.output, old.scanner, f.clampedPush(old.push))
                // 旧版默认颗粒换算后是 2.24, 不是用户调的, 换新胶片时回到默认
                if old.emulsion < l.emulsion, abs(old.grain - 2.24) < 0.001 { l.grain = 1 }
            }
            if let pick { (l.paper, l.filmEV) = (pick.paper, Float(pick.filmEV)) }
            e.film = l
        }
        endGesture()
    }

    // MARK: 画布手势

    func beginStroke(at p: CGPoint) {
        guard hasSource else { return } // 没有尺寸时换算出的坐标是 NaN
        let s = toSource(p)
        switch tool {
        case .liquify:
            endGesture()
            update("stroke") { $0.strokes.append(.init(tool: brush, radius: brushRadius, strength: brushStrength, points: [Float(s.x), Float(s.y)])) }
        case .heal:
            guard (0...1).contains(s.x), (0...1).contains(s.y) else { return }
            endGesture()
            // 默认向画面中心一侧取样; 用户可拖动取样圈
            let aspect = sourceSize.width / sourceSize.height
            let long = max(aspect, 1)
            let d = CGFloat(healRadius) * long * 2.6 * (s.x < 0.5 ? 1 : -1)
            update("spot") { $0.spots.append(.init(x: Float(s.x), y: Float(s.y), radius: healRadius, sourceX: Float(s.x + d / aspect), sourceY: Float(s.y))) }
            selectedSpot = edit.spots.count - 1
            endGesture()
        case .pan: break
        }
    }

    func continueStroke(to p: CGPoint) {
        guard hasSource, tool == .liquify, let last = edit.strokes.last?.points, last.count >= 2 else { return }
        let s = toSource(p)
        let previous = toView(source: CGPoint(x: CGFloat(last[last.count - 2]), y: CGFloat(last[last.count - 1])))
        // 按半径比例抽稀, 长笔画也不会让 JSON 和重放失控
        guard hypot(p.x - previous.x, p.y - previous.y) > max(2, viewRadius(brushRadius) * 0.12) else { return }
        update("stroke") { $0.strokes[$0.strokes.count - 1].points += [Float(s.x), Float(s.y)] }
    }

    func endStroke() { endGesture() }

    /// 删除键: 选中的祛瑕点或蒙版
    func deleteSelection() -> Bool {
        if let i = selectedSpot, tab == .portrait, edit.spots.indices.contains(i) {
            selectedSpot = nil
            update("deleteSpot") { $0.spots.remove(at: i) }
        } else if let m = selectedMask {
            selectedMask = nil
            update("deleteMask") { $0.masks.removeAll { $0.id == m } }
        } else if let l = selectedLight {
            deleteLight(l)
        } else { return false }
        endGesture()
        return true
    }

    /// 着色器一次最多处理这么多蒙版, 再多的不会生效
    static let maxMasks = Int(DF_MAX_LOCALS)
    static let maxFaces = Int(DF_MAX_FACES)

    func addMask(_ kind: Edit.LocalMask.Kind) {
        guard edit.masks.count < Self.maxMasks else { return LibraryStore.shared.present(EditorMessage("一张照片最多 \(Self.maxMasks) 个局部蒙版。删掉不用的再添加。")) }
        var m = Edit.LocalMask()
        m.kind = kind
        switch kind {
        case .linear: // 从画面上缘过渡到中部, 换算到原图坐标以适应旋转
            let (a, b) = (CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.5, y: 0.1))
            let t = geometry.outputToSource
            let (p, q) = (a.applying(t), b.applying(t))
            (m.ax, m.ay, m.bx, m.by) = (Float(p.x), Float(p.y), Float(q.x), Float(q.y))
        case .radial:
            let c = CGPoint(x: 0.5, y: 0.5).applying(geometry.outputToSource)
            let long = max(sourceSize.width, sourceSize.height)
            (m.ax, m.ay) = (Float(c.x), Float(c.y))
            (m.bx, m.by) = (Float(0.18 * long / max(1, sourceSize.width)), Float(0.18 * long / max(1, sourceSize.height)))
        default: break
        }
        update("addMask") { $0.masks.append(m) }
        endGesture()
        selectedMask = m.id
    }

    func scaleBrush(_ k: Float) {
        if tool == .heal { healRadius = min(max(healRadius * k, 0.002), 0.08) } else { brushRadius = min(max(brushRadius * k, 0.005), 0.4) }
    }

    // MARK: 裁剪

    private func isValid(_ c: Edit.Crop) -> Bool {
        guard c.w > 0.02, c.h > 0.02, c.x >= -1e-4, c.y >= -1e-4, c.x + c.w <= 1.0001, c.y + c.h <= 1.0001 else { return false }
        if c.angle == 0 { return true }
        let t = Geometry(source: sourceSize, crop: c).outputToSource
        return [(0, 0), (1, 0), (0, 1), (1, 1)].allSatisfy { x, y in
            let p = CGPoint(x: x, y: y).applying(t)
            return (-0.001...1.001).contains(p.x) && (-0.001...1.001).contains(p.y)
        }
    }

    /// 用户直接拖动裁剪框: 越界时停在最后的有效位置
    func setCropRect(_ rect: CGRect) {
        var new = edit.crop
        (new.x, new.y, new.w, new.h) = (Float(rect.minX), Float(rect.minY), Float(rect.width), Float(rect.height))
        let old = edit.crop
        if !isValid(new) {
            var (lo, hi) = (Float(0), Float(1))
            func mix(_ t: Float) -> Edit.Crop {
                var c = old
                c.x += (new.x - old.x) * t; c.y += (new.y - old.y) * t
                c.w += (new.w - old.w) * t; c.h += (new.h - old.h) * t
                return c
            }
            for _ in 0..<12 {
                let m = (lo + hi) / 2
                if isValid(mix(m)) { lo = m } else { hi = m }
            }
            new = mix(lo)
        }
        cropBase = new
        update("cropRect") { $0.crop = new }
    }

    /// 拉直: 以拉直前的裁剪框为基准缩到不露空白角, 角度调回时框也恢复
    func setAngle(_ a: Float) {
        var c = cropBase ?? edit.crop
        if cropBase == nil { cropBase = c }
        c.angle = min(max(a, -45), 45)
        if !isValid(c) {
            let base = c
            var (lo, hi) = (Float(0.05), Float(1))
            func scaled(_ k: Float) -> Edit.Crop {
                var s = base
                (s.w, s.h) = (base.w * k, base.h * k)
                // 缩小同时向画面中心靠拢, 保证总能找到有效解
                let cx = base.x + base.w / 2, cy = base.y + base.h / 2
                (s.x, s.y) = (0.5 + (cx - 0.5) * k - s.w / 2, 0.5 + (cy - 0.5) * k - s.h / 2)
                return s
            }
            for _ in 0..<14 {
                let m = (lo + hi) / 2
                if isValid(scaled(m)) { lo = m } else { hi = m }
            }
            c = scaled(lo)
        }
        update("angle") { $0.crop = c }
    }

    func setAspect(_ r: CGFloat?) {
        guard hasSource || r == nil else { return }
        cropAspect = r
        guard r != nil else { return }
        let c = Geometry.inscribed(source: sourceSize, crop: edit.crop, aspect: r)
        cropBase = c
        update("aspect") { $0.crop = c }
        endGesture()
    }

    func rotate(clockwise: Bool = true) {
        var c = edit.crop
        for _ in 0..<(clockwise ? 1 : 3) {
            (c.x, c.y, c.w, c.h) = (1 - c.y - c.h, c.x, c.h, c.w)
            c.turns = (c.turns + 1) % 4
        }
        if let a = cropAspect { cropAspect = 1 / a }
        cropBase = c
        update("rotate") { $0.crop = c }
        endGesture()
    }

    /// 镜像的是眼前的画面, 所以角度和旋转方向也要跟着取反
    func flip() {
        var c = edit.crop
        c.flipped.toggle()
        c.turns = (4 - c.turns) % 4
        c.angle = -c.angle
        c.x = 1 - c.x - c.w
        cropBase = c
        update("flip") { $0.crop = c }
        endGesture()
    }

    func resetCrop() {
        cropBase = nil
        cropAspect = nil
        update("resetCrop") { $0.crop = .init() }
        endGesture()
    }
}

extension Edit.LocalMask.Kind {
    var title: String {
        switch self {
        case .subject: "主体"
        case .background: "背景"
        case .person: "人物"
        case .skin: "皮肤"
        case .sky: "天空"
        case .linear: "线性渐变"
        case .radial: "径向渐变"
        }
    }
    var symbol: String {
        switch self {
        case .subject: "person.and.background.dotted"
        case .background: "square.dashed"
        case .person: "person.fill"
        case .skin: "face.smiling"
        case .sky: "cloud.sun"
        case .linear: "square.lefthalf.filled"
        case .radial: "circle.dashed"
        }
    }
    /// 需要 Vision 或 RAW 内嵌蒙版
    var needsAnalysis: Bool { self != .linear && self != .radial }
}

struct EditorMessage: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}
