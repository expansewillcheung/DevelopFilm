@testable import DevelopFilm
import XCTest

/// 编辑数据与几何, 不需要 GPU
final class EditTests: TestCase {
    func testRoundTrip() {
        var e = Edit.neutral
        (e.exposure, e.temp, e.crop.angle) = (1.25, -30, 3)
        e.film = .init()
        e.film?.paper = nil
        e.masks = [.init(kind: .radial, exposure: 1)]
        e.strokes = [.init(tool: .bloat, points: [0.1, 0.2])]
        XCTAssertEqual(Edit(json: e.json), e)
        XCTAssertTrue(Edit(json: nil).isNeutral)
        XCTAssertTrue(Edit(json: "不是 JSON").isNeutral)
    }

    /// 旧版本或损坏的字段只影响它自己
    func testDamagedFieldKeepsTheRest() {
        let e = Edit(json: #"{"exposure":2,"contrast":"坏","以后的字段":1,"beauty":{"smooth":40}}"#)
        XCTAssertEqual(e.exposure, 2)
        XCTAssertEqual(e.contrast, 0)
        XCTAssertEqual(e.beauty.smooth, 40)
        XCTAssertEqual(e.beauty.pores, 80, "缺少的字段用默认值")
    }

    /// 回归: 混进一个 NaN 曾让整份编辑存成空的
    func testNaNLosesOnlyThatField() {
        var e = Edit.neutral
        (e.exposure, e.contrast) = (.nan, 25)
        let back = Edit(json: e.json)
        XCTAssertEqual(back.contrast, 25)
        XCTAssertEqual(back.exposure, 0)
    }

    /// 0.7.0 及以前保存的编辑: 颗粒与分级色相换算成新数值, 画面才不会变
    func testOldEditsKeepTheirLook() {
        let e = Edit(json: #"{"film":{"film":"kodak_ektar_100","grain":1.5},"gradeShadows":{"hue":60,"amount":40,"lum":5},"gradeMidtones":{"hue":0,"amount":0,"lum":0},"gradeHighlights":{"hue":350,"amount":10,"lum":0}}"#)
        XCTAssertEqual(e.film?.grain ?? 0, 3.36, accuracy: 1e-4)
        XCTAssertEqual(e.gradeShadows.hue, 1.833 * 180 / .pi, accuracy: 1e-3)
        XCTAssertEqual(e.gradeShadows.amount, 40)
        XCTAssertEqual(e.gradeMidtones, .init(), "没有分级的区域不能显示为已修改")
        XCTAssertEqual(e.gradeHighlights.hue, (5.934 + (0.506 + 2 * .pi - 5.934) * 50 / 60) * 180 / .pi - 360, accuracy: 1e-3)
        XCTAssertEqual(Edit(json: #"{"film":{"film":"kodak_ektar_100"}}"#).film?.grain ?? 0, 2.24, accuracy: 1e-4, "缺省的颗粒也是旧强度")
        XCTAssertEqual(Edit(json: e.json), e, "只换算一次")
        XCTAssertEqual(Edit(json: "{}"), .neutral)
        XCTAssertEqual(e.film?.emulsion, 1, "已有照片保留原来的锐度与颗粒")
        let build9 = Edit(json: #"{"model":2,"film":{"film":"kodak_ektar_100","grain":1}}"#)
        XCTAssertEqual(build9.film?.emulsion, 1)
        XCTAssertEqual(build9.film?.grain, 1, "build 9 的颗粒已是新单位")
        XCTAssertEqual(Edit.FilmLook().emulsion, 2, "新套用的胶片按厂商数据")
        // 自动调整与追色给出的部分字段已经是新数值
        var n = Edit.neutral
        n.merge(["gradeShadows": ["hue": 60.0, "amount": 40.0]])
        XCTAssertEqual(n.gradeShadows.hue, 60)
    }

    func testPastedLookKeepsCropAndRetouch() {
        var a = Edit.neutral, b = Edit.neutral
        (a.exposure, a.crop.w) = (1, 0.3)
        b.crop.w = 0.8
        b.spots = [.init(x: 0.1, y: 0.1, radius: 0.01, sourceX: 0.2, sourceY: 0.2)]
        let r = b.applyingLook(of: a)
        XCTAssertEqual(r.exposure, 1)
        XCTAssertEqual(r.crop.w, 0.8)
        XCTAssertEqual(r.spots.count, 1)
    }

    /// 画笔落点依赖这对变换互逆
    func testGeometryIsInvertible() {
        for turns in 0..<4 {
            for flipped in [false, true] {
                for angle in [Float(-20), 0, 7] {
                    var c = Edit.Crop()
                    (c.turns, c.flipped, c.angle, c.x, c.y, c.w, c.h) = (turns, flipped, angle, 0.1, 0.2, 0.6, 0.5)
                    let g = Geometry(source: CGSize(width: 6000, height: 4000), crop: c)
                    let p = CGPoint(x: 0.3, y: 0.8), q = p.applying(g.outputToSource).applying(g.sourceToOutput)
                    XCTAssertEqual(q.x, p.x, accuracy: 1e-9)
                    XCTAssertEqual(q.y, p.y, accuracy: 1e-9)
                }
            }
        }
    }

    /// 拉直后自动裁剪不能露出空白角
    func testStraightenHasNoBlankCorners() {
        for (w, h) in [(6000.0, 4000.0), (4000, 6000), (6000, 120)] {
            for angle in stride(from: Float(-45), through: 45, by: 9) {
                var c = Edit.Crop()
                c.angle = angle
                c = Geometry.inscribed(source: CGSize(width: w, height: h), crop: c)
                let t = Geometry(source: CGSize(width: w, height: h), crop: c).outputToSource
                for corner in [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)] {
                    let p = corner.applying(t)
                    XCTAssertTrue((-0.001...1.001).contains(p.x) && (-0.001...1.001).contains(p.y), "\(w)×\(h) \(angle)° \(p)")
                }
            }
        }
    }

    func testFilmCatalog() {
        XCTAssertEqual(FilmCatalog.films.count, 20)
        XCTAssertEqual(FilmCatalog.papers.count, 8)
        for f in FilmCatalog.films where !f.positive { XCTAssertNotNil(f.targetPrint.flatMap(FilmCatalog.profile), f.name) }
    }
}

/// 原文件打不开时的编辑会话, 不需要窗口
@MainActor
final class MissingOriginalTests: TestCase {
    /// 导入后删掉原文件, 等会话报告打不开
    private func openMissing(_ edit: Edit? = nil) async throws -> (EditSession, AssetDetail) {
        let d = try await importOne(TestData.small("burst-3.jpg"))
        if let edit { try await Catalog.shared.saveEdit(edit, for: [d.id]) }
        try FileManager.default.removeItem(at: d.url)
        LibraryStore.shared.errorMessage = nil
        let s = EditSession(assetID: d.id)
        s.open()
        await eventually("报告打不开") { s.loadError != nil && !s.isDecoding }
        return (s, d)
    }

    /// 说明显示在画布上, 不弹提示框; 重新打开后编辑还在
    func testReportsInPlaceAndReopens() async throws {
        var e = Edit.neutral
        e.exposure = 1
        let (s, d) = try await openMissing(e)
        XCTAssertTrue(s.isLoaded)
        XCTAssertFalse(s.hasSource)
        XCTAssertNil(LibraryStore.shared.errorMessage, "逐张翻看时不能每张都弹提示")
        XCTAssertEqual(s.edit, e)

        try FileManager.default.copyItem(at: TestData.small("burst-3.jpg"), to: d.url)
        s.close()
        let again = EditSession(assetID: d.id)
        again.open()
        defer { again.close() }
        await eventually("重新载入") { again.hasSource && !again.isDecoding }
        XCTAssertNil(again.loadError)
        XCTAssertEqual(again.edit, e)
        XCTAssertTrue(EditSession.current === again)
    }

    /// 没有画面尺寸时换算会除以零, NaN 不能进编辑
    func testCropAndStrokesNeedASource() async throws {
        let (s, _) = try await openMissing()
        defer { s.close() }
        s.setAspect(1.5)
        XCTAssertNil(s.cropAspect)
        for tool in [EditSession.Tool.liquify, .heal] {
            s.tool = tool
            s.beginStroke(at: CGPoint(x: 10, y: 10))
            s.continueStroke(to: CGPoint(x: 80, y: 80))
            s.endStroke()
        }
        XCTAssertEqual(s.edit, .neutral)
        XCTAssertFalse(s.canUndo)
    }
}
