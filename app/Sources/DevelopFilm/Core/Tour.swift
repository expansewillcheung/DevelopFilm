import AppKit
import Foundation
import Vision

/// 设置环境变量 DEVELOPFILM_TOUR=<照片文件夹> DEVELOPFILM_TOUR_OUT=<输出文件夹> 后启动:
/// 真实打开界面, 导入、分析、逐页截图, 同时记录主线程卡顿。DEVELOPFILM_TOUR=open 只检查「打开方式」冷启动。
/// 设置 DEVELOPFILM_TOUR_NOSHOT=1 时不截图。
/// 只允许在用 DEVELOPFILM_HOME 指定的独立图库里运行, 不碰用户自己的图库。
/// 路径不用命令行参数传: AppKit 会把它们当成要打开的文件。
@MainActor enum UITour {
    private static let env = ProcessInfo.processInfo.environment
    static var isRequested: Bool { env["DEVELOPFILM_TOUR"] != nil }
    private static var output = URL.temporaryDirectory
    private static var failures = 0
    private static let takesShots = env["DEVELOPFILM_TOUR_NOSHOT"] == nil
    private static var worst = 0.0
    private static var lastBeat = 0.0

    static func start() {
        guard let input = env["DEVELOPFILM_TOUR"], let out = env["DEVELOPFILM_TOUR_OUT"], env["DEVELOPFILM_HOME"] != nil else {
            print("巡检需要同时设置 DEVELOPFILM_HOME 与 DEVELOPFILM_TOUR_OUT")
            exit(2)
        }
        output = URL(fileURLWithPath: out, isDirectory: true)
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        if input == "open" {
            // 由 open(1) 启动, 没有终端, 结果写进文件
            freopen(output.appending(path: "open.txt").path, "w", stdout)
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        lastBeat = CACurrentMediaTime()
        let t = Timer(timeInterval: 0.004, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = CACurrentMediaTime()
                worst = max(worst, now - lastBeat)
                lastBeat = now
            }
        }
        RunLoop.main.add(t, forMode: .common)
        Task {
            do {
                if input == "open" { await openWith() } else { try await run(URL(fileURLWithPath: input, isDirectory: true)) }
            } catch { check(false, "中断: \(error.localizedDescription)") }
            print(failures == 0 ? "\n巡检通过" : "\n巡检有 \(failures) 项失败")
            exit(failures == 0 ? 0 : 1)
        }
    }

    private static var mainWindow: NSWindow? {
        NSApp.windows.filter { $0.isVisible && $0.frame.width > 300 }.max { $0.frame.width < $1.frame.width }
    }

    private static func check(_ ok: Bool, _ s: String) {
        print("  \(ok ? "✓" : "✗") \(s)")
        if !ok { failures += 1 }
    }

    private static func wait(_ what: String, _ seconds: Double, until ok: () -> Bool) async {
        let start = CACurrentMediaTime()
        while !ok(), CACurrentMediaTime() - start < seconds { try? await Task.sleep(for: .milliseconds(20)) }
        check(ok(), String(format: "%@  %.0f ms", what, (CACurrentMediaTime() - start) * 1000))
    }

    /// 完成一步: 等画面稳定、报告这一步主线程最长停顿、截图
    private static func step(_ name: String, settle: Double = 0.7) async {
        try? await Task.sleep(for: .seconds(settle))
        print(String(format: "  · %@  主线程最长停顿 %.0f ms  内存 %llu MB, 显存 %d MB", name, worst * 1000, memory(), Renderer.shared.device.currentAllocatedSize >> 20))
        // 截图命令本身不算进下一步
        if takesShots, let w = mainWindow {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            let file = output.appending(path: "\(name).png").path
            p.arguments = ["-x", "-o", "-l\(w.windowNumber)", file]
            do { try p.run() } catch { print("    截图失败: \(error)") }
            while p.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
            if !FileManager.default.fileExists(atPath: file) {
                let q = Process()
                q.executableURL = p.executableURL
                q.arguments = ["-x", file]
                try? q.run()
                while q.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
                print("    窗口截图退出码 \(p.terminationStatus), 整屏 \(q.terminationStatus)")
            }
        }
        worst = 0
    }

    private static func openWith() async {
        await wait("「打开方式」冷启动有主窗口", 10) { mainWindow != nil }
        await wait("弹出导入面板", 5) { LibraryStore.shared.showImport }
        await step("15-打开方式", settle: 1)
    }

    private static func run(_ photos: URL) async throws {
        let store = LibraryStore.shared
        await wait("主窗口出现", 10) { mainWindow != nil }
        if mainWindow == nil { print("    窗口: \(NSApp.windows.map { "\(type(of: $0)) \($0.frame) 可见=\($0.isVisible)" })  屏幕: \(NSScreen.screens.map(\.frame))") }
        guard mainWindow != nil else { return }
        mainWindow?.setFrame(NSRect(x: 40, y: 40, width: 1440, height: 860), display: true)
        await step("00-空图库")

        print("\n导入与分析")
        let began = CACurrentMediaTime()
        let result = try await Importer.shared.importItems([photos], mode: .reference) { _ in }
        check(result.added > 0 && result.failed.isEmpty, String(format: "导入 %d 张, 失败 %d  %.0f ms", result.added, result.failed.count, (CACurrentMediaTime() - began) * 1000))
        for f in result.failed { print("    \(f)") }
        await store.reload()
        AnalysisQueue.shared.start()
        await wait("分析完成", 90) { (store.counts?.pending ?? 1) == 0 && !AnalysisQueue.shared.isRunning }
        await store.reload()
        for c in store.cells {
            let d = try await Catalog.shared.detail(c.id)
            print("    \(d?.name ?? "?")  \(c.width)×\(c.height)  评分 \(String(format: "%.2f", c.score))  建议 \(c.suggestion)  组 \(c.group)  \((d?.faces ?? []).map { String(format: "脸[清晰%.2f 睁眼%.2f 视线%.2f 质量%.2f 人物%lld]", $0.sharp, $0.eyesOpen, $0.gaze, $0.quality, $0.person ?? -1) }.joined(separator: " "))  \(c.issues.labels.joined(separator: "、"))")
        }
        check(store.cells.count + store.cells.count { $0.hasTwin } == result.added, "网格 \(store.cells.count) 张, 人物 \(store.people.count) 位, 主题 \(store.tags.map(\.tag).prefix(8).joined(separator: ","))")
        await step("01-网格", settle: 1.5)
        store.sidebar = .people
        await step("02-人物")
        store.sidebar = .scope(.all)
        store.focused = store.cells.first?.id
        store.isCulling = true
        await step("03-选片")
        store.isCulling = false

        for name in ["obama.jpg"] where ImageSupport.hasNeuralEngine {
            do {
                let found = try await DetectFaceRectanglesRequest().perform(on: photos.appending(path: name))
                print("    \(name): Vision 直接检测到 \(found.count) 张脸")
            } catch { print("    \(name): Vision 人脸检测报错 \(error)") }
        }

        var byName: [String: AssetCell] = [:]
        for c in store.cells { if let n = try await Catalog.shared.detail(c.id)?.name { byName[n] = c } }
        if let a = byName["burst-1.jpg"], let b = byName["burst-2-blur.jpg"], let c = byName["burst-3.jpg"], let over = byName["over.jpg"] {
            check(a.group != 0 && a.group == b.group && b.group == c.group, "三连拍归为一组")
            check(b.suggestion == .reject && b.issues.contains(.blur), "糊片建议淘汰")
            check([a, c].count { $0.suggestion == .pick } == 1, "组内只建议保留一张清晰的")
            check(over.issues.contains(.overexposed) && over.suggestion != .pick, "过曝不建议选中")
        } else { check(false, "缺少选片测试照片") }
        // 同名 RAW+JPEG 只显示一张
        check(store.cells.contains { $0.hasTwin }, "RAW+JPEG 已合并")

        print("\n单张")
        for c in store.cells where c.isRaw {
            guard let d = try await Catalog.shared.detail(c.id) else { continue }
            store.openAsset = c.id
            await wait("\(d.name) 首帧", 20) { EditSession.current?.assetID == c.id && EditSession.current?.frame != nil }
            await wait("\(d.name) 解码完成", 40) { EditSession.current?.isDecoding == false }
            print("    解码器 \(await RawDecoder.shared.info(path: d.path).decoder)")
            await step("04-查看-\(c.id)")
        }
        // 有人脸的一张用来走编辑流程
        var target = store.cells.first?.id
        for c in store.cells { if try await Catalog.shared.detail(c.id)?.faces.isEmpty == false { target = c.id; break } }
        store.openAsset = target
        await wait("人像首帧", 20) { EditSession.current?.assetID == target && EditSession.current?.frame != nil }
        store.isEditing = true
        await step("05-编辑-调整", settle: 1.5)
        guard let s = EditSession.current else { check(false, "没有编辑会话"); return }

        print("\n拖动滑块 (每 8 ms 一次)")
        let firstFrame = s.renderedFrames
        worst = 0
        var latency: [Double] = []
        let dragStart = CACurrentMediaTime()
        for i in 0..<200 {
            s.update("tour") { $0.exposure = sin(Float(i) / 20) }
            try await Task.sleep(for: .milliseconds(8))
            latency.append(s.renderMilliseconds)
        }
        s.endGesture()
        let frames = s.renderedFrames - firstFrame
        let fps = Double(frames) / (CACurrentMediaTime() - dragStart)
        check(frames > 10, String(format: "%.0f 帧/秒, 主线程最长停顿 %.0f ms, GPU %.1f ms, 单帧总延迟中位 %.1f ms", fps, worst * 1000, s.gpuMilliseconds, latency.sorted()[latency.count / 2]))
        worst = 0
        s.undo()
        check(s.edit.exposure == 0, "整次拖动一步撤销")

        s.autoAdjust()
        await wait("自动调整", 15) { !s.edit.isNeutral }
        await step("06-自动调整")
        s.tab = .film
        await wait("胶片预览", 30) { s.filmPreviews.count >= FilmCatalog.films.count }
        if let f = FilmCatalog.films.first(where: { $0.id == "kodak_portra_400" }) { s.chooseFilm(f) }
        await step("07-胶片", settle: 1.2)
        s.tab = .portrait
        await wait("人像识别", 20) { s.isPeopleReady }
        s.autoBeauty()
        await wait("自动美颜", 15) { !s.edit.beauty.isNeutral }
        await step("08-人像", settle: 1.2)
        try await beautySpill(s.assetID, s.edit.beauty)
        try await relight(s)
        s.tab = .crop
        s.setAngle(6)
        await step("09-裁剪", settle: 1)
        s.tab = .adjust
        s.toggleCompare()
        await step("10-对比原图")
        s.toggleCompare()
        let saved = s.edit
        await s.flush()?.value
        let stored = try await Catalog.shared.edit(for: s.assetID)
        check(stored == saved, "编辑已落库")

        print("\n快速切图")
        worst = 0
        for c in store.cells { store.openAsset = c.id; try await Task.sleep(for: .milliseconds(120)) }
        await step("11-切图后")
        store.openAsset = nil
        await step("12-返回网格", settle: 1.5)
        let untouched = try await Catalog.shared.counts().edited
        check(untouched == 1, "切图没有把编辑写到别的照片 (已编辑 \(untouched) 张)")

        print("\n导出")
        for format in ExportOptions.Format.allCases {
            var o = ExportOptions()
            o.format = format
            o.suffix = "-\(format)"
            let t = CACurrentMediaTime()
            let bad = await Exporter.shared.export([s.assetID], options: o, to: output) { _, _ in }
            check(bad.isEmpty, String(format: "%@  %.0f ms %@", "\(format)", (CACurrentMediaTime() - t) * 1000, bad.first?.reason ?? ""))
        }

        try await trouble()
        try await regressions()
        await menus()

        await panel("16-设置", key: ",")
        await panel("17-快捷键", key: "/")

        print("\n大图库 (5 万条)")
        let items = (0..<50000).map { n -> [String: Any] in
            ["path": "/nonexistent/\(n).jpg", "name": "\(n).jpg", "size": n, "mtime": 0, "taken": Double(n) * 60, "width": 6000, "height": 4000, "raw": false]
        }
        _ = try await Catalog.shared.importItems(items)
        worst = 0
        let t = CACurrentMediaTime()
        await store.reload()
        check(store.cells.count >= 50000, String(format: "载入 %d 张  %.0f ms, 主线程最长停顿 %.0f ms", store.cells.count, (CACurrentMediaTime() - t) * 1000, worst * 1000))
        await step("13-大图库", settle: 1)
        if let scroll = findScroll(mainWindow?.contentView), let doc = scroll.documentView {
            worst = 0
            let top = scroll.contentView.bounds.origin.y
            for i in 0..<120 {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: top + (doc.frame.height - top) * Double(i) / 240))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await Task.sleep(for: .milliseconds(8))
            }
            check(true, String(format: "滚动 120 步, 主线程最长停顿 %.0f ms", worst * 1000))
        } else { check(false, "找不到网格") }
        await step("14-滚动后")
        print("  内存占用 \(memory()) MB")
        RawDecoder.shared.trimCaches()
        Renderer.shared.trimCaches()
        ThumbnailService.shared.trimMemory()
        try await Task.sleep(for: .seconds(1))
        let rest = memory()
        check(rest < 1000, "释放缓存后 \(rest) MB, 显存 \(Renderer.shared.device.currentAllocatedSize >> 20) MB")
        if rest >= 1000, env["CI"] != nil {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            p.arguments = ["-n", "/usr/bin/vmmap", "-summary", "\(ProcessInfo.processInfo.processIdentifier)"]
            try? p.run()
            while p.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        }
    }

    /// 应用不在最前时, SwiftUI 只在打开菜单时更新它: 按打开一次处理
    private static func refresh(_ menu: NSMenu) {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.delegate?.menuWillOpen?(menu)
        menu.update()
        menu.delegate?.menuDidClose?(menu)
    }

    /// 菜单只在该生效的地方可用, 对比原图的两种按法各按各的规则
    private static func menus() async {
        print("\n菜单与快捷键")
        let store = LibraryStore.shared
        func item(_ title: String) -> NSMenuItem? {
            for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] {
                refresh(menu)
                if let i = menu.items.first(where: { $0.title == title }) { return i }
            }
            return nil
        }
        func expect(_ title: String, _ on: Bool, _ place: String) async {
            await wait("\(place)\(on ? "可用" : "不可用"): \(title)", 3) { item(title)?.isEnabled == on }
        }
        func press(_ up: Bool, _ flags: NSEvent.ModifierFlags = []) async {
            guard let w = mainWindow, let e = NSEvent.keyEvent(with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, characters: "\\", charactersIgnoringModifiers: "\\", isARepeat: false, keyCode: 42) else { return }
            NSApp.postEvent(e, atStart: false)
            try? await Task.sleep(for: .milliseconds(300))
        }
        store.sidebar = .scope(.all)
        store.openAsset = nil
        NSApp.activate()
        mainWindow?.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .seconds(1))
        await store.reload()
        // 前面的步骤会留下提示框与原文件已删除的照片
        if let m = store.errorMessage { print("    关闭提示: \(m)"); store.errorMessage = nil }
        var found: AssetCell?
        for c in store.cells where !c.isRaw { if let d = try? await Catalog.shared.detail(c.id), FileManager.default.fileExists(atPath: d.path) { found = c; break } }
        guard let c = found else { return check(false, "没有可用照片") }
        store.focus(c.id)
        await expect("移到废纸篓", true, "网格里选中照片时")
        await expect("自动调整", true, "网格里选中照片时")
        store.sidebar = .people
        await expect("移到废纸篓", false, "人物页")
        check(store.selection.isEmpty, "人物页不留看不见的选区")
        store.sidebar = .scope(.all)
        store.focus(c.id)
        store.isCulling = true
        store.openAsset = c.id
        await wait("从选片打开单张", 20) { EditSession.current?.assetID == c.id && EditSession.current?.hasSource == true }
        store.isCulling = false
        // 按键只送给最前面的窗口; 锁屏时应用到不了最前
        if !NSApp.isActive || mainWindow?.isKeyWindow != true {
            print("  - 窗口不在最前, 跳过 \\ 与 ⌘\\ 的按键检查")
        } else if let s = EditSession.current {
            await press(false, .command); await press(true, .command)
            check(s.isComparing, "⌘\\ 松开后仍在对比")
            await press(false, .command); await press(true, .command)
            check(!s.isComparing, "再按 ⌘\\ 退出对比")
            await press(false)
            check(s.isComparing, "按住 \\ 对比")
            await press(true)
            check(!s.isComparing, "松开 \\ 还原")
        }
        store.openAsset = nil
        await expect("自动调整", true, "返回网格后")
    }

    /// 用菜单快捷键打开辅助窗口, 截图后关闭
    private static func panel(_ name: String, key: String) async {
        let before = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
        for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] {
            menu.update()
            if let i = menu.items.firstIndex(where: { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command }) { menu.performActionForItem(at: i); break }
        }
        var w: NSWindow?
        await wait("打开窗口 \(name)", 5) { w = NSApp.windows.first { $0.isVisible && !before.contains($0.windowNumber) && $0.frame.width > 200 }; return w != nil }
        try? await Task.sleep(for: .seconds(1))
        guard let w else { return }
        if w.isKeyWindow, let photo = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.title == "照片" }) {
            refresh(photo)
            try? await Task.sleep(for: .milliseconds(300))
            check(photo.items.first { $0.title == "移到废纸篓" }?.isEnabled == false, "\(name) 在前时不能改动图库")
        }
        guard takesShots else { return w.close() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l\(w.windowNumber)", output.appending(path: "\(name).png").path]
        try? p.run()
        while p.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        w.close()
    }

    /// 损坏、丢失、重名、不可写、数据库损坏
    private static func trouble() async throws {
        print("\n异常情况")
        let fm = FileManager.default, dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let (bad, found, out) = (dir.appending(path: "bad"), dir.appending(path: "found/sub"), dir.appending(path: "out"))
        for u in [bad, found, out] { try fm.createDirectory(at: u, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: dir) }
        guard let c = LibraryStore.shared.cells.first(where: { !$0.isRaw }), let good = try await Catalog.shared.detail(c.id) else { return check(false, "没有可用照片") }
        let data = try Data(contentsOf: good.url), ext = good.url.pathExtension
        try Data().write(to: bad.appending(path: "empty.jpg"))
        try Data("这不是照片".utf8).write(to: bad.appending(path: "text.jpg"))
        try data.prefix(data.count / 3).write(to: bad.appending(path: "cut.\(ext)"))
        let moved = bad.appending(path: "moved.\(ext)")
        try data.write(to: moved)
        let r = try await Importer.shared.importItems([bad], mode: .reference) { _ in }
        check(r.failed.count >= 2 && r.added >= 1, "坏文件不影响其余照片: 导入 \(r.added), 拒绝 \(r.failed.count)")
        await wait("残缺照片不会卡住分析", 30) { (LibraryStore.shared.counts?.pending ?? 1) == 0 && !AnalysisQueue.shared.isRunning }

        await LibraryStore.shared.reload()
        var id: Int64?
        for x in LibraryStore.shared.cells { if try await Catalog.shared.detail(x.id)?.name == moved.lastPathComponent { id = x.id } }
        guard let id else { return check(false, "找不到刚导入的照片") }
        try fm.moveItem(at: moved, to: found.appending(path: moved.lastPathComponent))
        let lost = await Exporter.shared.export([id], options: .init(), to: out) { _, _ in }
        check(lost.count == 1 && lost[0].reason.contains("找不到原文件"), "原文件丢失时给出说明")
        let back = try await Catalog.shared.relocateMissing(in: dir.appending(path: "found"))
        check(back.found == 1, "找回移动过的照片: \(back.found), 仍缺 \(back.missing)")
        let once = await Exporter.shared.export([id, id], options: .init(), to: out) { _, _ in }
        let files = try fm.contentsOfDirectory(atPath: out.path)
        check(once.isEmpty && files.count == 2, "导出同名文件自动加序号: \(files.sorted().joined(separator: ", "))")
        let denied = await Exporter.shared.export([id], options: .init(), to: dir.appending(path: "不存在")) { _, _ in }
        check(denied.count == 1, "目标文件夹不可用时立即说明")

        // 数据库: 备份 → 写坏 → 重新打开应自动恢复
        let lib = dir.appending(path: "lib")
        try fm.createDirectory(at: lib, withIntermediateDirectories: true)
        do {
            let (a, note) = try LibraryBackup.open(in: lib, cache: lib.appending(path: "cache"))
            _ = try await a.importItems([["path": "/x.jpg", "name": "x.jpg"]])
            try await LibraryBackup.make(a, in: lib)
            check(note == nil && LibraryBackup.list(in: lib).count == 1, "图库备份")
        }
        for tail in ["-wal", "-shm"] { try? fm.removeItem(atPath: lib.path + "/Library.db" + tail) }
        try Data(repeating: 0x5a, count: 8192).write(to: lib.appending(path: "Library.db"))
        let (b, note) = try LibraryBackup.open(in: lib, cache: lib.appending(path: "cache"))
        let n = try await b.counts().all
        check(n == 1 && note != nil, "数据库损坏后自动恢复: \(note ?? "无提示")")
        let kept = try fm.contentsOfDirectory(atPath: lib.path).contains { $0.contains("损坏") }
        check(kept, "损坏的文件已保留")
    }

    /// 0.7.0 修正与新增的功能, 走真实界面状态与数据库
    private static func regressions() async throws {
        print("\n撤销、人物、断开的硬盘与 LUT")
        let store = LibraryStore.shared, db = Catalog.shared, queue = AnalysisQueue.shared, fm = FileManager.default
        func poll(_ what: String, _ seconds: Double = 10, _ ok: () async throws -> Bool) async {
            let start = CACurrentMediaTime()
            var good = (try? await ok()) ?? false
            while !good, CACurrentMediaTime() - start < seconds {
                try? await Task.sleep(for: .milliseconds(50))
                good = (try? await ok()) ?? false
            }
            check(good, what)
        }
        func pause() async { try? await Task.sleep(for: .milliseconds(300)) }
        await store.reload()
        var plain: [(id: Int64, path: String)] = []
        for c in store.cells where !c.isRaw && !c.isEdited {
            if let d = try await db.detail(c.id), fm.fileExists(atPath: d.path), d.width > 300 { plain.append((d.id, d.path)) }
        }
        guard plain.count >= 2 else { return check(false, "可用照片不足") }
        let (x, y) = (plain[0].id, plain[1].id)

        // 查看时: 标记 → 自动调整 → 撤销两次, 应按相反顺序各退一步
        store.undoManager.removeAllActions()
        store.mark([x], flag: Flag.none)
        await pause()
        store.undoManager.removeAllActions()
        store.openAsset = x
        await wait("打开照片", 20) { EditSession.current?.assetID == x && EditSession.current?.isLoaded == true && EditSession.current?.hasSource == true }
        guard let s = EditSession.current else { return check(false, "没有会话") }
        store.mark([x], flag: .pick)
        await pause()
        store.autoAdjust(beauty: false)
        await wait("查看时自动调整", 15) { !s.edit.isNeutral }
        await pause()
        let adjusted = s.edit
        store.undoManager.undo()
        await poll("⌘Z 先撤销自动调整, 标记不变") { s.edit.isNeutral && store.cell(x)?.flag == .pick }
        await pause()
        store.undoManager.redo()
        await poll("重做自动调整") { s.edit == adjusted }
        await pause()
        store.undoManager.undo()
        await poll("再次撤销") { s.edit.isNeutral }
        await pause()
        store.undoManager.undo()
        await poll("再按 ⌘Z 才撤销标记") { store.cell(x)?.flag == Flag.none }

        // 编辑中同步到其他照片
        store.isEditing = true
        await wait("进入编辑", 5) { s.isEditing }
        s.update("tour2") { $0.exposure = 1 }
        s.endGesture()
        store.selection = [x, y]
        s.syncToSelection()
        await poll("同步到所选") { try await db.edit(for: y).exposure == 1 && s.busy == nil }
        s.undo()
        await poll("撤销同步, 本张不变") { try await db.edit(for: y).isNeutral && s.edit.exposure == 1 }
        s.redo()
        await poll("重做同步") { try await db.edit(for: y).exposure == 1 }
        store.isEditing = false
        await wait("退出编辑", 5) { !s.isEditing }
        await pause()
        store.undoManager.undo()
        await poll("退出编辑后仍可撤销") {
            let (a, b) = (try await db.edit(for: x), try await db.edit(for: y))
            return s.edit.isNeutral && a.isNeutral && b.isNeutral
        }
        store.openAsset = nil
        await pause()

        // 人物: 改名、更正、重新分析
        func quiet() async { await wait("分析完成", 120) { (store.counts?.pending ?? 1) == 0 && !queue.isRunning } }
        await store.reload()
        await quiet()
        var target: AssetDetail?
        for c in store.cells { if let d = try await db.detail(c.id), fm.fileExists(atPath: d.path), d.faces.count == 1 { target = d; break } }
        if let target {
            try await db.assignFaces([target.faces[0].id], name: "巡检人物")
            try await db.recluster()
            try await db.resetAnalysis()
            queue.start()
            await store.reload()
            await quiet()
            await poll("重新分析后人物姓名还在") { try await db.detail(target.id)?.faces.first?.name == "巡检人物" }
            await store.reload()
            if let p = store.people.first(where: { $0.name == "巡检人物" }) {
                check(p.count == 1, "更正一张脸不影响同组其他照片")
                store.sidebar = .scope(.person(p.id))
                await wait("打开人物", 5) { store.cells.count == 1 }
                store.selection = [target.id]
                store.removeFromPerson()
                await poll("移出此人") { try await db.detail(target.id)?.faces.first?.person == nil }
                await pause()
                store.undoManager.undo()
                await poll("撤销移出") { try await db.detail(target.id)?.faces.first?.name == "巡检人物" }
            } else { check(false, "找不到刚命名的人物") }
            store.sidebar = .scope(.all)
            store.faceTarget = .init(id: target.id)
            await wait("更正人脸面板", 5) { mainWindow?.attachedSheet != nil || NSApp.windows.contains { $0.sheetParent != nil } }
            store.faceTarget = nil
            await pause()
        } else { check(false, "没有单人照片") }

        // 分析时硬盘没接: 不能建议淘汰, 接回来后补分析
        let dir = URL.temporaryDirectory.appending(path: "df-tour-\(UUID().uuidString)")
        let (disk, off) = (dir.appending(path: "disk"), dir.appending(path: "off"))
        try fm.createDirectory(at: disk, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let ext = (plain[0].path as NSString).pathExtension
        try fm.copyItem(atPath: plain[0].path, toPath: disk.appending(path: "ext.\(ext)").path)
        queue.isPaused = true
        _ = try await Importer.shared.importItems([disk], mode: .reference) { _ in }
        try fm.moveItem(at: disk, to: off)
        await store.reload()
        var ext1: Int64?
        for c in store.cells { if try await db.detail(c.id)?.name == "ext.\(ext)" { ext1 = c.id } }
        guard let ext1 else { return check(false, "找不到刚导入的照片") }
        queue.isPaused = false
        await store.reload()
        await quiet()
        await store.reload()
        check(store.cell(ext1)?.suggestion == Flag.none && store.cell(ext1)?.isAnalyzed == false, "硬盘未连接的照片不建议淘汰")
        try fm.moveItem(at: off, to: disk)
        await queue.retryUnreachable()
        await poll("接回硬盘后自动补分析", 60) { await store.reload(); return store.cell(ext1)?.isAnalyzed == true }
        await quiet()

        // 复制导入一对同名 RAW+JPEG, 走完整流程; 独立图库复制到自己的文件夹
        let photos = URL(fileURLWithPath: env["DEVELOPFILM_TOUR"] ?? "", isDirectory: true)
        if let raw = try fm.contentsOfDirectory(atPath: photos.path).first(where: { $0.lowercased().hasSuffix(".nef") }) {
            let stem = (raw as NSString).deletingPathExtension
            let pair = try fm.contentsOfDirectory(atPath: photos.path).filter { ($0 as NSString).deletingPathExtension == stem }.map { photos.appending(path: $0) }
            let before = store.counts?.all ?? 0
            let r = try await Importer.shared.importItems(pair, mode: .copy) { _ in }
            await store.reload()
            let copies = store.cells.filter { $0.isRaw && $0.hasTwin }
            var inside = false
            for c in copies { if let d = try await db.detail(c.id), d.path.hasPrefix(Catalog.photosDirectory.path), fm.fileExists(atPath: d.path) { inside = true } }
            check(r.added == 2 && r.failed.isEmpty && inside && store.counts?.all == before + 1, "复制导入 RAW+JPEG: 复制成一对, 合并显示一张")
            let again = try await Importer.shared.importItems(pair, mode: .copy) { _ in }
            check(again.added == 0 && again.skipped == 2, "再次复制导入同一对: 全部跳过")
            await store.reload()
            await quiet()
        }

        // LUT: 输入范围 0–2 的反相表, 与等价的 0–1 表结果应一致
        func cube(_ name: String, _ header: String, _ top: Double) throws -> String {
            var text = "LUT_3D_SIZE 17\n\(header)\n"
            for b in 0..<17 { for g in 0..<17 { for r in 0..<17 { text += [r, g, b].map { String(max(0, 1 - Double($0) / 16 * top)) }.joined(separator: " ") + "\n" } } }
            let u = dir.appending(path: name + ".cube")
            try Data(text.utf8).write(to: u)
            return try Renderer.importLUT(u)
        }
        let src = try await RawDecoder.shared.source(id: x, path: plain[0].path, edit: .neutral, maxPixel: 1024)
        func shot(_ lut: String?) async throws -> [SIMD4<Float>] {
            var e = Edit.neutral
            e.lut = lut.map { .init(name: $0, amount: 100) }
            let o = try await Renderer.shared.render(src, edit: e, viewport: CGRect(x: 0, y: 0, width: 1, height: 1), size: CGSize(width: 300, height: 200), showFrame: false, histogram: false)
            return try await Renderer.shared.pixels(of: o.texture)
        }
        let (base, unit, wide) = (try await shot(nil), try await shot(try cube("tour-unit", "", 1)), try await shot(try cube("tour-wide", "DOMAIN_MIN 0 0 0\nDOMAIN_MAX 2 2 2", 2)))
        func gap(_ a: [SIMD4<Float>], _ b: [SIMD4<Float>]) -> Float { zip(a, b).map { max(abs($0.x - $1.x), abs($0.y - $1.y), abs($0.z - $1.z)) }.max() ?? 1 }
        check(gap(base, unit) > 0.1 && gap(unit, wide) < 0.01, String(format: "LUT 输入范围 0–2: 与等价表最大差 %.4f", gap(unit, wide)))
    }

    /// 预设、撤销、落库、同步, 以及代理图与全尺寸图的光影一致。结束时还原, 不影响后面的导出
    private static func relight(_ s: EditSession) async throws {
        s.tab = .light
        let clean = s.edit
        for p in LightPreset.allCases {
            s.applyPreset(p)
            check(!s.edit.lighting.lights.isEmpty && s.edit.lighting.lights.allSatisfy { $0.x.isFinite && $0.y.isFinite }, "\(p.title)")
            s.undo()
            check(s.edit == clean, "\(p.title): 一步撤销")
        }
        s.applyPreset(.rembrandt)
        guard let first = s.edit.lighting.lights.first else { return }
        let frame = s.renderedFrames
        worst = 0
        for i in 0..<100 {
            s.updateLight(first.id, "position") { $0.x = 0.2 + Float(i) / 200 }
            try await Task.sleep(for: .milliseconds(8))
        }
        s.endGesture()
        check(s.renderedFrames - frame > 10, String(format: "拖动灯光 %d 帧, 主线程最长停顿 %.0f ms, GPU %.1f ms", s.renderedFrames - frame, worst * 1000, s.gpuMilliseconds))
        s.undo()
        check(s.edit.lighting.lights.first == first, "拖动灯光一步撤销")
        await step("08-打光", settle: 1)
        await s.flush()?.value
        check(try await Catalog.shared.edit(for: s.assetID) == s.edit, "灯光已落库")
        if let d = try await Catalog.shared.detail(s.assetID) {
            var e = Edit.neutral
            e.lighting = s.edit.lighting
            let size = CGSize(width: 900, height: (900 * s.sourceSize.height / s.sourceSize.width).rounded())
            var shots: [[SIMD4<Float>]] = []
            for pixel in [1024, nil] as [CGFloat?] {
                let src = try await RawDecoder.shared.source(id: d.id, path: d.path, edit: e, maxPixel: pixel)
                check(src.relief != nil, "解码时备好立体信息")
                let o = try await Renderer.shared.render(src, edit: e, viewport: CGRect(x: 0, y: 0, width: 1, height: 1), size: size, showFrame: false, histogram: false)
                shots.append(try await Renderer.shared.pixels(of: o.texture))
            }
            let gap = zip(shots[0], shots[1]).map { abs($0.x - $1.x) + abs($0.y - $1.y) + abs($0.z - $1.z) }.reduce(0, +) / Float(shots[0].count * 3) * 255
            check(gap < 1.5, String(format: "预览图与全尺寸图打光一致, 平均差 %.2f/255 (线性)", gap))
        }
        s.undo()
        check(s.edit == clean, "打光已还原")
        s.tab = .portrait
    }

    /// 磨皮只应作用于皮肤: 头部以上高度、两侧的背景必须保持不变
    private static func beautySpill(_ id: Int64, _ beauty: Edit.Beauty) async throws {
        guard let d = try await Catalog.shared.detail(id) else { return }
        let src = try await RawDecoder.shared.source(id: id, path: d.path, edit: .neutral, maxPixel: 1024)
        await RawDecoder.shared.prepareRetouch(src, id: id)
        let (w, h) = (900, Int(900 * src.fullSize.height / src.fullSize.width))
        func pixels(_ e: Edit) async throws -> [SIMD4<Float>] {
            let o = try await Renderer.shared.render(src, edit: e, viewport: CGRect(x: 0, y: 0, width: 1, height: 1), size: CGSize(width: w, height: h), showFrame: false, histogram: false)
            return try await Renderer.shared.pixels(of: o.texture)
        }
        var e = Edit.neutral
        (e.beauty.smooth, e.beauty.even, e.beauty.whiten) = (beauty.smooth, beauty.even, beauty.whiten)
        let (a, b) = (try await pixels(.neutral), try await pixels(e))
        let faces = src.faces.map(\.rect)
        guard !faces.isEmpty, a.count == w * h, b.count == a.count else { return check(false, "美颜范围: 没有人脸") }
        let chin = faces.map(\.maxY).min()!
        var (face, faceN, back, backN) = (Float(0), Float(0), Float(0), Float(0))
        for y in 0..<Int(chin * CGFloat(h)) {
            for x in 0..<w {
                let p = CGPoint(x: (CGFloat(x) + 0.5) / CGFloat(w), y: (CGFloat(y) + 0.5) / CGFloat(h)), i = y * w + x
                let v = abs(a[i] - b[i]), m = max(v.x, v.y, v.z) * 255
                if faces.contains(where: { $0.insetBy(dx: $0.width * 0.2, dy: $0.height * 0.2).contains(p) }) { face += m; faceN += 1 }
                else if !faces.contains(where: { $0.insetBy(dx: -$0.width * 0.35, dy: -$0.height * 0.5).contains(p) }) { back += m; backN += 1 }
            }
        }
        face /= max(faceN, 1); back /= max(backN, 1)
        check(face > 0.3 && back < face * 0.1, String(format: "美颜范围: 脸部平均变化 %.2f, 背景 %.2f (1/255), 磨皮 %.0f 匀肤 %.0f", face, back, beauty.smooth, beauty.even))
    }

    private static func memory() -> UInt64 {
        var info = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
        return info.phys_footprint / 1_048_576
    }

    private static func findScroll(_ v: NSView?) -> NSScrollView? {
        guard let v else { return nil }
        if let s = v as? NSScrollView, s.documentView is NSCollectionView { return s }
        for c in v.subviews { if let s = findScroll(c) { return s } }
        return nil
    }
}
