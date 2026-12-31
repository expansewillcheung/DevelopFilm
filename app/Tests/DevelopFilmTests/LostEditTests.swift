@testable import DevelopFilm
import XCTest

/// 不丢编辑: 几处同时改同一张、写库失败、切走与退出时, 用户改过的都要留下, 留不下的要说出来
@MainActor
final class LostEditTests: LibraryTestCase {
    private func photos(_ n: Int) async throws -> [Int64] {
        try await library((0..<n).map { i in try png("p\(i).png") { x, y in SIMD3(x, x * 0.9 + 0.05 * y, x * 0.8) * 0.4 } })
    }
    private func exposure(_ v: Float) -> Edit {
        var e = Edit.neutral
        e.exposure = v
        return e
    }

    private func sql(_ text: String) throws {
        let p = Process()
        p.executableURL = URL(filePath: "/usr/bin/sqlite3")
        p.arguments = ["-cmd", ".timeout 5000", Catalog.supportDirectory.appending(path: "Library.db").path, text]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, text)
    }
    /// 让这几张的某一列写不进去, 直到 `repair`
    private func breakWrites(of column: String = "edit", _ ids: [Int64]) throws {
        try sql("CREATE TRIGGER t_test_fail BEFORE UPDATE OF \(column) ON assets WHEN new.id IN (\(ids.map(String.init).joined(separator: ","))) BEGIN SELECT RAISE(ABORT, '测试: 写不进去'); END;")
        addTeardownBlock { @MainActor in try self.repair() }
    }
    private func repair() throws { try sql("DROP TRIGGER IF EXISTS t_test_fail;") }

    // MARK: 同一张照片被两处修改

    /// 批量任务轮到之前打开了其中一张: 画面要跟上, 之后的编辑也不能把批量结果盖掉
    func testBatchReachesThePhotoThatIsOpen() async throws {
        let ids = try await photos(3)
        let s = await open(ids[1], editing: false)
        store.openAsset = nil
        store.selection = Set(ids)
        store.copiedEdit = exposure(1)
        store.pasteEdit()
        store.openAsset = ids[1]
        await batchDone()
        XCTAssertEqual(s.edit.exposure, 1, "打开着的这张也要变")
        s.update("saturation") { $0.saturation = 33 }
        await s.flush()?.value
        let after = try await edits(ids)
        XCTAssertEqual(after.map(\.exposure), [1, 1, 1], "继续编辑不能盖掉批量结果")
        XCTAssertEqual(after[1].saturation, 33)
    }

    /// 自动调整一张要算一会儿, 期间用户又改了这张
    func testEditMadeWhileBatchIsComputing() async throws {
        let ids = try await photos(2)
        let s = await open(ids[0], editing: false)
        store.openAsset = nil
        store.selection = Set(ids)
        store.autoAdjust(beauty: false)
        store.openAsset = ids[0]
        for _ in 0..<5 { await Task.yield() }
        s.update("spots") { $0.spots = [.init(x: 0.2, y: 0.3, radius: 0.02, sourceX: 0.5, sourceY: 0.5)] }
        await s.flush()?.value
        await batchDone()
        await s.flush()?.value
        let after = try await edits(ids)
        XCTAssertEqual(after[0].spots.count, 1, "用户刚改的要留下")
        XCTAssertNotEqual(after[0].exposure, 0, "自动调整也要生效")
        XCTAssertEqual(s.edit, after[0], "画面与图库一致")
    }

    func testSyncReachesThePhotoOpenedMeanwhile() async throws {
        let ids = try await photos(3)
        let s = await open(ids[0], editing: true)
        s.update("exposure") { $0.exposure = 1 }
        s.endGesture()
        await s.flush()?.value
        let next = await open(ids[1], editing: true)
        store.selection = Set(ids)
        s.syncToSelection()
        s.close()
        await eventually("同步完成") { s.busy == nil }
        XCTAssertEqual(next.edit.exposure, 1)
        next.update("saturation") { $0.saturation = 33 }
        await next.flush()?.value
        let after = try await edits(ids)
        XCTAssertEqual(after.map(\.exposure), [1, 1, 1])
        XCTAssertEqual(after[1].saturation, 33)
    }

    /// 点了自动增强就翻到别的照片又翻回来: 迟到的结果不能盖掉回来后的编辑
    func testLateAutoResultKeepsNewerEdits() async throws {
        let ids = try await photos(2)
        let first = await open(ids[0], editing: false)
        first.autoAdjust()
        first.close()
        let again = await open(ids[0], editing: false)
        again.update("saturation") { $0.saturation = 33 }
        await again.flush()?.value
        await eventually("自动增强算完") { first.busy == nil }
        try await Task.sleep(for: .seconds(1)) // 超过保存的防抖
        await EditSession.waitForSaves()
        await again.flush()?.value
        let saved = try await edits([ids[0]]), after = saved[0]
        XCTAssertEqual(after.saturation, 33, "回来后的编辑要留下")
        XCTAssertNotEqual(after.exposure, 0, "自动增强也要生效")
        XCTAssertEqual(again.edit, after, "画面与图库一致")
    }

    /// 刚改完就拷贝, 拷到的要是眼前的样子
    func testCopyInViewerTakesWhatIsOnScreen() async throws {
        let ids = try await photos(1)
        let s = await open(ids[0], editing: false)
        s.update("paste") { $0.exposure = 1 }
        store.copyEdit()
        await eventually("拷贝") { store.copiedEdit != nil }
        XCTAssertEqual(store.copiedEdit?.exposure, 1)
    }

    // MARK: 写不进去

    func testFailedSaveIsTriedAgain() async throws {
        let ids = try await photos(1)
        let s = await open(ids[0], editing: false)
        try breakWrites(ids)
        s.update("exposure") { $0.exposure = 1 }
        await s.flush()?.value
        await eventually("告诉用户") { store.errorMessage != nil }
        try repair()
        s.close()
        await EditSession.waitForSaves()
        let after = try await edits(ids)
        XCTAssertEqual(after[0].exposure, 1, "离开前要再存一次")
    }

    func testOneFailureDoesNotStopUndo() async throws {
        let ids = try await photos(3)
        store.selection = Set(ids)
        store.copiedEdit = exposure(1)
        store.pasteEdit()
        await batchDone()
        try breakWrites([ids[0]])
        store.undoManager.undo()
        await eventually("告诉用户") { store.errorMessage != nil }
        let after = try await settled(ids)
        XCTAssertEqual(after.map(\.exposure), [1, 0, 0], "其余照样撤销")
        XCTAssertTrue(store.errorMessage?.contains("1 张") == true, store.errorMessage ?? "")
    }

    func testOneFailureDoesNotStopSync() async throws {
        let ids = try await photos(4)
        let s = await open(ids[0], editing: true)
        s.update("exposure") { $0.exposure = 1 }
        s.endGesture()
        await s.flush()?.value
        store.selection = Set(ids)
        try breakWrites([ids[1]])
        s.syncToSelection()
        await eventually("同步完成") { s.busy == nil }
        let after = try await edits(ids)
        XCTAssertEqual(after.map(\.exposure), [1, 0, 1, 1], "其余照样同步")
        XCTAssertTrue(store.errorMessage?.contains("1 张") == true, store.errorMessage ?? "")
        s.undo()
        try await eventually("已同步的可撤销") { try await edits(ids).map(\.exposure) == [1, 0, 0, 0] }

        // 撤销与重做时个别写不进去, 其余照样完成
        store.errorMessage = nil
        try repair()
        try breakWrites([ids[2]])
        s.redo()
        await EditSession.waitForSaves()
        let redone = try await edits(ids)
        XCTAssertEqual(redone.map(\.exposure), [1, 0, 0, 1])
        XCTAssertTrue(store.errorMessage?.contains("1 张") == true, store.errorMessage ?? "")
    }

    /// 标记先改界面后写库; 写不进去时界面要退回真实状态
    func testFailedMarkFallsBackToTheLibrary() async throws {
        let ids = try await photos(2)
        try breakWrites(of: "rating", [ids[0]])
        store.mark([ids[0]], rating: 5)
        XCTAssertEqual(store.cells[0].rating, 5)
        await eventually("告诉用户") { store.errorMessage != nil }
        await eventually("退回") { store.cells[0].rating == 0 }
    }

    // MARK: 退出

    /// 不用 async: 退出是在事件处理里同步发生的, 主线程一直被占着
    func testQuitWaitsForMarks() throws {
        var ids: [Int64] = []
        let ready = expectation(description: "导入")
        Task { ids = try await photos(3); ready.fulfill() }
        wait(for: [ready], timeout: 60)
        guard ids.count == 3 else { return XCTFail("没有导入") }
        for n in 1...3 { store.mark([ids[n - 1]], rating: n) }
        EditSession.flushBlocking()

        nonisolated(unsafe) var saved: [Int?] = []
        let read = DispatchSemaphore(value: 0)
        Task.detached { [ids] in
            for id in ids { saved.append(try? await Catalog.shared.detail(id)?.rating) }
            read.signal()
        }
        XCTAssertEqual(read.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(saved, [1, 2, 3])
    }
}
