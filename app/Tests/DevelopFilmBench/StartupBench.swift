@testable import DevelopFilm
import Metal
import SQLite3
import SwiftUI
import TestHarness
import XCTest

/// 启动各阶段耗时与内存占用。单例只在首次用到时创建, 所以启动用例每次都要单独起一个进程:
///   DEVELOPFILM_HOME=… CFFIXED_USER_HOME=… DEVELOPFILM_BENCH_PHOTOS=50000 swift test … --filter StartupBench/testLaunch
/// DEVELOPFILM_BENCH_LIBRARY 给出模板图库的位置, 不存在时现做一份。每次复制 (克隆) 一份来测: 新文件不在系统缓存里, 等于冷读。
@MainActor
final class StartupBench: XCTestCase {
    private static let env = ProcessInfo.processInfo.environment
    private var photos: Int { Int(Self.env["DEVELOPFILM_BENCH_PHOTOS"] ?? "") ?? 0 }

    override func setUp() async throws {
        guard Self.env["DEVELOPFILM_BENCH_STARTUP"] != nil else { throw XCTSkip("未设置 DEVELOPFILM_BENCH_STARTUP") }
        try Harness.prepare()
    }

    private func ms(_ body: () throws -> Void) rethrows -> Double {
        let t = CACurrentMediaTime()
        try body()
        return (CACurrentMediaTime() - t) * 1000
    }
    private func say(_ name: String, _ v: [Double], _ unit: String = "ms") {
        print("  [启动] \(name): " + v.map { String(format: "%.1f", $0) }.joined(separator: " ") + " \(unit)")
    }

    /// 体积接近真实: 每张一份特征、两张脸、两个标签, 三成有编辑
    private func template() async throws -> URL {
        let u = URL(fileURLWithPath: try XCTUnwrap(Self.env["DEVELOPFILM_BENCH_LIBRARY"]))
        if FileManager.default.fileExists(atPath: u.path) { return u }
        let made = URL(fileURLWithPath: u.path + ".making")
        do {
            let c = try Catalog(url: made)
            for from in stride(from: 0, to: photos, by: 10_000) {
                _ = try await c.importItems((from..<min(photos, from + 10_000)).map { n in
                    ["path": "/none/\(n / 500)/IMG_\(n).CR3", "name": "IMG_\(n).CR3", "size": n, "mtime": 0, "taken": Double(n * 7), "width": 6960, "height": 4640, "raw": true, "camera": "Canon EOS R6 Mark III"]
                })
            }
        }
        try? await Task.sleep(for: .milliseconds(300))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(made.path, &db), SQLITE_OK)
        let sql = """
        BEGIN;
        WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM s WHERE i<50) INSERT INTO people(name) SELECT 'P'||i FROM s;
        INSERT INTO prints SELECT id,randomblob(3072) FROM assets;
        INSERT INTO faces(asset,x,y,w,h,quality,eyes,gaze,sharp,person,v) SELECT id,0.1,0.1,0.2,0.2,0.5,0.5,0.5,0.5,1+id%50,randomblob(2048) FROM assets;
        INSERT INTO faces(asset,x,y,w,h,quality,eyes,gaze,sharp,person,v) SELECT id,0.5,0.1,0.2,0.2,0.5,0.5,0.5,0.5,1+id%49,randomblob(2048) FROM assets;
        INSERT INTO tags SELECT id,'t'||(id%40),0.5 FROM assets; INSERT INTO tags SELECT id,'u'||(id%30),0.5 FROM assets;
        UPDATE assets SET analyzed=1,metrics='{"sharp":0.9,"aesthetic":0.6}';
        UPDATE assets SET edit='{"pad":"'||hex(randomblob(200))||'"}' WHERE id%3=0; COMMIT;
        PRAGMA wal_checkpoint(TRUNCATE);
        """
        var why: UnsafeMutablePointer<CChar>?
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, &why), SQLITE_OK, why.map { String(cString: $0) } ?? "")
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        for t in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: made.path + t) }
        try FileManager.default.moveItem(at: made, to: u)
        return u
    }

    /// 分阶段: 打开、逐页检查、第一次列出照片。冷 = 刚克隆的文件, 热 = 紧接着再来
    func testStages() async throws {
        let from = try await template(), size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: from.path)[.size] as? Int)
        print("  [启动] \(photos) 张, 图库 \(size >> 20) MB")
        var t: [String: [Double]] = [:]
        for round in 0..<4 {
            let dir = URL.temporaryDirectory.appending(path: "df-start-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let db = dir.appending(path: "Library.db")
            try FileManager.default.copyItem(at: from, to: db)
            for kind in ["冷", "热", "热"] {
                var c: Catalog!
                t["\(kind) 1 打开", default: []].append(try ms { c = try Catalog(url: db) })
                t["\(kind) 2 检查", default: []].append(try ms { XCTAssertNil(try c.damage()) })
                let s = CACurrentMediaTime()
                let n = try await c.cells(AssetFilter()).count
                t["\(kind) 3 列出", default: []].append((CACurrentMediaTime() - s) * 1000)
                XCTAssertEqual(n, photos)
                let s2 = CACurrentMediaTime()
                async let a = c.counts(), p = c.people(), l = c.albums(), g = c.tags(limit: 40)
                _ = try await (a, p, l, g)
                t["\(kind) 4 侧栏", default: []].append((CACurrentMediaTime() - s2) * 1000)
                c = nil
                try? await Task.sleep(for: .milliseconds(50))
            }
            _ = round
        }
        for k in t.keys.sorted() { say(k, t[k]!) }
    }

    /// 与应用启动同一条路: 主线程上调用 reload(), 同时看主线程有没有被卡住
    func testLaunch() async throws {
        if photos > 0 {
            let to = Catalog.supportDirectory.appending(path: "Library.db")
            try? FileManager.default.removeItem(at: to)
            try FileManager.default.copyItem(at: try await template(), to: to)
        }
        var worst = 0.0, beat = CACurrentMediaTime()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(2))
        timer.setEventHandler { MainActor.assumeIsolated { let now = CACurrentMediaTime(); worst = max(worst, now - beat); beat = now } }
        timer.resume()
        try await Task.sleep(for: .milliseconds(100))
        worst = 0
        let s = CACurrentMediaTime()
        await LibraryStore.shared.reload()
        say("到第一份照片列表", [(CACurrentMediaTime() - s) * 1000])
        try await Task.sleep(for: .milliseconds(20))
        say("其间主线程最长停顿", [worst * 1000])
        timer.cancel()
        XCTAssertEqual(LibraryStore.shared.cells.count, photos)
        say("胶片目录", [ms { _ = FilmCatalog.films }])
        say("渲染器", [ms { _ = Renderer.shared }])
        say("内存: 启动后", [footprint()], "MB")
    }

    // MARK: 内存

    private func footprint() -> Double {
        var i = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &i) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
        return Double(i.ri_phys_footprint) / 1_048_576
    }
    private func peak() -> Double {
        var i = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &i) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
        return Double(i.ri_lifetime_max_phys_footprint) / 1_048_576
    }
    private func until(_ what: String, _ ok: () -> Bool) async throws {
        let end = Date.now.addingTimeInterval(60)
        while !ok() {
            guard Date.now < end else { throw CatalogError(message: "等待超时: \(what)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    private func gpu() -> Double { Double(Renderer.shared.device.currentAllocatedSize) / 1_048_576 }

    /// 依次打开几张真实 CR3 (引用原位置, 只读), 再看关闭后留下多少
    func testMemory() async throws {
        guard let folder = Self.env["DEVELOPFILM_BENCH_CR3"] else { throw XCTSkip("未设置 DEVELOPFILM_BENCH_CR3") }
        AnalysisQueue.shared.isPaused = true
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "CR3" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(6)
        say("内存: 空进程", [footprint()], "MB")
        _ = Renderer.shared
        say("内存: 有渲染器", [footprint(), gpu()], "MB (占用, GPU)")
        _ = try await Importer.shared.importItems(Array(files), mode: .reference) { _ in }
        let ids = try await Catalog.shared.cells(AssetFilter()).map(\.id)
        say("内存: 导入后", [footprint(), gpu()], "MB (占用, GPU)")
        var film = Edit.neutral
        (film.film, film.shadows) = (.init(), 30)
        for (i, id) in ids.enumerated() {
            if i % 2 == 1 { try await Catalog.shared.saveEdit(film, for: [id]) }
            let s = EditSession(assetID: id)
            s.resize(CGSize(width: 1440, height: 960), scale: 2)
            s.isEditing = true
            let t = CACurrentMediaTime()
            s.open()
            try await until("首帧") { s.hasFrame }
            let first = (CACurrentMediaTime() - t) * 1000
            try await until("解码") { s.isLoaded && !s.isDecoding && s.source?.isRaw == true }
            say("第 \(i + 1) 张: 首帧, 解码完, 占用, GPU", [first, (CACurrentMediaTime() - t) * 1000, footprint(), gpu()], "")
            s.close()
        }
        // 重新打开最后一张: 解码结果还在时, 清掉渲染缓存要多花多少
        for (name, trim) in [("都在", {}), ("清渲染缓存", { Renderer.shared.trimCaches() }), ("都在", {}), ("清渲染缓存", { Renderer.shared.trimCaches() })] as [(String, () -> Void)] {
            trim()
            let s = EditSession(assetID: ids[ids.count - 1])
            s.resize(CGSize(width: 1440, height: 960), scale: 2)
            s.isEditing = true
            let t = CACurrentMediaTime()
            s.open()
            try await until("首帧") { s.hasFrame }
            say("重新打开 (\(name)) 到首帧", [(CACurrentMediaTime() - t) * 1000])
            try await until("解码") { s.isLoaded && !s.isDecoding }
            s.close()
        }
        // 与应用里相同的计时与条件
        let idle = IdleTrim()
        LibraryStore.shared.openAsset = ids[0]
        idle.watch()
        LibraryStore.shared.openAsset = nil
        let start = CACurrentMediaTime()
        for wait in [0.0, 6, 9, 14, 60, 118, 125] {
            let left = wait - (CACurrentMediaTime() - start)
            if left > 0 { try await Task.sleep(for: .seconds(left)) }
            say("关闭后 \(Int(wait)) 秒: 占用, GPU", [footprint(), gpu()], "MB")
        }
        withExtendedLifetime(idle) {}
        say("峰值", [peak()], "MB")
    }

    // MARK: 面板

    /// 拖动滑块时, 每动一次界面要在主线程上重算多久。面板放在不显示的窗口里, 不抢焦点
    func testPanels() async throws {
        AnalysisQueue.shared.isPaused = true
        let photo = Harness.root.appending(path: "testdata/derived"), one = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: photo, includingPropertiesForKeys: nil).first { $0.pathExtension == "jpg" })
        _ = try await Importer.shared.importItems([one], mode: .reference) { _ in }
        let cells = try await Catalog.shared.cells(AssetFilter()), id = try XCTUnwrap(cells.first?.id)
        var film = Edit.neutral
        film.film = .init()
        try await Catalog.shared.saveEdit(film, for: [id])
        for (name, tab) in [("调整", EditSession.Tab.adjust), ("胶片", .film)] {
            let s = EditSession(assetID: id)
            s.resize(CGSize(width: 1440, height: 960), scale: 2)
            s.isEditing = true
            s.tab = tab
            s.open()
            try await until("解码") { s.hasFrame && !s.isDecoding }
            let view = NSHostingView(rootView: ScrollView {
                VStack(alignment: .leading, spacing: 10) { if tab == .film { FilmPanel(session: s) } else { AdjustPanel(session: s) } }.padding(14)
            }.frame(width: 310, height: 900))
            let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 310, height: 900), styleMask: .borderless, backing: .buffered, defer: true)
            w.isReleasedWhenClosed = false
            w.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .seconds(4)) // 胶片小样画完
            var set: [Double] = [], layout: [Double] = []
            for i in 0..<240 {
                set.append(ms { s.update("bench") { if tab == .film { $0.film?.filmEV = sin(Float(i) / 20) + 0.001 } else { $0.exposure = sin(Float(i) / 20) + 0.001 } } })
                layout.append(ms { view.layoutSubtreeIfNeeded(); view.displayIfNeeded() })
                try await Task.sleep(for: .milliseconds(8))
            }
            set.sort(); layout.sort()
            say("\(name)面板: 改值 中位/95%/最长", [set[120], set[228], set[239]])
            say("\(name)面板: 重算 中位/95%/最长", [layout[120], layout[228], layout[239]])
            s.close()
            w.close()
        }
    }
}
