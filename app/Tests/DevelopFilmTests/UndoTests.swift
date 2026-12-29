@testable import DevelopFilm
import XCTest

/// 单张查看 (未进编辑) 时用快捷键改了编辑, ⌘Z 要能撤销
@MainActor
final class UndoTests: TestCase {
    func testPasteInViewerCanBeUndone() async throws {
        let store = LibraryStore.shared
        let d = try await importOne(TestData.small("burst-3.jpg"))
        await store.reload()
        store.openAsset = d.id
        let s = EditSession(assetID: d.id)
        s.open()
        defer { s.close(); store.openAsset = nil }
        await eventually("会话载入") { s.isLoaded && s.hasSource }

        var look = Edit.neutral
        look.exposure = 1
        store.copiedEdit = look
        store.pasteEdit()
        XCTAssertEqual(s.edit.exposure, 1)
        store.undoManager.undo()
        await eventually("撤销") { s.edit.exposure == 0 }
        store.undoManager.redo()
        await eventually("重做") { s.edit.exposure == 1 }

        // 离开这张之后仍能撤销, 直接写库
        await s.flush()?.value
        s.close()
        store.openAsset = nil
        store.undoManager.undo()
        try await eventually("离开后撤销") { try await Catalog.shared.edit(for: d.id).isNeutral }
    }
}
