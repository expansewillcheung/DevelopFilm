@testable import DevelopFilm
import Vision
import XCTest

/// Vision 分析与选片。人脸相关的精度只有真机 (带神经引擎) 才有意义, 虚拟机上只检查不出错。
final class AnalysisTests: TestCase {
    private func analyze(_ name: String, in c: Catalog, taken: Double) async throws -> Int64 {
        let u = try TestData.small(name)
        let known = Set(try await c.cells(AssetFilter()).map(\.id))
        var entry = item(u.path, taken: taken)
        entry["camera"] = "Test Camera"
        _ = try await c.importItems([entry])
        let now = try await c.cells(AssetFilter()).map(\.id)
        let id = try XCTUnwrap(now.first { !known.contains($0) })
        let image = try XCTUnwrap(ImageSupport.thumbnail(u, pixel: 1600))
        try await c.saveAnalysis(await PhotoAnalyzer.analyze(image, id: id))
        return id
    }

    func testBurstKeepsOneSharpFrame() async throws {
        let c = try Catalog(url: dir.appending(path: "t.db"))
        let a = try await analyze("burst-1.jpg", in: c, taken: 100)
        let blur = try await analyze("burst-2-blur.jpg", in: c, taken: 100.2)
        let b = try await analyze("burst-3.jpg", in: c, taken: 101)
        let over = try await analyze("over.jpg", in: c, taken: 5000)
        let under = try await analyze("under.jpg", in: c, taken: 9000)
        try await c.judge(strictness: 0.5)
        let cells = Dictionary(uniqueKeysWithValues: try await c.cells(AssetFilter()).map { ($0.id, $0) })
        for (n, id) in [("清晰", a), ("模糊", blur), ("移动", b), ("过曝", over), ("欠曝", under)] {
            let x = try XCTUnwrap(cells[id])
            print("  \(n): 评分 \(x.score) 建议 \(x.suggestion) \(x.issues.labels)")
        }
        // 回归: 夹在中间的一张很糊时, 整组曾被拆开, 两张清晰的都建议保留
        XCTAssertNotEqual(cells[a]?.group, 0)
        XCTAssertEqual(Set([a, blur, b].map { cells[$0]?.group }).count, 1, "三连拍应为一组")
        XCTAssertEqual([a, b].filter { cells[$0]?.suggestion == .pick }.count, 1, "组内只留一张")
        XCTAssertEqual(cells[blur]?.suggestion, .reject)
        XCTAssertTrue(cells[blur]?.issues.contains(.blur) == true)
        XCTAssertTrue(cells[over]?.issues.contains(.overexposed) == true)
        XCTAssertNotEqual(cells[over]?.suggestion, .pick)
        XCTAssertTrue(cells[under]?.issues.contains(.underexposed) == true)
    }

    /// 回归: 经典检测器会同步等待系统后台任务, 曾占满并发线程而永久卡死 (没有神经引擎的机器)
    func testClassicDetectorDoesNotHangWhenManyRunAtOnce() throws {
        let image = try XCTUnwrap(ImageSupport.thumbnail(try TestData.small("burst-1.jpg"), pixel: 1600))
        let done = expectation(description: "全部完成")
        Task.detached {
            let found = await withTaskGroup(of: Int.self) { g in
                for _ in 0..<48 { g.addTask { await FaceAnalyzer.classic(image, limit: 24).count } }
                return await g.reduce(into: Set<Int>()) { $0.insert($1) }
            }
            XCTAssertEqual(found.count, 1, "同一张图每次结果应相同")
            XCTAssertNotEqual(found, [0], "应找到人脸")
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
    }

    /// 特征相似度要能把连拍与「构图相似的不同人」分开, 阈值见 core/src/cull.rs 的 same_burst
    func testSimilaritySeparatesBurstFromLookalikes() async throws {
        func print(_ u: URL) async throws -> [Float] {
            let image = try XCTUnwrap(ImageSupport.thumbnail(u, pixel: 1600))
            return try await ImageRequestHandler(image).perform(GenerateImageFeaturePrintRequest()).floats
        }
        func similarity(_ a: [Float], _ b: [Float]) -> Float {
            let dot = zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
            return dot / (a.reduce(0) { $0 + $1 * $1 } * b.reduce(0) { $0 + $1 * $1 }).squareRoot()
        }
        let a = try await print(TestData.small("burst-1.jpg")), blur = try await print(TestData.small("burst-2-blur.jpg")), b = try await print(TestData.small("burst-3.jpg"))
        let near = similarity(a, b)
        Swift.print("  连拍两张 \(near), 清晰与模糊 \(similarity(a, blur)), 模糊与移动 \(similarity(blur, b))")
        XCTAssertGreaterThan(near, 0.75)
        let people = [try await print(TestData.photo("photos/portrait-2.jpg")), try await print(TestData.photo("photos/portrait-3.jpg"))]
        let other = similarity(people[0], people[1])
        Swift.print("  穿同样宇航服的两个人 \(other)")
        XCTAssertLessThan(other, 0.97)
    }

    /// 真机: 正脸人像应找到一张脸, 睁眼, 且不判为视线偏离
    func testPortraitFace() async throws {
        try XCTSkipUnless(ImageSupport.hasNeuralEngine, "虚拟机没有神经引擎")
        for name in ["portrait-1.jpg", "portrait-2.jpg", "portrait-3.jpg"] {
            let photo = try TestData.photo("photos/" + name) // 放在 XCTUnwrap 里, 跳过会被当成失败
            let image = try XCTUnwrap(ImageSupport.thumbnail(photo, pixel: 1600))
            let faces = await FaceAnalyzer.analyze(image, handler: .init(image))
            print("  \(name): " + faces.map { "睁眼 \($0.eyesOpen) 视线 \($0.gaze) 质量 \($0.quality)" }.joined(separator: "; "))
            XCTAssertEqual(faces.count, 1, name)
            XCTAssertGreaterThan(faces.first?.eyesOpen ?? 0, 0.35, "\(name) 误判为闭眼")
            XCTAssertGreaterThan(faces.first?.gaze ?? 0, 0.35, "\(name) 误判为视线偏离")
        }
    }

    /// 没有人的照片不应识别出人脸
    func testNoFalseFaces() async throws {
        try XCTSkipUnless(ImageSupport.hasNeuralEngine, "虚拟机没有神经引擎")
        for name in ["coffee.png", "beach-daylight.jpg", "ice.jpg", "earth-limb.jpg"] {
            let photo = try TestData.photo("photos/" + name) // 放在 XCTUnwrap 里, 跳过会被当成失败
            let image = try XCTUnwrap(ImageSupport.thumbnail(photo, pixel: 1600))
            let faces = await FaceAnalyzer.analyze(image, handler: .init(image))
            XCTAssertEqual(faces.count, 0, name)
        }
    }
}
