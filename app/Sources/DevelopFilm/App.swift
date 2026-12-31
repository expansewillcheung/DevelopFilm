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

        Window("键盘快捷键", id: "shortcuts") { ShortcutsView() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
            .defaultLaunchBehavior(.suppressed)

        Settings { SettingsView() }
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
    private var store: LibraryStore { .shared }
    private var hasTarget: Bool { store.openAsset != nil || !store.selection.isEmpty }

    var body: some Commands {
        let _ = (AppDelegate.openLibrary = { openWindow(id: "library") })
        CommandGroup(replacing: .newItem) {
            Button("导入…", systemImage: "square.and.arrow.down") { store.beginImport() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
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
            Button("放大缩略图", systemImage: "plus.magnifyingglass") { store.gridSize *= 1.2 }.keyboardShortcut("+")
            Button("缩小缩略图", systemImage: "minus.magnifyingglass") { store.gridSize /= 1.2 }.keyboardShortcut("-")
            Divider()
            Button(store.isCulling ? "退出选片" : "选片模式", systemImage: "checkmark.rectangle.stack") { store.isCulling.toggle() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(store.cells.isEmpty || store.sidebar == .people)
            Divider()
        }
        CommandMenu("照片") {
            Button(store.openAsset == nil ? "打开" : "返回网格", systemImage: "photo") { store.openAsset = store.openAsset == nil ? store.focused : nil }
                .keyboardShortcut("o")
                .disabled(store.focused == nil)
            Button(store.isEditing ? "完成编辑" : "编辑", systemImage: "slider.horizontal.3") {
                if store.openAsset == nil { store.openAsset = store.focused }
                store.isEditing.toggle()
            }
            .keyboardShortcut("d")
            .disabled(store.focused == nil)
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
            }
            .disabled(!hasTarget)
            Divider()
            Button("接受全部 AI 建议", systemImage: "sparkles") { store.acceptSuggestions() }
                .keyboardShortcut("y", modifiers: [.command, .shift])
            Button("自动选图…", systemImage: "sparkles.rectangle.stack") { store.showPicker = true }
                .disabled(store.cells.isEmpty || store.sidebar == .people || store.sidebar == nil || store.filter.scope == .trash)
            Button("更正人脸…", systemImage: "person.crop.circle.badge.questionmark") { store.correctFaces() }
                .disabled(!hasTarget)
            Divider()
            Button("移到废纸篓", systemImage: "trash") { store.trash() }
                .keyboardShortcut(.delete)
                .disabled(!hasTarget || store.filter.scope == .trash)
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
                .disabled(store.openAsset == nil)
        }
    }

    private func undo(redo: Bool) {
        // 正在输入文字时交还给系统的文本撤销
        if NSApp.keyWindow?.firstResponder is NSText {
            NSApp.sendAction(Selector(redo ? "redo:" : "undo:" as String), to: nil, from: nil)
        } else if store.isEditing, let s = EditSession.current {
            redo ? s.redo() : s.undo()
        } else if redo {
            store.undoManager.redo()
        } else {
            store.undoManager.undo()
        }
    }
}
