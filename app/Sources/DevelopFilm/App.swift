import AppKit
import SwiftUI

@main
enum Main {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--self-test") {
            Task.detached { exit(await SelfTest.run()) }
            // 不能用 dispatchMain(): 主队列会离开主线程, 发到 OperationQueue.main 的通知会互相等死
            while true { CFRunLoopRun() }
        }
        if FaceMeasure.isRequested {
            Task.detached { exit(await FaceMeasure.main()) }
            dispatchMain()
        }
        DevelopFilmApp.main()
    }
}

struct DevelopFilmApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("DevelopFilm", id: "library") {
            RootView()
                .frame(minWidth: 900, minHeight: 600)
        }
        .defaultSize(width: 1440, height: 900)
        .commands { LibraryCommands() }

        Window("键盘快捷键", id: "shortcuts") { ShortcutsView().focusedSceneValue(\.isHelperWindow, true) }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
            .defaultLaunchBehavior(.suppressed)

        Settings { SettingsView().focusedSceneValue(\.isHelperWindow, true) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?
    private var pressure: DispatchSourceMemoryPressure?
    private var idleTrim: IdleTrim?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { LibraryStore.shared.handleKey(event) } ? nil : event
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await AnalysisQueue.shared.retryUnreachable() }
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler {
            RawDecoder.shared.trimCaches()
            Renderer.shared.trimCaches()
            ThumbnailService.shared.trimMemory()
        }
        source.resume()
        pressure = source
        idleTrim = IdleTrim()
        idleTrim?.watch()
        Task { @MainActor in
            await LibraryStore.shared.reload()
            if let n = Catalog.openNote { LibraryStore.shared.inform("图库数据库", n) }
            if UITour.isRequested { UITour.start(); return }
            await AnalysisQueue.shared.retryUnreachable()
            AnalysisQueue.shared.start()
            await LibraryBackup.keepDaily()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// 由 LibraryCommands 提供。冷启动时如果系统要求打开文件, SwiftUI 不会自动建主窗口, 需要自己打开
    static var openLibrary: (() -> Void)?

    /// 访达「打开方式」或拖到 Dock 图标
    func application(_ application: NSApplication, open urls: [URL]) {
        LibraryStore.shared.beginImport(urls)
        Self.openLibrary?()
    }

    func applicationWillTerminate(_ notification: Notification) {
        CrashGuard.shared.quit()
        EditSession.flushBlocking() // 防抖中的编辑落库
    }
}

extension FocusedValues {
    /// 设置或快捷键窗口在最前时为 true, 这时菜单不应改动图库。标在辅助窗口上: 万一取不到值, 菜单照常可用, 而不是全部失效
    @Entry var isHelperWindow: Bool?
}

/// 回到图库一段时间后归还单张视图占用的内存 (实测约 0.9 GB)。
/// 渲染的中间纹理很快就能重建, 先放; 解码结果重做一张 RAW 要两秒, 留久一些, 方便来回看同一张。
@MainActor final class IdleTrim {
    private let steps: [(after: Duration, trim: () -> Void)]
    private let isBusy: @MainActor () -> Bool
    private var task: Task<Void, Never>?

    init(steps: [(after: Duration, trim: () -> Void)] = [(.seconds(10), { Renderer.shared.trimCaches() }), (.seconds(110), { RawDecoder.shared.trimCaches() })],
         isBusy: @escaping @MainActor () -> Bool = { LibraryStore.shared.openAsset != nil || LibraryStore.shared.batch != nil }) {
        (self.steps, self.isBusy) = (steps, isBusy)
    }

    /// 打开或关闭照片、批量任务开始或结束时重新计时
    func watch() {
        task?.cancel()
        let busy = withObservationTracking { isBusy() } onChange: { [weak self] in Task { @MainActor in self?.watch() } }
        guard !busy, wasBusy else { wasBusy = busy || wasBusy; return }
        task = Task { [steps] in
            for s in steps {
                try? await Task.sleep(for: s.after)
                guard !Task.isCancelled else { return }
                s.trim()
            }
            wasBusy = false
        }
    }
    /// 上次清理后又打开过照片; 否则没有可清的
    private var wasBusy = false
}

struct LibraryCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.isHelperWindow) private var isHelperWindow
    private var store: LibraryStore { .shared }
    private var hasSheet: Bool { store.showImport || store.showExport || store.showPicker || store.faceTarget != nil || store.errorMessage != nil }
    private var isReady: Bool { isHelperWindow != true && !hasSheet }
    /// 「人物」页看不到照片, 而之前的选区还在, 不能对它操作
    private var showsPhotos: Bool { isReady && store.sidebar != .people && store.sidebar != nil }
    private var isTrash: Bool { store.filter.scope == .trash }
    private var hasTarget: Bool { showsPhotos && (store.openAsset != nil || !store.selection.isEmpty) }
    private var canZoom: Bool { showsPhotos && (store.openAsset != nil || !store.isCulling) }

    var body: some Commands {
        let _ = (AppDelegate.openLibrary = { openWindow(id: "library") })
        CommandGroup(replacing: .newItem) {
            Button("导入…", systemImage: "square.and.arrow.down") {
                openWindow(id: "library") // 设置窗口在前时, 先回到主窗口
                store.beginImport()
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(hasSheet)
            Button("导出…", systemImage: "square.and.arrow.up") { store.showExport = true }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!hasTarget)
            Divider()
            Button("在访达中显示", systemImage: "folder") { store.revealInFinder() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!hasTarget)
        }
        CommandGroup(after: .importExport) {
            Button("查找丢失的照片…", systemImage: "questionmark.folder") { store.findMissing() }
                .disabled(hasSheet)
        }
        CommandGroup(replacing: .help) {
            Button("键盘快捷键", systemImage: "keyboard") { openWindow(id: "shortcuts") }.keyboardShortcut("/")
        }
        CommandGroup(replacing: .undoRedo) {
            Button("撤销", systemImage: "arrow.uturn.backward") { undo(redo: false) }.keyboardShortcut("z")
            Button("重做", systemImage: "arrow.uturn.forward") { undo(redo: true) }.keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("拷贝编辑", systemImage: "doc.on.doc") { store.copyEdit() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!hasTarget)
            Button("粘贴编辑", systemImage: "doc.on.clipboard") { store.pasteEdit() }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                .disabled(!hasTarget || store.copiedEdit == nil)
        }
        CommandGroup(before: .sidebar) {
            Button(store.openAsset == nil ? "放大缩略图" : "放大", systemImage: "plus.magnifyingglass") { zoom(in: true) }
                .keyboardShortcut("+")
                .disabled(!canZoom)
            Button(store.openAsset == nil ? "缩小缩略图" : "缩小", systemImage: "minus.magnifyingglass") { zoom(in: false) }
                .keyboardShortcut("-")
                .disabled(!canZoom)
            Divider()
            Button(store.isCulling ? "退出选片" : "选片模式", systemImage: "checkmark.rectangle.stack") {
                if !store.isCulling { store.openAsset = nil } // 单张视图会盖住选片
                store.isCulling.toggle()
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!showsPhotos || !store.isCulling && (store.cells.isEmpty || isTrash))
            Divider()
        }
        CommandMenu("照片") {
            Button(store.openAsset == nil ? "打开" : "返回网格", systemImage: "photo") { store.openAsset = store.openAsset == nil ? store.focused : nil }
                .keyboardShortcut("o")
                .disabled(!showsPhotos || store.focused == nil)
            Button(store.isEditing ? "完成编辑" : "编辑", systemImage: "slider.horizontal.3") {
                if store.openAsset == nil { store.openAsset = store.focused }
                store.isEditing.toggle()
            }
            .keyboardShortcut("d")
            .disabled(!showsPhotos || store.focused == nil)
            Divider()
            // 单键快捷键由 LibraryStore.handleKey 处理, 这里在标题里提示, 避免抢走文字输入
            Section("标记") {
                Button("选中 (P)", systemImage: "flag.fill") { store.mark(flag: .pick, advance: true) }
                Button("淘汰 (X)", systemImage: "xmark") { store.mark(flag: .reject, advance: true) }
                Button("清除标记 (U)", systemImage: "flag.slash") { store.mark(flag: Flag.none, advance: true) }
                Button("收藏 (F)", systemImage: "heart") { store.toggleFavorite() }
                Menu("评分", systemImage: "star") {
                    ForEach(0...5, id: \.self) { n in
                        Button(n == 0 ? "无评分 (0)" : String(repeating: "★", count: n) + " (\(n))") { store.mark(rating: n, advance: true) }
                    }
                }
                Button("连拍只留这张 (K)", systemImage: "rectangle.stack.badge.minus") { store.keepOnlyFocused() }
                    .disabled(!store.isCulling || store.openAsset != nil || store.focusedGroup.count < 2)
            }
            .disabled(!hasTarget)
            Divider()
            Button("接受全部 AI 建议", systemImage: "sparkles") { acceptAll() }
                .keyboardShortcut("y", modifiers: [.command, .shift])
                .disabled(!showsPhotos || store.cells.isEmpty || isTrash)
            Button("自动选图…", systemImage: "sparkles.rectangle.stack") { store.showPicker = true }
                .disabled(!showsPhotos || store.cells.isEmpty || isTrash)
            Button("更正人脸…", systemImage: "person.crop.circle.badge.questionmark") { store.correctFaces() }
                .disabled(!hasTarget)
            Divider()
            if isTrash {
                Button("恢复", systemImage: "arrow.uturn.backward") { store.trash(restore: true) }
                    .disabled(!hasTarget)
            } else {
                Button("移到废纸篓", systemImage: "trash") { trash() }
                    .keyboardShortcut(.delete)
                    .disabled(!hasTarget)
            }
        }
        CommandMenu("修图") {
            Group {
                Button("自动调整", systemImage: "wand.and.stars") { store.autoAdjust(beauty: false) }.keyboardShortcut("e")
                Button("自动美颜", systemImage: "face.smiling") { store.autoAdjust(beauty: true) }.keyboardShortcut("b", modifiers: [.command, .shift])
                Button("还原编辑", systemImage: "arrow.counterclockwise") { store.resetEdits() }.keyboardShortcut("r", modifiers: [.command, .option])
            }
            .disabled(!hasTarget)
            Button("对比原图", systemImage: "square.split.2x1") { EditSession.current?.toggleCompare() }
                .keyboardShortcut("\\")
                .disabled(!isReady || store.openAsset == nil)
        }
    }

    private func zoom(in larger: Bool) {
        if store.openAsset == nil {
            store.gridSize *= larger ? 1.2 : 1 / 1.2
        } else if let s = EditSession.current, !s.showsFrame { // 裁剪时固定显示整张
            s.setZoom(s.zoom * (larger ? 1.25 : 1 / 1.25))
        } else {
            NSSound.beep()
        }
    }

    private func acceptAll() {
        if store.cells.contains(where: { $0.flag == .none && $0.suggestion != .none }) {
            store.acceptSuggestions()
        } else {
            store.inform("没有可接受的建议", "当前列表里没有尚未标记、且带有 AI 建议的照片。")
        }
    }

    private func trash() {
        // 正在输入文字时, ⌘⌫ 是删到行首
        if NSApp.keyWindow?.firstResponder is NSText {
            NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
        } else {
            store.trash()
        }
    }

    private func undo(redo: Bool) {
        // 正在输入文字时交还给系统的文本撤销
        if NSApp.keyWindow?.firstResponder is NSText {
            NSApp.sendAction(Selector(redo ? "redo:" : "undo:" as String), to: nil, from: nil)
        } else if !isReady {
            NSSound.beep()
        } else if store.isEditing, let s = EditSession.current {
            redo ? s.redo() : s.undo()
        } else if redo {
            store.undoManager.redo()
        } else {
            store.undoManager.undo()
        }
    }
}
