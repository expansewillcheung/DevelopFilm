@testable import DevelopFilm
import CoreImage
import XCTest

/// 解码的排队、取消与出图顺序
@MainActor
final class DecodeFlowTests: TestCase {
    /// 快速翻过一批 RAW: 曾因并发线程全堵在 Core Image 的锁上而永久卡死
    func testFlippingThroughRawsNeverHangs() async throws {
        let u = try TestData.photo("photos/iss042e297200.NEF")
        let done = expectation(description: "最后一张解码完")
        let work = Task {
            // 编号不同就不共用缓存, 等于翻过 16 张不同的照片
            for i in 0..<16 {
                let t = Task { for try await _ in RawDecoder.shared.sources(id: Int64(-500 - i), path: u.path, edit: .neutral, maxPixel: 3840) {} }
                try await Task.sleep(for: .milliseconds(100))
                if i < 15 { t.cancel() } else { try await t.value; done.fulfill() }
            }
        }
        await fulfillment(of: [done], timeout: 60)
        work.cancel()
        RawDecoder.shared.trimCaches()
    }

    /// 还没轮到的解码, 取消后立即返回, 不等前面那张
    func testQueuedDecodeCancelsImmediately() async throws {
        let u = try TestData.photo("photos/iss042e297200.NEF")
        let first = Task { try await RawDecoder.shared.source(id: -600, path: u.path, edit: .neutral, maxPixel: nil) }
        try await Task.sleep(for: .milliseconds(150))
        let second = Task { try await RawDecoder.shared.source(id: -601, path: u.path, edit: .neutral, maxPixel: nil) }
        try await Task.sleep(for: .milliseconds(100))
        second.cancel()
        do { _ = try await second.value; XCTFail("应当已取消") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let s = try await first.value
        XCTAssertTrue(s.isRaw)
        RawDecoder.shared.trimCaches()
    }

    /// 已经取消的任务不再编码, 之后的解码照常
    func testCancelledTextureThrows() async throws {
        let im = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 32))
        let t = Task { try? await Task.sleep(for: .seconds(9)); return try await ImageSupport.texture(from: im) }
        t.cancel()
        do { _ = try await t.value; XCTFail("应当已取消") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let ok = try await ImageSupport.texture(from: im)
        XCTAssertEqual([ok.width, ok.height], [64, 32])
    }

    /// 大 JPEG 先给半尺寸画面, 再换成与直接解码相同的成品; 小图只出一次
    func testLargeJPEGShowsPreviewFirst() async throws {
        func write(_ w: Int, _ h: Int) throws -> URL {
            let c = try XCTUnwrap(ImageSupport.bitmap(w, h, ImageSupport.sRGB))
            c.setFillColor(CGColor(srgbRed: 0.8, green: 0.3, blue: 0.1, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: w, height: h / 2))
            let u = dir.appending(path: "\(w).jpg"), to = try XCTUnwrap(CGImageDestinationCreateWithURL(u as CFURL, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(to, try XCTUnwrap(c.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(to))
            return u
        }
        func widths(_ u: URL, _ id: Int64) async throws -> [Int] {
            var out: [Int] = []
            for try await s in RawDecoder.shared.sources(id: id, path: u.path, edit: .neutral, maxPixel: 3840) {
                XCTAssertEqual(s.fullSize.width * 2, s.fullSize.height * 3)
                out.append(s.texture.width)
            }
            return out
        }
        let large = try await widths(write(6000, 4000), -700), small = try await widths(write(3000, 2000), -701)
        XCTAssertEqual(large, [2560, 4096])
        XCTAssertEqual(small, [3000])
        RawDecoder.shared.trimCaches()
    }

    /// 只取现成的: 没有缩略图时不现做, 做好之后能取到
    func testOnlyReadyDoesNotGenerate() async throws {
        let d = try await importOne(TestData.small("over.jpg"))
        let t = ThumbnailService.shared
        let none = await t.image(id: d.id, version: 990, isEdited: false, pixel: 256, onlyReady: true)
        XCTAssertNil(none)
        let made = await t.image(id: d.id, version: 990, isEdited: false, pixel: 256)
        XCTAssertNotNil(made)
        _ = await t.usage() // 等写盘排空
        XCTAssertEqual(t.pendingBytes, 0)
        t.trimMemory()
        let disk = await t.image(id: d.id, version: 990, isEdited: false, pixel: 256, onlyReady: true)
        XCTAssertNotNil(disk)
    }
}
