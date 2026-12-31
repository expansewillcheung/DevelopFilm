import AppKit
import SwiftUI

/// 十万张级别的照片网格。布局是纯算术 (O(可见数)), 单元格直接用 CALayer 显示 CGImage。
struct PhotoGrid: NSViewRepresentable {
    let revision: Int
    let selection: Set<Int64>
    let focused: Int64?
    let size: Double
    let newAlbum: () -> Void
    let delete: () -> Void

    /// 打开单张再返回时复用同一个网格: 不必重建可见单元格, 滚动位置也原样保留
    private static let shared = Coordinator()
    func makeCoordinator() -> Coordinator { Self.shared }

    func makeNSView(context: Context) -> NSScrollView {
        let c = context.coordinator
        if let s = c.scroll { return s }
        let view = GridView()
        view.collectionViewLayout = c.layout
        view.register(PhotoItem.self, forItemWithIdentifier: PhotoItem.id)
        view.isSelectable = true
        view.allowsMultipleSelection = true
        view.allowsEmptySelection = true
        view.backgroundColors = [.clear]
        view.dataSource = c
        view.delegate = c
        view.prefetchDataSource = c
        view.setDraggingSourceOperationMask(.copy, forLocal: false)
        view.setDraggingSourceOperationMask([.copy, .link, .generic], forLocal: true)
        view.setAccessibilityLabel("照片网格")
        view.coordinator = c
        c.view = view

        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = true
        c.scroll = scroll
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (context.coordinator.newAlbum, context.coordinator.delete) = (newAlbum, delete)
        context.coordinator.update(revision: revision, selection: selection, focused: focused, size: size)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) { coordinator.cancelPrefetch() }

    // MARK: -

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate, NSCollectionViewPrefetching {
        let layout = UniformGridLayout()
        weak var view: GridView?
        var scroll: NSScrollView?
        var newAlbum: () -> Void = {}
        var delete: () -> Void = {}
        private var cells: [AssetCell] = []
        private var revision = -1
        private var selection: Set<Int64> = []
        private var focused: Int64?
        private var prefetches: [Int64: Task<Void, Never>] = [:]
        private var pathTasks: [Int64: Task<Void, Never>] = [:]
        /// 拖出文件要同步给出路径, 选中时提前查好
        private var paths: [Int64: String] = [:]
        private var store: LibraryStore { .shared }

        func update(revision: Int, selection: Set<Int64>, focused: Int64?, size: Double) {
            guard let view else { return }
            if layout.target != size { resize(to: size, in: view) }
            if revision != self.revision {
                let first = self.revision < 0
                self.revision = revision
                let new = store.cells
                let same = new.count == cells.count && zip(new, cells).allSatisfy { $0.id == $1.id }
                cells = new
                if same {
                    for case let item as PhotoItem in view.visibleItems() {
                        if let p = view.indexPath(for: item), cells.indices.contains(p.item) { item.show(cells[p.item], pixel: pixel) }
                    }
                } else {
                    cancelPrefetch()
                    view.reloadData()
                    view.selectionIndexPaths = indexPaths(selection)
                    self.selection = selection
                }
                if first, let i = store.index(focused) {
                    // 从单张返回时回到原来的位置
                    self.focused = focused
                    DispatchQueue.main.async { [weak view] in view?.scrollToItems(at: [IndexPath(item: i, section: 0)], scrollPosition: .centeredVertically) }
                }
            }
            if selection != self.selection {
                self.selection = selection
                view.selectionIndexPaths = indexPaths(selection)
            }
            if focused != self.focused {
                self.focused = focused
                if let i = store.index(focused) { view.scrollToItems(at: [IndexPath(item: i, section: 0)], scrollPosition: .nearestHorizontalEdge) }
            }
        }

        private func indexPaths(_ ids: Set<Int64>) -> Set<IndexPath> {
            Set(ids.compactMap { store.index($0) }.map { IndexPath(item: $0, section: 0) })
        }

        /// 缩放时让画面中央的照片保持不动
        private func resize(to size: Double, in view: GridView) {
            let visible = view.visibleRect
            let anchor = layout.index(at: CGPoint(x: visible.midX, y: visible.midY))
            let offset = anchor.map { layout.frame($0).midY - visible.minY }
            layout.target = size
            layout.invalidateLayout()
            view.layoutSubtreeIfNeeded()
            if let anchor, let offset, visible.minY > 1 {
                view.scroll(CGPoint(x: 0, y: max(0, layout.frame(anchor).midY - offset)))
            }
            for case let item as PhotoItem in view.visibleItems() { item.reload(pixel: pixel) }
        }

        private var pixel: Int { layout.side * (view?.window?.backingScaleFactor ?? 2) > 300 ? 512 : 256 }

        // MARK: 数据源

        func collectionView(_ view: NSCollectionView, numberOfItemsInSection section: Int) -> Int { cells.count }

        func collectionView(_ view: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
            let item = view.makeItem(withIdentifier: PhotoItem.id, for: path)
            if let item = item as? PhotoItem, cells.indices.contains(path.item) { item.show(cells[path.item], pixel: pixel) }
            return item
        }

        func collectionView(_ view: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt path: IndexPath) {
            (item as? PhotoItem)?.cancel()
        }

        func collectionView(_ view: NSCollectionView, prefetchItemsAt paths: [IndexPath]) {
            let px = pixel
            for p in paths where cells.indices.contains(p.item) {
                let c = cells[p.item]
                guard prefetches[c.id] == nil, ThumbnailService.shared.cached(id: c.id, version: c.version, pixel: px) == nil else { continue }
                prefetches[c.id] = Task(priority: .utility) { [weak self] in
                    _ = await ThumbnailService.shared.image(id: c.id, version: c.version, isEdited: c.isEdited, pixel: px)
                    if !Task.isCancelled { self?.prefetches[c.id] = nil }
                }
            }
        }

        func collectionView(_ view: NSCollectionView, cancelPrefetchingForItemsAt paths: [IndexPath]) {
            for p in paths where cells.indices.contains(p.item) { prefetches.removeValue(forKey: cells[p.item].id)?.cancel() }
        }

        func cancelPrefetch() {
            prefetches.values.forEach { $0.cancel() }
            prefetches = [:]
        }

        // MARK: 选择

        func collectionView(_ view: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) {
            push(view, focus: paths.count == 1 ? paths.first : nil)
        }
        func collectionView(_ view: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) { push(view, focus: nil) }

        private func push(_ view: NSCollectionView, focus: IndexPath?) {
            selection = Set(view.selectionIndexPaths.lazy.filter { $0.item < self.cells.count }.map { self.cells[$0.item].id })
            if let focus, cells.indices.contains(focus.item) {
                focused = cells[focus.item].id
            } else if let f = focused, selection.contains(f) {
            } else {
                focused = view.selectionIndexPaths.min().flatMap { cells.indices.contains($0.item) ? cells[$0.item].id : nil }
            }
            if store.selection != selection { store.selection = selection }
            if store.focused != focused { store.focused = focused }
            loadPaths()
        }

        // MARK: 拖出原文件

        private func loadPaths() {
            for id in selection.prefix(500) where paths[id] == nil && pathTasks[id] == nil {
                pathTasks[id] = Task {
                    if let d = try? await Catalog.shared.detail(id) { paths[id] = d.path }
                    pathTasks[id] = nil
                }
            }
        }

        func collectionView(_ view: NSCollectionView, pasteboardWriterForItemAt path: IndexPath) -> (any NSPasteboardWriting)? {
            guard cells.indices.contains(path.item) else { return nil }
            let id = cells[path.item].id
            if let p = paths[id] { return NSURL(fileURLWithPath: p) }
            // 路径还没查到: 仍可拖到侧栏相簿
            let item = NSPasteboardItem()
            item.setString(String(id), forType: .init("local.developfilm.asset"))
            return item
        }

        func collectionView(_ view: NSCollectionView, draggingSession: NSDraggingSession, willBeginAt point: NSPoint, forItemsAt paths: Set<IndexPath>) {
            store.draggedIDs = paths.sorted().compactMap { cells.indices.contains($0.item) ? cells[$0.item].id : nil }
        }
        func collectionView(_ view: NSCollectionView, draggingSession: NSDraggingSession, endedAt point: NSPoint, dragOperation: NSDragOperation) {
            // 放下的回调可能晚于这里一拍
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { LibraryStore.shared.draggedIDs = [] }
        }

        // MARK: 打开与菜单

        func open(_ index: Int) {
            guard cells.indices.contains(index) else { return }
            store.openAsset = cells[index].id
        }

        /// 打开、编辑、拷贝编辑等只对一张起作用的命令以焦点为准: 右键点在哪张就是哪张, 选区不变
        func focus(_ index: Int) {
            guard cells.indices.contains(index) else { return }
            focused = cells[index].id
            if store.focused != focused { store.focused = focused }
        }

        func menu() -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            // 快捷键与菜单栏一致。这个菜单不在菜单栏里, 收起时不响应按键, 不会执行两次
            func add(_ title: String, _ symbol: String, to m: NSMenu? = nil, key: String = "", _ modifiers: NSEvent.ModifierFlags = .command, enabled: Bool = true, _ action: @escaping @MainActor () -> Void) {
                let i = ActionItem(title: title, handler: action)
                (i.keyEquivalent, i.keyEquivalentModifierMask, i.isEnabled) = (key, modifiers, enabled)
                i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                (m ?? menu).addItem(i)
            }
            func submenu(_ title: String, _ symbol: String) -> NSMenu {
                let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                let m = NSMenu()
                i.submenu = m
                menu.addItem(i)
                return m
            }
            let s = store
            if s.filter.scope == .trash {
                add("恢复", "arrow.uturn.backward") { s.trash(restore: true) }
                add("在访达中显示", "folder", key: "r", [.command, .shift]) { s.revealInFinder() }
                menu.addItem(.separator())
                add("删除…", "trash.slash") { [weak self] in self?.delete() }
                return menu
            }
            let chosen = s.targets.compactMap { s.cell($0) }
            let idle = s.batch == nil // 批处理一次只能跑一个
            add("打开", "photo", key: "o") { if let f = s.focused { s.openAsset = f } }
            add("编辑", "slider.horizontal.3", key: "d") { if let f = s.focused { s.openAsset = f; s.isEditing = true } }
            menu.addItem(.separator())
            add("选中 (P)", "flag.fill") { s.mark(flag: .pick) }
            add("淘汰 (X)", "xmark") { s.mark(flag: .reject) }
            add("清除标记 (U)", "flag.slash") { s.mark(flag: Flag.none) }
            add("收藏 / 取消收藏 (F)", "heart") { s.toggleFavorite() }
            let rating = submenu("评分", "star")
            for n in 0...5 { add(n == 0 ? "无评分" : String(repeating: "★", count: n), n == 0 ? "star.slash" : "star.fill", to: rating) { s.mark(rating: n) } }
            add("接受所选的 AI 建议", "sparkles", enabled: chosen.contains { $0.flag == .none && $0.suggestion != .none }) { s.acceptSuggestions(s.targets) }
            menu.addItem(.separator())
            let album = submenu("添加到相簿", "rectangle.stack.badge.plus")
            for a in s.albums { add(a.name, "rectangle.stack", to: album) { s.add(s.targets, toAlbum: a.id) } }
            if !s.albums.isEmpty { album.addItem(.separator()) }
            add("新建相簿…", "plus", to: album) { [weak self] in self?.newAlbum() }
            if case .album = s.filter.scope { add("从相簿移除", "rectangle.stack.badge.minus") { s.removeFromAlbum() } }
            if case .person = s.filter.scope { add("不是此人, 移出", "person.crop.circle.badge.minus") { s.removeFromPerson() } }
            add("更正人脸…", "person.crop.circle.badge.questionmark") { s.correctFaces() }
            menu.addItem(.separator())
            add("自动调整", "wand.and.stars", key: "e", enabled: idle) { s.autoAdjust(beauty: false) }
            add("自动美颜", "face.smiling", key: "b", [.command, .shift], enabled: idle) { s.autoAdjust(beauty: true) }
            add("拷贝编辑", "doc.on.doc", key: "c", [.command, .shift]) { s.copyEdit() }
            if s.copiedEdit != nil { add("粘贴编辑", "doc.on.clipboard", key: "v", [.command, .shift], enabled: idle) { s.pasteEdit() } }
            add("还原编辑", "arrow.counterclockwise", key: "r", [.command, .option], enabled: idle && chosen.contains { $0.isEdited }) { s.resetEdits() }
            menu.addItem(.separator())
            add("导出…", "square.and.arrow.up", key: "e", [.command, .shift]) { s.showExport = true }
            add("在访达中显示", "folder", key: "r", [.command, .shift]) { s.revealInFinder() }
            menu.addItem(.separator())
            add("移到废纸篓", "trash", key: "\u{8}") { s.trash() }
            return menu
        }
    }
}

private final class ActionItem: NSMenuItem {
    private let handler: @MainActor () -> Void
    init(title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    @objc private func run() { MainActor.assumeIsolated { handler() } }
}

final class GridView: NSCollectionView {
    weak var coordinator: PhotoGrid.Coordinator?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func magnify(with event: NSEvent) {
        LibraryStore.shared.gridSize *= 1 + event.magnification
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let p = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            coordinator?.open(p.item)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let p = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return nil }
        // 与访达一致: 右键点在选区外时先选中它
        if !selectionIndexPaths.contains(p) {
            selectionIndexPaths = [p]
            coordinator?.collectionView(self, didSelectItemsAt: [p])
        }
        coordinator?.focus(p.item)
        return coordinator?.menu()
    }
}

/// 等大网格: 所有位置可直接算出, 不为每个元素保存属性。
final class UniformGridLayout: NSCollectionViewLayout {
    var target: Double = 170
    private(set) var side: CGFloat = 170
    private var columns = 1
    private var count = 0
    private var width: CGFloat = 0
    private let gap: CGFloat = 10
    private let inset: CGFloat = 16

    override func prepare() {
        super.prepare()
        guard let view = collectionView else { return }
        count = view.numberOfSections > 0 ? view.numberOfItems(inSection: 0) : 0
        width = view.enclosingScrollView?.contentSize.width ?? view.bounds.width
        let usable = max(1, width - inset * 2)
        columns = max(1, Int((usable + gap) / (target + gap)))
        side = max(20, (usable - gap * CGFloat(columns - 1)) / CGFloat(columns))
    }

    private var rowHeight: CGFloat { side + gap }

    override var collectionViewContentSize: NSSize {
        NSSize(width: width, height: inset * 2 + CGFloat((count + columns - 1) / columns) * rowHeight)
    }

    func frame(_ i: Int) -> CGRect {
        CGRect(x: inset + CGFloat(i % columns) * (side + gap), y: inset + CGFloat(i / columns) * rowHeight, width: side, height: side)
    }

    func index(at p: CGPoint) -> Int? {
        guard count > 0 else { return nil }
        let row = max(0, Int((p.y - inset) / rowHeight)), col = min(columns - 1, max(0, Int((p.x - inset) / (side + gap))))
        return min(count - 1, row * columns + col)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        guard count > 0 else { return [] }
        let a = max(0, Int((rect.minY - inset) / rowHeight)) * columns
        let b = min(count, (max(0, Int((rect.maxY - inset) / rowHeight)) + 1) * columns)
        guard a < b else { return [] }
        return (a..<b).compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
    }

    override func layoutAttributesForItem(at path: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard path.item < count else { return nil }
        let a = NSCollectionViewLayoutAttributes(forItemWith: path)
        a.frame = frame(path.item)
        return a
    }

    override func shouldInvalidateLayout(forBoundsChange bounds: NSRect) -> Bool { bounds.width != width }
}

final class PhotoItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("photo")
    private var cell: AssetCell?
    private var pixel = 0
    private var task: Task<Void, Never>?
    private var content: PhotoItemView { view as! PhotoItemView }

    override func loadView() { view = PhotoItemView() }

    override var isSelected: Bool { didSet { content.isSelected = isSelected } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { content.isSelected = isSelected || highlightState == .forSelection } }

    func show(_ new: AssetCell, pixel: Int) {
        let sameImage = cell?.id == new.id && cell?.version == new.version && self.pixel == pixel && content.hasImage
        if cell?.id != new.id { (content.image, content.isUnreadable) = (nil, false) }
        cell = new
        self.pixel = pixel
        content.cell = new
        if !sameImage { load() }
    }

    func reload(pixel: Int) { if let cell { show(cell, pixel: pixel) } }

    func cancel() { task?.cancel() }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancel()
        cell = nil
        (content.image, content.isUnreadable) = (nil, false)
    }

    private func load() {
        task?.cancel()
        guard let cell else { return }
        if let image = ThumbnailService.shared.cached(id: cell.id, version: cell.version, pixel: pixel) {
            (content.image, content.isUnreadable) = (image, false)
            return
        }
        // 已有小图先顶上, 避免放大时闪白
        if pixel == 512, !content.hasImage { content.image = ThumbnailService.shared.cached(id: cell.id, version: cell.version, pixel: 256) }
        let px = pixel
        task = Task { [weak self] in
            let image = await ThumbnailService.shared.image(id: cell.id, version: cell.version, isEdited: cell.isEdited, pixel: px)
            guard !Task.isCancelled, let self, self.cell?.id == cell.id else { return }
            if let image { self.content.image = image }
            self.content.isUnreadable = !self.content.hasImage
        }
    }
}

/// 不接收点击, 点在图标上仍是点照片
private final class PassiveImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class PhotoItemView: NSView {
    private let photo = CALayer()
    private let ring = CALayer()
    private let badges = BadgeView()
    private var warning: NSImageView?

    var image: CGImage? { didSet { photo.contents = image; needsLayout = true } }
    var hasImage: Bool { image != nil }
    /// 读不到文件, 也没有缓存的缩略图
    var isUnreadable = false {
        didSet {
            guard isUnreadable != oldValue else { return }
            if isUnreadable, warning == nil {
                let v = PassiveImageView()
                v.image = NSImage(systemSymbolName: "photo.badge.exclamationmark", accessibilityDescription: nil)
                v.symbolConfiguration = .init(textStyle: .title1)
                v.contentTintColor = .secondaryLabelColor
                v.setAccessibilityElement(false)
                addSubview(v)
                warning = v
            }
            warning?.isHidden = !isUnreadable
            toolTip = isUnreadable ? "无法读取照片。请接上原来的硬盘, 或用「文件 › 查找丢失的照片…」。" : nil
            updateLabel()
            needsLayout = true
        }
    }
    var isSelected = false { didSet { if isSelected != oldValue { needsDisplay = true } } }
    var cell: AssetCell? {
        didSet {
            guard cell != oldValue, let cell else { return }
            badges.cell = cell
            photo.opacity = cell.flag == .reject ? 0.4 : 1
            needsLayout = true
            updateLabel()
        }
    }
    private func updateLabel() { setAccessibilityLabel(cell.map { Self.describe($0) + (isUnreadable ? ", 无法读取照片" : "") }) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        // 关掉隐式动画, 滚动复用时不出现淡入淡出
        let none = Dictionary(uniqueKeysWithValues: ["contents", "bounds", "position", "opacity", "borderColor", "hidden"].map { ($0, NSNull() as CAAction) })
        photo.actions = none
        ring.actions = none
        photo.contentsGravity = .resizeAspectFill
        photo.masksToBounds = true
        photo.cornerRadius = 4
        ring.cornerRadius = 7
        ring.borderWidth = 3
        layer?.addSublayer(photo)
        layer?.addSublayer(ring)
        addSubview(badges)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ring.borderColor = NSColor.controlAccentColor.cgColor
            photo.backgroundColor = NSColor.quaternarySystemFill.cgColor
        }
        ring.isHidden = !isSelected
    }

    override func layout() {
        super.layout()
        let info: CGFloat = bounds.width >= 110 ? 22 : 16
        let area = CGRect(x: 6, y: 6 + info, width: bounds.width - 12, height: bounds.height - 12 - info)
        // 照片按自身比例居中, 选中框贴着照片
        let aspect: CGFloat = if let image, image.height > 0 { CGFloat(image.width) / CGFloat(image.height) }
            else if let cell, cell.height > 0 { CGFloat(cell.width) / CGFloat(cell.height) } else { 1.5 }
        let w = min(area.width, area.height * aspect), h = w / aspect
        photo.frame = CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
        ring.frame = photo.frame.insetBy(dx: -4, dy: -4)
        warning?.frame = photo.frame
        photo.contentsScale = window?.backingScaleFactor ?? 2
        badges.frame = CGRect(x: 6, y: 0, width: bounds.width - 12, height: info)
    }

    static func describe(_ c: AssetCell) -> String {
        var parts = [c.taken.formatted(date: .long, time: .shortened), c.isRaw ? "RAW" : "照片"]
        if c.rating > 0 { parts.append("\(c.rating) 星") }
        switch c.flag {
        case .pick: parts.append("已选中")
        case .reject: parts.append("已淘汰")
        case .none: if c.suggestion != .none { parts.append(c.suggestion == .pick ? "AI 建议选中" : "AI 建议淘汰") }
        }
        if c.isFavorite { parts.append("已收藏") }
        if c.isEdited { parts.append("已编辑") }
        parts += IssueStyle.of(c.issues).map(\.title)
        return parts.joined(separator: ", ")
    }
}

/// 照片下方的信息条。人工标记是实心彩色, AI 建议是带虚线框的星芒, 一眼可分。
final class BadgeView: NSView {
    var cell: AssetCell? { didSet { if cell != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); needsDisplay = true }

    @MainActor private static var symbols: [String: NSImage] = [:]
    private static func symbol(_ name: String, _ color: NSColor, _ size: CGFloat) -> NSImage? {
        let key = "\(name)|\(color.description)|\(size)|\(NSAppearance.currentDrawing().name.rawValue)"
        if let s = symbols[key] { return s }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold).applying(.init(paletteColors: [color]))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        symbols[key] = image
        return image
    }

    override func draw(_ dirty: NSRect) {
        guard let c = cell else { return }
        let size: CGFloat = bounds.height >= 20 ? 11 : 9
        var (left, right) = (CGFloat(0), bounds.width)
        func put(_ name: String, _ color: NSColor, trailing: Bool = false) {
            guard let i = Self.symbol(name, color, size), right - left > i.size.width + 3 else { return }
            let x = trailing ? right - i.size.width : left
            i.draw(in: CGRect(x: x, y: (bounds.height - i.size.height) / 2, width: i.size.width, height: i.size.height))
            if trailing { right = x - 4 } else { left = x + i.size.width + 4 }
        }

        if c.flag == .pick { put("flag.fill", .systemGreen) }
        else if c.flag == .reject { put("xmark.circle.fill", .systemRed) }
        else if c.suggestion != .none {
            let start = left
            left += 4
            put("sparkles", .systemPurple)
            put(c.suggestion == .pick ? "flag" : "xmark", .systemPurple)
            let box = NSBezierPath(roundedRect: CGRect(x: start + 0.5, y: 1.5, width: left - start, height: bounds.height - 3), xRadius: 5, yRadius: 5)
            box.setLineDash([3, 2], count: 2, phase: 0)
            NSColor.systemPurple.withAlphaComponent(0.7).setStroke()
            box.stroke()
            left += 5
        }
        if c.isFavorite { put("heart.fill", .systemPink, trailing: true) }
        if c.isEdited { put("slider.horizontal.3", .secondaryLabelColor, trailing: true) }
        for s in IssueStyle.of(c.issues).prefix(2) { put(s.symbol, .systemOrange, trailing: true) }
        if c.rating > 0 {
            let stars = NSAttributedString(string: String(repeating: "★", count: c.rating), attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.labelColor])
            let s = stars.size()
            if right - left > s.width { stars.draw(at: CGPoint(x: left, y: (bounds.height - s.height) / 2)); left += s.width + 4 }
        }
        if c.isRaw, bounds.width >= 130, right - left > 30 {
            let raw = NSAttributedString(string: c.hasTwin ? "RAW+J" : "RAW", attributes: [.font: NSFont.systemFont(ofSize: 9, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor])
            let s = raw.size()
            raw.draw(at: CGPoint(x: right - s.width, y: (bounds.height - s.height) / 2))
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
