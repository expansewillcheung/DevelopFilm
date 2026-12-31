@testable import DevelopFilm
import ImageIO
import XCTest

/// 蒙版与人脸的数量上限, 推荐胶片的预览, 换 LUT 后的缩略图
@MainActor
final class LimitTests: LibraryTestCase {
    private func gray(_ name: String = "gray.png") throws -> URL { try png(name, 300, 200) { x, y in SIMD3(0.2 + 0.6 * x, 0.3 + 0.3 * y, 0.5) } }

    func testMasksStopAtTheLimit() async throws {
        let ids = try await library([try gray("a.png"), try gray("b.png")])
        let s = await open(ids[0], editing: true)
        for _ in 0..<EditSession.maxMasks { s.addMask(.radial) }
        XCTAssertEqual(s.edit.masks.count, 16)
        XCTAssertNil(store.errorMessage)
        let (full, last) = (s.edit, s.selectedMask)
        s.addMask(.linear)
        XCTAssertEqual(s.edit, full, "第 17 个不会生效, 不能加进去")
        XCTAssertEqual(s.selectedMask, last)
        XCTAssertTrue(store.errorMessage?.contains("16") ?? false, "要说明原因: \(store.errorMessage ?? "没有提示")")
        store.errorMessage = nil
        // 粘贴与同步是整组替换, 两边各 16 个也不会加起来
        s.copyEdit()
        s.pasteEdit()
        XCTAssertEqual(s.edit.masks.count, 16)
        try await save(full, ids[1])
        s.flush()
        store.selection = Set(ids)
        s.syncToSelection()
        await eventually("同步结束") { s.busy == nil }
        let synced = try await settled(ids)
        XCTAssertEqual(synced.map(\.masks.count), [16, 16])
        _ = s.deleteSelection()
        s.addMask(.linear)
        XCTAssertEqual(s.edit.masks.last?.kind, .linear, "删掉一个后又能添加")
    }

    /// 12 张脸的拼图: 只处理 8 张, 并且要让界面知道还有更多
    func testMoreFacesThanTheLimit() async throws {
        try XCTSkipUnless(ImageSupport.hasNeuralEngine, "虚拟机没有神经引擎")
        let image = try XCTUnwrap(ImageSupport.thumbnail(try TestData.photo("photos/portrait-1.jpg"), pixel: 600))
        func tiled(_ name: String, _ across: Int, _ down: Int) throws -> URL {
            let (w, h) = (image.width, image.height)
            let c = try XCTUnwrap(ImageSupport.bitmap(w * across, h * down, ImageSupport.sRGB))
            for i in 0..<(across * down) { c.draw(image, in: CGRect(x: i % across * w, y: i / across * h, width: w, height: h)) }
            let u = dir.appending(path: name)
            let to = try XCTUnwrap(CGImageDestinationCreateWithURL(u as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(to, try XCTUnwrap(c.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(to))
            return u
        }
        let ids = try await library([try tiled("many.png", 4, 3), try tiled("few.png", 2, 1)])
        for (id, count, more) in [(ids[0], 8, true), (ids[1], 2, false), (ids[0], 8, true)] { // 第三次读缓存
            RawDecoder.shared.trimCaches()
            let s = await open(id, editing: true)
            s.tab = .portrait
            await eventually("人像分析", seconds: 60) { s.isPeopleReady }
            XCTAssertEqual(s.source?.faces.count, count)
            XCTAssertEqual(s.hasMoreFaces, more)
            s.close()
        }
    }

    /// 推荐条目的缩略图就是点选后的画面; 下方卡片仍用默认相纸
    func testPickPreviewUsesRecommendedLook() async throws {
        let ids = try await library([try gray()])
        var e = Edit.neutral
        e.film = .init(film: "kodak_ektar_100", grain: 0, amount: 60)
        // 点选后会沿用的成片方式与冲洗
        e.film?.output = .scan
        e.film?.push = 1
        try await save(e, ids[0])
        let s = await open(ids[0], editing: true)
        s.tab = .film
        await eventually("推荐与预览", seconds: 60) { s.pickPreviews.count == 3 && s.filmPreviews.count == FilmCatalog.films.count }
        let picks = Array(try XCTUnwrap(s.report).films.prefix(3)), shown = s.pickPreviews, cards = s.filmPreviews
        let path = try await XCTUnwrapAsync(await Catalog.shared.detail(ids[0])).path
        let src = try await RawDecoder.shared.source(id: ids[0], path: path, edit: .neutral, maxPixel: 512)
        func bytes(_ i: CGImage?) throws -> Data {
            let i = try XCTUnwrap(i), c = try XCTUnwrap(ImageSupport.bitmap(i.width, i.height, ImageSupport.sRGB))
            c.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height))
            return Data(bytes: try XCTUnwrap(c.data), count: c.bytesPerRow * i.height)
        }
        func rendered(_ look: Edit.FilmLook?) async throws -> Data {
            var e = Edit.neutral
            e.film = look
            let o = try await Renderer.shared.render(src, edit: e, viewport: fullFrame, size: CGSize(width: 320, height: 213), showFrame: false, histogram: false)
            return try bytes(await TexturePresenter.shared.image(o.texture))
        }
        for p in picks {
            let f = try XCTUnwrap(FilmCatalog.profile(p.film))
            print("  推荐 \(p.film) 相纸 \(p.paper ?? "无") 曝光 \(p.filmEV)")
            let card = try await rendered(EditSession.defaultLook(f))
            XCTAssertEqual(try bytes(cards[p.film]), card, "\(p.film): 卡片保持默认参数")
            s.chooseFilm(f, pick: p)
            let chosen = try await rendered(s.edit.film)
            XCTAssertEqual(try bytes(shown[p.film]), chosen, "\(p.film): 缩略图应与点选后一致")
            XCTAssertNotEqual(chosen, card)
            s.undo()
        }
    }
    private func bright(_ name: String) throws -> URL { try png(name, 256, 128) { x, _ in SIMD3(repeating: 0.7 + 0.25 * x) } }
    private func install(inverted: Bool) throws -> String {
        let u = dir.appending(path: "t-thumb.cube")
        let rows = (0..<8).map { i in [i & 1, i >> 1 & 1, i >> 2].map { String(inverted ? 1 - $0 : $0) }.joined(separator: " ") }
        try Data(("LUT_3D_SIZE 2\n" + rows.joined(separator: "\n") + "\n").utf8).write(to: u)
        addTeardownBlock { try? FileManager.default.removeItem(at: Catalog.supportDirectory.appending(path: "LUTs/t-thumb.cube")) }
        return try Renderer.importLUT(u)
    }

    /// 网格缩略图按版本号缓存: 换了 LUT 内容, 内存与磁盘上的旧图都不能再用
    func testThumbnailsFollowReimportedLUT() async throws {
        let ids = try await library([try bright("a.png"), try bright("b.png")])
        var e = Edit.neutral
        e.lut = .init(name: try install(inverted: false))
        try await save(e, ids[0])
        e.lut = nil
        e.exposure = 0.1
        try await save(e, ids[1])
        func version(_ i: Int) async throws -> UInt32 { try await XCTUnwrapAsync(await Catalog.shared.detail(ids[i])).version }
        func light(_ v: UInt32) async throws -> Float {
            let im = try await XCTUnwrapAsync(await ThumbnailService.shared.image(id: ids[0], version: v, isEdited: true, pixel: 256))
            let c = try XCTUnwrap(ImageSupport.bitmap(1, 1, ImageSupport.sRGB))
            c.interpolationQuality = .high
            c.draw(im, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return Float(try XCTUnwrap(c.data).assumingMemoryBound(to: UInt8.self)[1]) / 255
        }
        let (old, other) = (try await version(0), try await version(1))
        let bright = try await light(old)
        XCTAssertGreaterThan(bright, 0.6)
        _ = try install(inverted: true)
        try await eventually("版本号更新") { try await version(0) > old }
        let new = try await version(0), dark = try await light(new)
        XCTAssertLessThan(dark, 0.4)
        _ = await ThumbnailService.shared.usage() // 等写盘排完
        ThumbnailService.shared.trimMemory() // 相当于重启, 只剩磁盘缓存
        let again = try await light(new), untouched = try await version(1)
        XCTAssertLessThan(again, 0.4)
        XCTAssertEqual(untouched, other, "没用到它的照片不重新生成")
        await eventually("网格换上新版本") { self.store.cells.first { $0.id == ids[0] }?.version == new }
    }
    private func XCTUnwrapAsync<T>(_ v: T?) throws -> T { try XCTUnwrap(v) }
}
