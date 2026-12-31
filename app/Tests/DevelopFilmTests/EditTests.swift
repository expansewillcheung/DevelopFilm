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

    /// 旧照片的非零降噪保持原来的强度, 新编辑与重新拖动过的用新刻度
    func testOldNoiseKeepsItsScale() {
        let old = Edit(json: #"{"model":3,"noise":5,"colorNoise":20}"#)
        XCTAssertEqual([old.noiseScale, old.colorNoiseScale], [1, 1])
        XCTAssertEqual(Edit(json: old.json), old)
        XCTAssertEqual(Edit.neutral.applyingLook(of: old).denoise, old.denoise, "粘贴到别的照片也是同一个效果")
        XCTAssertTrue(Edit(json: #"{"model":3,"noise":0}"#).isNeutral, "没降噪的旧照片不能显示为已编辑")
        var e = old
        e.noise = 5
        XCTAssertEqual(e, old, "值没变就不换刻度")
        e.noise = 6
        XCTAssertEqual([e.noiseScale, e.colorNoiseScale], [2, 1], "只换拖动的那一个")
        (e.noise, e.colorNoise) = (0, 0)
        XCTAssertTrue(e.isNeutral)
        e.noise = 5
        XCTAssertEqual(Edit(json: e.json).noiseScale, 2)
        XCTAssertEqual(RawDecoder.strength(5, 1, from: 0.15), 0.05)
        XCTAssertEqual(RawDecoder.strength(0, 2, from: 0.15), 0.15)
        XCTAssertEqual(RawDecoder.strength(100, 2, from: 0.15), 1)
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
