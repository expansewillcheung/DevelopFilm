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
