@testable import DevelopFilm
import AppKit
import SwiftUI
import TestHarness
import XCTest

/// 大图库的响应速度: 各查询、标记后的刷新、全选、搜索与滚动。
/// 设置 DEVELOPFILM_BENCH_LIBRARY=<数据库文件> 才运行; 文件不存在时先造一份 (十万条, 有配对、主题、人脸、人物、相簿), 之后重复使用。
/// 主线程一栏是它真正用掉的 CPU 时间, 机器忙时也比挂钟时间可信。
@MainActor
final class LibraryBenchTests: XCTestCase {
    private static let source = ProcessInfo.processInfo.environment["DEVELOPFILM_BENCH_LIBRARY"].map { URL(fileURLWithPath: $0) }
    private static var ready = false
    private var store: LibraryStore { .shared }

    override func setUp() async throws {
        try Harness.prepare()
        guard let source = Self.source else { throw XCTSkip("没有设置 DEVELOPFILM_BENCH_LIBRARY") }
        AnalysisQueue.shared.isPaused = true
        // 参数域只在本进程有效且优先: 以前的测试可能把别的取值留在了偏好设置里
        var d = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        d["mergePairs"] = true
        UserDefaults.standard.setVolatileDomain(d, forName: UserDefaults.argumentDomain)
        guard !Self.ready else { return }
        if !FileManager.default.fileExists(atPath: source.path) { try await Self.make(source) }
        // 必须在第一次用到 Catalog.shared 之前放好
        try FileManager.default.copyItem(at: source, to: Catalog.supportDirectory.appending(path: "Library.db"))
        Self.ready = true
    }

    // MARK: 造图库

    private static func make(_ url: URL) async throws {
        let n = Int(ProcessInfo.processInfo.environment["DEVELOPFILM_BENCH_PHOTOS"] ?? "") ?? 100_000
        let part = URL(fileURLWithPath: url.path + ".part")
        for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: part.path + s) }
        var seed: UInt64 = 42
        func random(_ k: Int) -> Int { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Int(seed >> 33) % k }
        func vector(_ count: Int) -> String {
            let v = (0..<count).map { _ in Float(random(2000)) / 1000 - 1 }
            return v.withUnsafeBytes { Data($0).base64EncodedString() }
        }
        do {
            let c = try Catalog(url: part)
            // 十张里三对 RAW+JPEG, 四张单独的 JPEG
            for start in stride(from: 0, to: n, by: 5000) {
                _ = try await c.importItems((start..<min(n, start + 5000)).map { i -> [String: Any] in
                    let k = i % 10, shot = k < 6 ? i / 10 * 10 + k / 2 : i, raw = k < 6 && k % 2 == 0
                    let name = String(format: "IMG_%05d.%@", shot % 100_000, raw ? "CR3" : "JPG")
                    return ["path": "/Volumes/照片/\(2015 + i * 10 / n)/\(i / 400)/\(name)", "name": name, "size": 20_000_000 + i, "mtime": 1.5e9 + Double(shot) * 40, "taken": 1.5e9 + Double(shot) * 40,
                            "width": 6960, "height": 4640, "camera": ["Canon EOS R6m3", "ILCE-7M4", "iPhone 17 Pro"][shot % 3], "lens": ["RF24-105mm F4 L IS USM", "FE 35mm F1.4 GM"][shot % 2], "iso": 400.0, "raw": raw]
                })
            }
            // 主题常见程度相差很大; 四成照片有 1~3 张脸
            let topics = ["people", "outdoor", "sky", "structure", "clothing", "adult", "plant", "tree", "building", "water"] + (0..<190).map { "topic_\($0)" }
            var faces = 0
            let shown = try await c.cells(AssetFilter()).map(\.id)
            let print = vector(768)
            for id in shown {
                let tags = Set((0..<8).map { _ in topics[min(random(200), random(200), random(200))] })
                let k = random(10) < 4 ? 1 + random(3) : 0
                faces += k
                try await c.saveAnalysis([
                    "id": id, "metrics": ["sharp": 0.3 + Double(random(700)) / 1000, "aesthetic": 0.4], "tags": tags.map { [$0, 0.8] as [Any] }, "print": print,
                    "faces": (0..<k).map { j in ["rect": [0.1 + 0.25 * Double(j), 0.1, 0.2, 0.3], "quality": 0.5 + Double(random(500)) / 1000, "eyes_open": 1.0, "gaze": 1.0, "sharp": 0.8, "embedding": vector(512)] as [String: Any] },
                ])
            }
            var people: [Int: [Int64]] = [:]
            for f in 1...max(1, faces) { people[min(random(300), random(300)), default: []].append(Int64(f)) }
            for (p, f) in people.sorted(by: { $0.key < $1.key }) { try await c.assignFaces(f, name: "人物\(p)") }
            for a in 0..<30 {
                let id = try await c.createAlbum("相簿 \(a)"), from = random(shown.count / 2)
                try await c.add(Array(shown[from..<min(shown.count, from + 100 + random(4000))]), toAlbum: id)
            }
            for r in 1...5 { try await c.mark(shown.filter { $0 % 23 == r }, rating: r, flag: r > 3 ? .pick : r < 2 ? .reject : Flag.none, favorite: r == 5) }
            var e = Edit()
            e.exposure = 0.3
            try await c.saveEdit(e, for: shown.filter { $0 % 10 == 1 })
            try await c.mark(shown.filter { $0 % 97 == 0 }, trashed: true)
            try await c.judge(strictness: 0.5)
            try await c.compact()
        }
        try FileManager.default.moveItem(at: part, to: url)
    }

    // MARK: 工具

    private func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
    private func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }
    private func report(_ name: String, _ v: [Double]) {
        let s = v.sorted()
        print("▪︎ " + name + String(format: ": 中位 %.1f 最小 %.1f 最大 %.1f ms (%d 次)", s[s.count / 2], s[0], s[s.count - 1], s.count))
    }
    /// 第一次不计
    private func sample(_ name: String, _ n: Int = 9, _ body: (Int) async throws -> Void) async throws {
        var (wall, main) = ([Double](), [Double]())
        for i in 0...n {
            let (t, c) = (now(), cpu())
            try await body(i)
            if i > 0 { wall.append(now() - t); main.append(cpu() - c) }
        }
        report(name, wall)
        report(name + " (主线程)", main)
    }
    /// 主线程每次被占住多久
    private final class Stalls: @unchecked Sendable {
        private let lock = NSLock()
        private var (on, worst) = (true, 0.0)
        init() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ on }) {
                    let t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), s = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { s.signal() }
                    s.wait()
                    let d = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t) / 1e6
                    lock.withLock { worst = max(worst, d) }
                    usleep(1000)
                }
            }
        }
        func stop() -> Double { lock.withLock { on = false; return worst } }
    }
    private func until(_ what: String, _ ok: () -> Bool) async throws {
        let end = Date.now.addingTimeInterval(30)
        while !ok() {
            guard Date.now < end else { throw CatalogError(message: "等待超时: \(what)") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    // MARK: 查询

    func test1Queries() async throws {
        let c = Catalog.shared
        let n = try await c.counts()
        print("▪︎ 图库: \(n), 人物 \(try await c.people().count), 相簿 \(try await c.albums().count)")
        try await sample("照片列表") { _ in _ = try await c.cells(AssetFilter()) }
        try await sample("侧栏计数") { _ in _ = try await c.counts() }
        try await sample("人物") { _ in _ = try await c.people() }
        try await sample("相簿") { _ in _ = try await c.albums() }
        try await sample("主题") { _ in _ = try await c.tags(limit: 40) }
        func find(_ name: String, _ change: (inout AssetFilter) -> Void) async throws {
            var f = AssetFilter()
            change(&f)
            let k = try await c.cells(f).count
            try await sample("\(name) (\(k) 张)", 5) { _ in _ = try await c.cells(f) }
        }
        try await find("搜索 1234") { $0.text = "1234" }
        try await find("搜索 天空") { $0.text = "天空" }
        try await find("搜索 人物12 canon") { $0.text = "人物12 canon" }
        try await find("按评分排序") { $0.sort = .score }
        try await find("按文件名排序") { $0.sort = .name }
        try await find("废纸篓") { $0.scope = .trash }
        let person = try await c.people()[0].id, album = try await c.albums()[0].id
        try await find("打开人物") { $0.scope = .person(person) }
        try await find("打开相簿") { $0.scope = .album(album) }
        try await find("打开主题") { $0.tag = "sky" }
    }

    // MARK: 界面

    private static var window: NSWindow?
    private func grid() async throws -> GridView {
        store.filter = AssetFilter()
        await store.reload()
        if Self.window == nil {
            // 只排版, 不显示到屏幕上
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 950), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: HStack(spacing: 0) { Sidebar().frame(width: 220); LibraryView() }.frame(width: 1500, height: 950))
            Self.window = w
        }
        func find(_ v: NSView?) -> GridView? { v as? GridView ?? v?.subviews.lazy.compactMap { find($0) }.first }
        try await until("网格") { Self.window?.contentView?.layoutSubtreeIfNeeded(); return find(Self.window?.contentView).map { $0.numberOfItems(inSection: 0) > 0 && !$0.visibleItems().isEmpty } ?? false }
        return find(Self.window?.contentView)!
    }
    /// 等界面跟上 store
    private func draw() async {
        await Task.yield()
        RunLoop.main.run(until: .now)
        Self.window?.contentView?.layoutSubtreeIfNeeded()
    }

    func test2Reload() async throws {
        _ = try await grid()
        try await sample("刷新, 无变化") { _ in await store.reload(); await draw() }
        // 库里改一张, 界面不知道 (相当于后台分析写入)
        let id = store.cells[500].id
        try await sample("刷新, 变了一张") { i in
            try await Catalog.shared.mark([id], rating: i % 5)
            await store.reload()
            await draw()
        }
        // 后台分析写入一张: 人物、主题与计数都要重新统计
        try await sample("刷新, 分析写入一张") { i in
            try await Catalog.shared.saveAnalysis(["id": id, "metrics": ["sharp": 0.5 + Double(i) / 100], "tags": [["sky", 0.9]], "print": "", "faces": [Any]()])
            await store.reload()
            await draw()
        }
        let worst = Stalls()
        for i in 0..<10 {
            try await Catalog.shared.mark([id], rating: i % 5)
            await store.reload()
            await draw()
        }
        report("刷新时主线程最长停顿", [worst.stop()])
    }

    func test3Mark() async throws {
        _ = try await grid()
        store.focus(store.cells[100].id)
        await draw()
        var (key, shown, settled, total) = ([Double](), [Double](), [Double](), [Double]())
        for i in 0..<9 {
            try await Task.sleep(for: .milliseconds(700)) // 等上一轮刷新结束
            let picks = store.counts!.picks, was = store.cell(store.focused)!.flag
            let (t, c) = (now(), cpu())
            store.mark(flag: was == .pick ? Flag.none : .pick)
            key.append(cpu() - c)
            await draw()
            shown.append(cpu() - c)
            try await until("标记 \(i)") { store.counts!.picks != picks }
            await draw()
            settled.append(now() - t)
            total.append(cpu() - c)
        }
        report("按键标记, 同步部分 (主线程)", key)
        report("按键标记, 到界面更新 (主线程)", shown)
        report("标记到刷新完成", settled)
        report("标记到刷新完成 (主线程, 含等待时的轮询)", total)
    }

    func test4SelectAll() async throws {
        let g = try await grid()
        var alone: [Double] = []
        try await sample("全选", 5) { _ in
            (store.focused, store.selection) = (store.cells[0].id, [store.cells[0].id])
            await draw()
            let c = cpu()
            g.selectAll(nil)
            alone.append(cpu() - c)
            await draw()
        }
        report("全选, selectAll 本身 (主线程)", alone)
        XCTAssertEqual(store.selection.count, store.cells.count)
        try await sample("取当前操作对象, 全选时", 5) { _ in XCTAssertEqual(store.targets.count, store.cells.count) }
        try await sample("全选时刷新, 无变化", 5) { _ in await store.reload(); await draw() }
        try await sample("全选后收藏 (到界面更新)", 3) { _ in store.toggleFavorite(); await draw(); try await Task.sleep(for: .seconds(2)) }
        (store.focused, store.selection) = (store.cells[0].id, [store.cells[0].id])
        try await sample("取当前操作对象, 选一张时") { _ in XCTAssertEqual(store.targets.count, 1) }
        await draw()
    }

    func test5Search() async throws {
        _ = try await grid()
        let all = store.cells.count
        for text in ["IMG_12", "IMG_123", "天空"] {
            try await sample("搜索 \(text) 并清空 (含 200 ms 防抖)", 4) { _ in
                store.filter.text = text
                try await until("结果") { store.cells.count != all }
                await draw()
                store.filter.text = ""
                await store.reload()
                await draw()
            }
        }
    }

    func test6Scroll() async throws {
        let g = try await grid(), scroll = g.enclosingScrollView!
        var steps: [Double] = []
        for i in 0..<240 {
            let c = cpu()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 200 * Double(i)))
            scroll.reflectScrolledClipView(scroll.contentView)
            g.layoutSubtreeIfNeeded()
            steps.append(cpu() - c)
            if i % 8 == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        report("滚动一步 (主线程)", steps)
        for i in 0..<20 { // 直接跳很远
            let c = cpu()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: g.frame.height * Double(i) / 20))
            scroll.reflectScrolledClipView(scroll.contentView)
            g.layoutSubtreeIfNeeded()
            steps[i] = cpu() - c
            try await Task.sleep(for: .milliseconds(5))
        }
        report("跳转 (主线程)", Array(steps.prefix(20)))
        try await sample("改变缩略图大小", 6) { i in store.gridSize = i % 2 == 0 ? 170 : 240; await draw() }
        store.gridSize = 170
        await draw()
    }
}
