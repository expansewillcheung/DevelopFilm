@testable import DevelopFilm
import CoreGraphics
import ImageIO
import XCTest

/// 要用到公用 (隔离的) 图库与编辑会话的用例: 只看自己导入的照片, 结束后清理
@MainActor
class LibraryTestCase: TestCase {
    let store = LibraryStore.shared

    /// 写一张 sRGB PNG; `color` 取 0...1 的编码值
    @discardableResult
    func png(_ name: String, _ w: Int = 96, _ h: Int = 64, _ color: (Float, Float) -> SIMD3<Float>) throws -> URL {
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let c = color(Float(x) / Float(max(w - 1, 1)), Float(y) / Float(max(h - 1, 1)))
                for k in 0..<3 { px[(y * w + x) * 4 + k] = UInt8((min(max(c[k], 0), 1) * 255).rounded()) }
            }
        }
        let data = try XCTUnwrap(CGDataProvider(data: Data(px) as CFData))
        let image = try XCTUnwrap(CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: ImageSupport.sRGB,
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: data, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let u = dir.appending(path: name)
        let to = try XCTUnwrap(CGImageDestinationCreateWithURL(u as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(to, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
        return u
    }

    /// 导入并让图库只显示这一批, 返回与 `urls` 同序的 id
    func library(_ urls: [URL]) async throws -> [Int64] {
        let queue = AnalysisQueue.shared
        queue.isPaused = true // 后台分析会改建议与版本
        await eventually("后台分析停下", seconds: 60) { !queue.isRunning }
        // 间隔一小时, 不会被当成连拍
        for (i, u) in urls.enumerated() {
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 3600)], ofItemAtPath: u.path)
        }
        let r = try await Importer.shared.importItems(urls, mode: .reference) { _ in }
        XCTAssertEqual(r.added, urls.count, "\(r.failed)")
        var f = AssetFilter()
        (f.scope, f.sort, f.ascending) = (.batch(r.batch), .taken, true)
        store.openAsset = nil
        store.filter = f
        await store.reload()
        let ids = store.cells.map(\.id)
        XCTAssertEqual(ids.count, urls.count)
        (store.selection, store.focused, store.copiedEdit, store.errorMessage) = ([], nil, nil, nil)
        store.undoManager.removeAllActions()
        addTeardownBlock { @MainActor [store] in
            store.cancelBatch()
            while store.batch != nil { try? await Task.sleep(for: .milliseconds(10)) }
            EditSession.current?.close()
            await EditSession.waitForSaves()
            (store.openAsset, store.isEditing, store.selection, store.focused, store.copiedEdit, store.errorMessage) = (nil, false, [], nil, nil, nil)
            store.undoManager.removeAllActions()
            try? await Catalog.shared.remove(ids, moveFilesToTrash: false)
            store.filter = AssetFilter()
            await store.reload()
            queue.isPaused = false
        }
        return ids
    }

    func open(_ id: Int64, editing: Bool) async -> EditSession {
        store.openAsset = id
        store.isEditing = editing
        let s = EditSession(assetID: id)
        s.open()
        await eventually("会话载入") { s.isLoaded && s.hasSource && !s.isDecoding }
        s.isEditing = editing
        return s
    }

    func edits(_ ids: [Int64]) async throws -> [Edit] {
        var out: [Edit] = []
        for id in ids { out.append(try await Catalog.shared.edit(for: id)) }
        return out
    }
    func save(_ e: Edit, _ id: Int64) async throws { try await Catalog.shared.saveEdit(e, for: [id]) }
    /// 等写入全部停下: 版本号 0.3 秒内不再变
    func settled(_ ids: [Int64]) async throws -> [Edit] {
        var last: [UInt32] = [], since = Date.now
        try await eventually("写入停下") {
            var now: [UInt32] = []
            for id in ids { now.append(try await Catalog.shared.detail(id)?.version ?? 0) }
            if now != last { (last, since) = (now, .now) }
            return Date.now.timeIntervalSince(since) > 0.3
        }
        return try await edits(ids)
    }
    func batchDone(_ seconds: Double = 30) async { await eventually("批量任务结束", seconds: seconds) { store.batch == nil } }
}

/// 批量同步与批处理
@MainActor
final class BatchTests: LibraryTestCase {
    /// 亮度各不相同的小图, 自动调整的结果也就各不相同
    private func photos(_ n: Int) async throws -> [Int64] {
        try await library((0..<n).map { i in
            let k = 0.25 + 0.7 * Float(i) / Float(max(n - 1, 1))
            return try png("p\(i).png") { x, y in SIMD3(x, x * 0.9 + 0.05 * y, x * 0.8) * k }
        })
    }

    /// 每张各不相同的裁剪、液化、祛瑕, 外加会被覆盖的旧影调
    private func own(_ i: Int) -> Edit {
        let v = Float(i) * 0.01
        var e = Edit.neutral
        e.crop = .init(x: 0.1 + v, y: 0.1, w: 0.5, h: 0.6, angle: 2, turns: i % 4, flipped: i % 2 == 0)
        e.strokes = [.init(tool: .push, radius: 0.05 + v, strength: 0.4, points: [0.3, 0.3, 0.4, 0.4])]
        e.spots = [.init(x: 0.2 + v, y: 0.3, radius: 0.02, sourceX: 0.5, sourceY: 0.5)]
        (e.exposure, e.saturation) = (-1 - v, 33)
        return e
    }
    private var look: Edit {
        var e = Edit.neutral
        (e.exposure, e.contrast, e.temp) = (0.8, 20, -15)
        e.curve = [.init(x: 0, y: 0.05), .init(x: 1, y: 0.95)]
        e.film = .init(film: "fujifilm_velvia_100", paper: nil, filmEV: 0.5)
        e.lut = .init(name: "不存在的 LUT", amount: 60)
        e.beauty.smooth = 40
        e.masks = [.init(kind: .linear, exposure: 1)]
        e.crop.w = 0.3
        e.spots = [.init(x: 0.9, y: 0.9, radius: 0.05, sourceX: 0.1, sourceY: 0.1)]
        return e
    }
    private func assertSynced(_ e: Edit, own o: Edit, _ look: Edit, _ text: String, line: UInt = #line) {
        XCTAssertEqual(e.crop, o.crop, "\(text): 裁剪应保留", line: line)
        XCTAssertEqual(e.strokes, o.strokes, "\(text): 液化应保留", line: line)
        XCTAssertEqual(e.spots, o.spots, "\(text): 祛瑕应保留", line: line)
        XCTAssertEqual([e.exposure, e.contrast, e.temp, e.saturation], [look.exposure, look.contrast, look.temp, look.saturation], "\(text): 影调", line: line)
        XCTAssertEqual(e.curve, look.curve, "\(text): 曲线", line: line)
        XCTAssertEqual(e.film, look.film, "\(text): 胶片", line: line)
        XCTAssertEqual(e.lut, look.lut, "\(text): LUT", line: line)
        XCTAssertEqual(e.beauty, look.beauty, "\(text): 美颜", line: line)
        XCTAssertEqual(e.masks, look.masks, "\(text): 蒙版", line: line)
    }

    // MARK: 粘贴与还原

    func testCopyThenPasteToSelection() async throws {
        let ids = try await photos(4), look = look
        try await save(look, ids[0])
        for i in 1...2 { try await save(own(i), ids[i]) }
        store.focus(ids[0])
        store.copyEdit()
        await eventually("拷贝") { store.copiedEdit == look }

        store.selection = [ids[1], ids[2]]
        store.pasteEdit()
        await batchDone()
        let after = try await edits(ids)
        XCTAssertEqual(after[0], look, "来源不变")
        for i in 1...2 { assertSynced(after[i], own: own(i), look, "第 \(i) 张") }
        XCTAssertTrue(after[3].isNeutral, "没选中的不动")

        store.undoManager.undo()
        try await eventually("一次撤销整批") { try await edits(ids) == [look, own(1), own(2), .neutral] }
        XCTAssertFalse(store.undoManager.canUndo, "整批只占一步")
        store.undoManager.redo()
        try await eventually("一次重做整批") { try await edits(ids) == after }
        store.undoManager.undo()
        try await eventually("重做后还能再撤销") { try await edits(ids) == [look, own(1), own(2), .neutral] }
        XCTAssertNil(store.errorMessage)
    }

    /// 网格据版本号换缩略图, 侧栏据计数显示「已编辑」
    func testEditedCountVersionAndThumbnail() async throws {
        let ids = try await photos(3)
        let edited = try XCTUnwrap(store.counts).edited
        let before = store.cells
        func brightness(_ c: AssetCell) async throws -> Double {
            let made = await ThumbnailService.shared.image(id: c.id, version: c.version, isEdited: c.isEdited, pixel: 64)
            let im = try XCTUnwrap(made)
            let bytes = try XCTUnwrap(im.dataProvider?.data) as Data
            return bytes.reduce(0) { $0 + Double($1) } / Double(bytes.count)
        }
        let dark = try await brightness(before[0])

        var look = Edit.neutral
        look.exposure = 2
        store.copiedEdit = look
        store.selection = [ids[0], ids[1]]
        store.pasteEdit()
        await batchDone()
        await eventually("计数增加") { store.counts?.edited == edited + 2 }
        XCTAssertEqual(store.cells.map(\.isEdited), [true, true, false])
        XCTAssertNotEqual(store.cells[0].version, before[0].version)
        XCTAssertNotEqual(store.cells[1].version, before[1].version)
        XCTAssertEqual(store.cells[2].version, before[2].version, "没动过的不必重做缩略图")
        let bright = try await brightness(store.cells[0])
        XCTAssertGreaterThan(bright, dark + 15, "缩略图跟上编辑")

        let pasted = store.cells
        store.undoManager.undo()
        await eventually("计数复原") { store.counts?.edited == edited }
        XCTAssertEqual(store.cells.map(\.isEdited), [false, false, false])
        XCTAssertNotEqual(store.cells[0].version, pasted[0].version, "撤销后缩略图也要换")
        let undone = try await brightness(store.cells[0])
        XCTAssertEqual(undone, dark, accuracy: 3)
    }

    func testBatchReset() async throws {
        let ids = try await photos(3)
        for i in 0...1 { try await save(own(i), ids[i]) }
        store.selection = Set(ids) // 含一张没编辑过的
        store.resetEdits()
        await batchDone()
        let after = try await edits(ids)
        XCTAssertTrue(after.allSatisfy(\.isNeutral))
        store.undoManager.undo()
        try await eventually("撤销还原") { try await edits(ids) == [own(0), own(1), .neutral] }
        XCTAssertNil(store.errorMessage)
    }

    /// 连按两次 ⌘Z, 不等前一次写完
    func testTwoBatchesUndoneInOrder() async throws {
        let ids = try await photos(40)
        store.selection = Set(ids)
        for v in [1, 2] as [Float] {
            var look = Edit.neutral
            look.exposure = v
            store.copiedEdit = look
            store.pasteEdit()
            await batchDone()
        }
        let twice = try await edits(ids)
        XCTAssertEqual(twice.map(\.exposure), Array(repeating: 2, count: 40))
        store.undoManager.undo()
        store.undoManager.undo()
        XCTAssertFalse(store.undoManager.canUndo)
        let back = try await settled(ids)
        knownBug("BUG-L2: 连按两次撤销时两批写入同时进行, 部分照片停在中间状态")
        XCTAssertEqual(back.map(\.exposure), Array(repeating: 0, count: 40))
    }

    /// 撤销后立刻重做, 不等撤销写完
    func testImmediateRedoAfterUndo() async throws {
        let ids = try await photos(6)
        var look = Edit.neutral
        look.exposure = 1
        store.copiedEdit = look
        store.selection = Set(ids)
        store.pasteEdit()
        await batchDone()
        store.undoManager.undo()
        store.undoManager.redo()
        let now = try await settled(ids)
        knownBug("BUG-L1: 撤销整批后马上重做, 重做内容还没读出来, 整批编辑丢失")
        XCTAssertEqual(now.map(\.exposure), Array(repeating: 1, count: 6))
    }

    /// 撤销时其中一张正打开着: 画面与数据库都要回去
    func testUndoBatchWhileOneIsOpen() async throws {
        let ids = try await photos(3)
        var look = Edit.neutral
        look.exposure = 1
        store.copiedEdit = look
        store.selection = Set(ids)
        store.pasteEdit()
        await batchDone()
        let s = await open(ids[1], editing: false)
        XCTAssertEqual(s.edit, look)
        store.undoManager.undo()
        await eventually("打开的这张回去") { s.edit.isNeutral }
        await s.flush()?.value
        try await eventually("全部回去") { try await edits(ids).allSatisfy(\.isNeutral) }
    }

    func testEmptySelection() async throws {
        let ids = try await photos(2)
        store.copiedEdit = look
        store.selection = []
        XCTAssertEqual(store.targets, [])
        store.pasteEdit()
        store.resetEdits()
        store.autoAdjust(beauty: false)
        store.autoAdjust(beauty: true)
        store.acceptSuggestions([])
        XCTAssertNil(store.batch)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.undoManager.canUndo, "没做事就不该多出一步撤销")
        // 之后仍能正常使用
        store.selection = [ids[0]]
        store.pasteEdit()
        await batchDone()
        let after = try await edits(ids)
        XCTAssertEqual(after[0].exposure, look.exposure)
        XCTAssertTrue(after[1].isNeutral)
    }

    // MARK: 自动调整

    func testBatchAutoAdjust() async throws {
        let dark = try png("dark.png") { x, y in SIMD3(repeating: 0.04 + 0.16 * x) }
        let bright = try png("bright.png") { x, y in SIMD3(repeating: 0.72 + 0.27 * x) }
        let ids = try await library([dark, bright])
        var mine = own(1)
        (mine.exposure, mine.saturation) = (0, 0)
        mine.film = .init()
        try await save(mine, ids[1])
        store.selection = Set(ids)
        store.autoAdjust(beauty: false)
        XCTAssertEqual(store.batch?.total, 2)
        await batchDone()
        let after = try await edits(ids)
        XCTAssertGreaterThan(after[0].exposure, 0.5, "暗的提亮")
        XCTAssertLessThan(after[1].exposure, -0.2, "亮的压暗")
        XCTAssertEqual([after[1].crop], [mine.crop])
        XCTAssertEqual(after[1].strokes, mine.strokes)
        XCTAssertEqual(after[1].spots, mine.spots)
        XCTAssertEqual(after[1].film, mine.film, "已选的胶片保留")
        XCTAssertNil(store.errorMessage)
        store.undoManager.undo()
        try await eventually("整批撤销") { try await edits(ids) == [.neutral, mine] }
    }

    func testCancelHalfwayCanBeUndone() async throws {
        let ids = try await photos(30)
        store.selection = Set(ids)
        store.autoAdjust(beauty: false)
        while let b = store.batch, b.done < 3 { await Task.yield() }
        store.cancelBatch()
        await batchDone()
        let n = try await edits(ids).count { !$0.isNeutral }
        XCTAssertGreaterThan(n, 0, "取消前的已经保存")
        XCTAssertLessThan(n, ids.count, "取消后不再继续")
        XCTAssertNil(store.errorMessage, "取消不是失败")
        store.undoManager.undo()
        try await eventually("已处理的部分可撤销") { try await edits(ids).allSatisfy(\.isNeutral) }
        XCTAssertFalse(store.undoManager.canUndo)

        // 取消后还能开始新的批量任务
        store.copiedEdit = look
        store.pasteEdit()
        await batchDone()
        let after = try await edits(ids)
        XCTAssertTrue(after.allSatisfy { $0.exposure == look.exposure })
    }

    func testMissingFileDoesNotStopTheRest() async throws {
        let ids = try await photos(5)
        let detail = try await Catalog.shared.detail(ids[2])
        try FileManager.default.removeItem(atPath: XCTUnwrap(detail).path)
        store.selection = Set(ids)
        store.autoAdjust(beauty: false)
        await batchDone()
        let after = try await edits(ids)
        XCTAssertEqual(after.map(\.isNeutral), [false, false, true, false, false])
        let text = try XCTUnwrap(store.errorMessage, "要告诉用户有照片没处理")
        XCTAssertTrue(text.contains("1 张"), text)
        store.undoManager.undo()
        try await eventually("其余仍可整批撤销") { try await edits(ids).allSatisfy(\.isNeutral) }
    }

    func testSecondBatchWaitsForTheFirst() async throws {
        let ids = try await photos(8)
        store.copiedEdit = look
        store.selection = Set(ids)
        store.autoAdjust(beauty: false)
        store.pasteEdit()
        store.resetEdits()
        XCTAssertEqual(store.batch?.title, "自动调整")
        await batchDone()
        let after = try await edits(ids)
        XCTAssertTrue(after.allSatisfy { !$0.isNeutral && $0.film == nil }, "进行中再触发的粘贴与还原都不应插进来")
        store.undoManager.undo()
        try await eventually("撤销") { try await edits(ids).allSatisfy(\.isNeutral) }
        XCTAssertFalse(store.undoManager.canUndo, "只有一步")
    }

    // MARK: 编辑中同步到所选

    func testSyncToSelectionWhileEditing() async throws {
        let ids = try await photos(4), look = look
        for i in 1...2 { try await save(own(i), ids[i]) }
        let s = await open(ids[0], editing: true)
        s.update("look") { $0 = look }
        s.endGesture()
        store.selection = Set(ids[0...2])
        XCTAssertEqual(s.syncTargets, Array(ids[1...2]))
        s.syncToSelection()
        XCTAssertNotNil(s.busy)
        await eventually("同步完成") { s.busy == nil }
        let others = Array(ids[1...3])
        let synced = try await edits(others)
        for i in 1...2 { assertSynced(synced[i - 1], own: own(i), look, "第 \(i) 张") }
        XCTAssertTrue(synced[2].isNeutral, "没选中的不动")

        s.undo()
        try await eventually("撤销同步") { try await edits(others) == [own(1), own(2), .neutral] }
        XCTAssertEqual(s.edit, look, "撤销同步不动本张")
        s.redo()
        try await eventually("重做同步") { try await edits(others) == synced }
        // 不等写完连续按
        s.undo()
        s.redo()
        s.undo()
        await EditSession.waitForSaves()
        let quick = try await edits(others)
        XCTAssertEqual(quick, [own(1), own(2), .neutral])
        s.undo()
        XCTAssertTrue(s.edit.isNeutral, "再撤销一步才是本张")
    }

    func testSyncCanBeUndoneAfterLeavingEditor() async throws {
        let ids = try await photos(3)
        try await save(own(1), ids[1])
        let s = await open(ids[0], editing: true)
        s.update("exposure") { $0.exposure = 1 }
        s.endGesture()
        store.selection = Set(ids)
        s.syncToSelection()
        await eventually("同步完成") { s.busy == nil }
        s.close()
        store.openAsset = nil
        await EditSession.waitForSaves()
        let after = try await edits(ids)
        XCTAssertEqual(after.map(\.exposure), [1, 1, 1])
        while store.undoManager.canUndo { store.undoManager.undo() }
        try await eventually("回到最初") { try await edits(ids) == [.neutral, own(1), .neutral] }
    }

    func testSyncWithNothingElseSelected() async throws {
        let ids = try await photos(2)
        let s = await open(ids[0], editing: true)
        s.update("exposure") { $0.exposure = 1 }
        s.syncToSelection()
        XCTAssertNil(s.busy)
        s.undo()
        XCTAssertTrue(s.edit.isNeutral, "没有多出一步空的同步")
        let other = try await Catalog.shared.edit(for: ids[1])
        XCTAssertTrue(other.isNeutral)
    }

    // MARK: AI 建议

    func testAcceptAllSuggestionsKeepsManualMarks() async throws {
        let ids = try await photos(5)
        // 0、2 建议选中, 1、3 建议淘汰, 4 未分析
        for (i, id) in ids.prefix(4).enumerated() {
            try await Catalog.shared.saveAnalysis(["id": id, "metrics": ["sharp": i % 2 == 0 ? 0.95 : 0.05, "aesthetic": 0.8], "faces": [Any](), "tags": [Any](), "print": ""])
        }
        try await Catalog.shared.judge(strictness: 0.5)
        try await Catalog.shared.mark([ids[2]], rating: 4, flag: .reject)
        try await Catalog.shared.mark([ids[3]], flag: .pick)
        await store.reload()
        XCTAssertEqual(store.cells.map(\.suggestion), [.pick, .reject, .pick, .reject, .none])

        func flags() async throws -> [Flag] {
            var f = AssetFilter()
            (f.scope, f.sort, f.ascending) = (store.filter.scope, .taken, true)
            return try await Catalog.shared.cells(f).map(\.flag)
        }
        let accepted: [Flag] = [.pick, .reject, .reject, .pick, .none], before: [Flag] = [.none, .none, .reject, .pick, .none]
        store.acceptSuggestions()
        XCTAssertEqual(store.cells.map(\.flag), accepted, "界面立即更新")
        try await eventually("落库") { try await flags() == accepted }
        store.undoManager.undo()
        XCTAssertEqual(store.cells.map(\.flag), before)
        try await eventually("撤销落库") { try await flags() == before }
        XCTAssertEqual(store.cells[2].rating, 4)
        store.undoManager.redo()
        try await eventually("重做落库") { try await flags() == accepted }
        XCTAssertFalse(store.undoManager.canRedo)
        // 没有可接受的了, 不再多出一步
        store.undoManager.removeAllActions()
        store.acceptSuggestions()
        XCTAssertFalse(store.undoManager.canUndo)
    }
}
