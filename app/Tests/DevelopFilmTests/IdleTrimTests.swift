@testable import DevelopFilm
import Observation
import XCTest

/// 回到图库后归还内存的时机
@MainActor
final class IdleTrimTests: XCTestCase {
    @Observable final class Fake { var open: Int64? }
    private var log: [String] = []

    private func make(_ f: Fake) -> IdleTrim {
        IdleTrim(steps: [(.milliseconds(100), { self.log.append("渲染") }), (.milliseconds(300), { self.log.append("解码") })], isBusy: { f.open != nil })
    }
    private func pause(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }

    func testTrimsOnceAfterClosing() async throws {
        let f = Fake(), t = make(f)
        t.watch()
        try await pause(600)
        XCTAssertEqual(log, [], "没打开过照片, 没有可清的")
        f.open = 1
        try await pause(50)
        f.open = 2 // 翻页
        try await pause(600)
        XCTAssertEqual(log, [], "照片开着时不能清")
        f.open = nil
        try await pause(1000)
        XCTAssertEqual(log, ["渲染", "解码"])
        f.open = 3
        try await pause(50)
        f.open = nil
        try await pause(1000)
        XCTAssertEqual(log, ["渲染", "解码", "渲染", "解码"], "再次打开后要重新计时")
    }

    func testReopeningCancels() async throws {
        let f = Fake(), t = make(f)
        t.watch()
        f.open = 1
        try await pause(30)
        f.open = nil
        try await pause(200)
        XCTAssertEqual(log, ["渲染"])
        f.open = 1 // 解码结果还没到时间, 又打开了
        try await pause(700)
        XCTAssertEqual(log, ["渲染"])
        withExtendedLifetime(t) {}
    }
}
