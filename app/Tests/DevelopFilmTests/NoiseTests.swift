@testable import DevelopFilm
import ImageIO
import XCTest

/// 降噪在解码阶段完成, 自检只覆盖渲染阶段的字段, 所以在这里单独测
final class NoiseTests: TestCase {
    /// 左半有亮度噪点与彩色噪点的中灰, 右半是干净的黑白边缘
    private func noisy(_ shared: Int = 10, _ each: Int = 14) throws -> URL {
        let (w, h) = (1200, 800)
        let c = try XCTUnwrap(ImageSupport.bitmap(w, h, ImageSupport.sRGB)), p = try XCTUnwrap(c.data).assumingMemoryBound(to: UInt8.self)
        var seed: UInt32 = 9
        func noise(_ a: Int) -> Int { seed = seed &* 1_664_525 &+ 1_013_904_223; return Int(seed >> 16) % (2 * a + 1) - a }
        for y in 0..<h {
            for x in 0..<w {
                let q = p + y * c.bytesPerRow + x * 4, all = noise(shared)
                for k in 0..<3 { q[k] = x < w / 2 ? UInt8(clamping: 128 + all + noise(each)) : x < w * 3 / 4 ? 40 : 215 }
                q[3] = 255
            }
        }
        let u = dir.appending(path: "noisy-\(shared).png")
        let to = try XCTUnwrap(CGImageDestinationCreateWithURL(u as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(to, try XCTUnwrap(c.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
        return u
    }

    private func pixels(_ u: URL, _ noise: Float, _ color: Float) async throws -> (p: [SIMD4<Float>], w: Int, h: Int) {
        var e = Edit.neutral
        (e.noise, e.colorNoise) = (noise, color)
        let s = try await RawDecoder.shared.source(id: -20, path: u.path, edit: e, maxPixel: nil)
        let o = try await Renderer.shared.render(s, edit: e, viewport: fullFrame, size: s.fullSize, showFrame: false, histogram: false)
        return (try await Renderer.shared.pixels(of: o.texture), o.texture.width, o.texture.height)
    }

    /// 平坦区域内亮度与色差的标准差, 以及平均亮度
    private func grain(_ r: (p: [SIMD4<Float>], w: Int, h: Int), _ x: Range<Int>, _ y: Range<Int>) -> (luma: Float, chroma: Float, mean: Float) {
        var l: [Float] = [], c: [Float] = []
        for j in y { for i in x { let q = r.p[j * r.w + i]; l.append((q.x + q.y + q.z) / 3); c.append(q.x - q.y) } }
        func dev(_ v: [Float]) -> (Float, Float) { let m = v.reduce(0, +) / Float(v.count); return ((v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Float(v.count)).squareRoot(), m) }
        return (dev(l).0, dev(c).0, dev(l).1)
    }

    func testNoiseReductionOnJPEGAndPNG() async throws {
        let u = try noisy(), area = (100..<500, 100..<700)
        let raw = try await pixels(u, 0, 0), base = grain(raw, area.0, area.1)
        let full = try await pixels(u, 100, 0), most = grain(full, area.0, area.1)
        let color = try await pixels(u, 0, 100), clean = grain(color, area.0, area.1)
        print("  亮度噪点 \(base.luma) → \(most.luma); 彩色噪点 \(base.chroma) → \(clean.chroma), 其亮度 \(clean.luma)")
        XCTAssertLessThan(most.luma, base.luma * 0.75, "降噪 100 应明显减少噪点")
        XCTAssertLessThan(clean.chroma, base.chroma * 0.4, "彩色噪点应明显减少")
        XCTAssertEqual(clean.luma, base.luma, accuracy: base.luma * 0.25, "彩色降噪不应抹掉亮度细节")
        for g in [most, clean] { XCTAssertEqual(g.mean, base.mean, accuracy: 0.01, "整体亮度不变") }
        // 边缘仍然利落: 过渡两侧 6 个像素外已回到原值
        for (name, r) in [("降噪", full), ("彩色降噪", color)] {
            for (x, dark) in [(894, true), (906, false)] {
                let i = 400 * r.w + x
                XCTAssertEqual(r.p[i].y, raw.p[i].y, accuracy: 0.05, "\(name)使\(dark ? "暗" : "亮")侧边缘发糊")
            }
        }
    }

    /// 轻度噪点, 小强度: 至少不能比不降噪更花
    func testGentleNoiseReductionNeverAddsNoise() async throws {
        let u = try noisy(3, 4)
        func luma(_ n: Float) async throws -> Float { grain(try await pixels(u, n, 0), 100..<500, 100..<700).luma }
        let base = try await luma(0), low = try await luma(10), mid = try await luma(50)
        print("  轻度噪点 \(base), 强度 10 → \(low), 50 → \(mid)")
        XCTAssertLessThanOrEqual(low, base * 1.02)
        XCTAssertLessThan(mid, base * 0.6)
    }

    func testNoiseReductionOnRAW() async throws {
        let u = try TestData.photo("photos/iss042e297200.NEF") // 高感光夜景
        func shot(_ n: Float, _ c: Float, old: Bool = false) async throws -> (p: [SIMD4<Float>], w: Int, h: Int) {
            var e = Edit.neutral
            (e.noise, e.colorNoise) = (n, c)
            if old { e = Edit(json: "{\"model\":3,\"noise\":\(n)}") }
            let s = try await RawDecoder.shared.source(id: -21, path: u.path, edit: e, maxPixel: nil)
            let k = CGRect(x: 0.4, y: 0.1, width: 0.2, height: 0.2)
            let o = try await Renderer.shared.render(s, edit: e, viewport: k, size: CGSize(width: s.fullSize.width * k.width, height: s.fullSize.height * k.height), showFrame: false, histogram: false)
            return (try await Renderer.shared.pixels(of: o.texture), o.texture.width, o.texture.height)
        }
        /// 相邻像素之差, 不受画面本身明暗渐变影响
        func rough(_ r: (p: [SIMD4<Float>], w: Int, h: Int)) -> (luma: Float, chroma: Float) {
            var (l, c) = (Float(0), Float(0))
            for j in 0..<r.h { for i in 1..<r.w { let d = r.p[j * r.w + i] - r.p[j * r.w + i - 1]; l += abs(d.x + d.y + d.z) / 3; c += abs(d.x - d.y) } }
            let n = Float(r.h * (r.w - 1))
            return (l / n, c / n)
        }
        let base = rough(try await shot(0, 0)), a = rough(try await shot(100, 0)), b = rough(try await shot(0, 100))
        print("  RAW 亮度 \(base.luma) → \(a.luma); 彩色 \(base.chroma) → \(b.chroma)")
        XCTAssertLessThan(a.luma, base.luma * 0.95)
        XCTAssertLessThan(b.chroma, base.chroma * 0.95)
        XCTAssertGreaterThan(a.luma, 0)
        // 解码器默认已有约 0.15 的降噪: 滑块曾直接当作强度, 1 到 15 都比 0 更花
        var last = base.luma
        for n in [Float(1), 5, 15, 25, 50] {
            let now = rough(try await shot(n, 0)).luma
            print("  RAW 降噪 \(n): \(now)")
            XCTAssertLessThan(now, last, "降噪 \(n) 应比更小的值更干净")
            last = now
        }
        XCTAssertLessThan(a.luma, last)
        let old = rough(try await shot(5, 0, old: true)).luma
        print("  旧照片的降噪 5: \(old)")
        XCTAssertGreaterThan(old, base.luma * 1.01, "旧照片保持原来的画面")
    }
}
