@testable import DevelopFilm
import CoreGraphics
import ImageIO
import XCTest

/// 测试照片由 scripts/fetch-testdata.sh 下载。缺照片时相关用例跳过, 不算失败。
enum TestData {
    /// 仓库根目录 (app/Tests/DevelopFilmTests/Support.swift 往上四级)
    static let root: URL = {
        var u = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { u.deleteLastPathComponent() }
        return u
    }()
    static let folder = root.appending(path: "build/testdata", directoryHint: .isDirectory)
    static let derived = root.appending(path: "testdata/derived", directoryHint: .isDirectory)

    /// 已随仓库入库的小样片, 一定存在
    static func small(_ name: String) throws -> URL {
        let u = derived.appending(path: name)
        guard FileManager.default.fileExists(atPath: u.path) else { throw CatalogError(message: "仓库缺少样片 \(name)") }
        return u
    }
    static func photo(_ path: String) throws -> URL {
        let u = folder.appending(path: path)
        guard FileManager.default.fileExists(atPath: u.path) else { throw XCTSkip("没有 \(path), 请先运行 scripts/fetch-testdata.sh") }
        return u
    }
    static func all(_ sub: String) throws -> [URL] {
        let f = (try? FileManager.default.contentsOfDirectory(at: folder.appending(path: sub), includingPropertiesForKeys: nil)) ?? []
        guard !f.isEmpty else { throw XCTSkip("没有测试照片, 请先运行 scripts/fetch-testdata.sh") }
        return f.filter { !$0.lastPathComponent.hasPrefix(".") && $0.pathExtension != "part" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

class TestCase: XCTestCase {
    /// 每个用例独立的临时文件夹
    private(set) var dir = URL.temporaryDirectory

    override func setUpWithError() throws {
        try super.setUpWithError()
        // 保险: 只要指向真实图库就立刻停
        let real = URL.applicationSupportDirectory.appending(path: "DevelopFilm").standardizedFileURL.path
        XCTAssertNotEqual(Catalog.supportDirectory.standardizedFileURL.path, real, "测试不能使用真实图库")
        continueAfterFailure = Catalog.supportDirectory.standardizedFileURL.path != real
        dir = URL.temporaryDirectory.appending(path: "df-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    func item(_ path: String, raw: Bool = false, taken: Double = 0) -> [String: Any] {
        ["path": path, "name": URL(fileURLWithPath: path).lastPathComponent, "size": 1, "taken": taken, "width": 60, "height": 40, "raw": raw]
    }

    /// 复制到临时文件夹再导入公用 (隔离的) 图库, 返回详情
    func importOne(_ source: URL) async throws -> AssetDetail {
        let to = dir.appending(path: source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: to)
        let r = try await Importer.shared.importItems([to], mode: .reference) { _ in }
        XCTAssertEqual(r.failed, [], source.lastPathComponent)
        var f = AssetFilter()
        f.pairs = false
        for c in try await Catalog.shared.cells(f) {
            if let d = try await Catalog.shared.detail(c.id), d.url.resolvingSymlinksInPath() == to.resolvingSymlinksInPath() { return d }
        }
        throw CatalogError(message: "导入后找不到 \(source.lastPathComponent)")
    }

    func properties(_ u: URL) throws -> [String: Any] {
        let s = try XCTUnwrap(CGImageSourceCreateWithURL(u as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [String: Any])
    }

    /// 等条件成立; 超时记为失败
    @MainActor func eventually(_ what: String, seconds: Double = 15, _ ok: () async throws -> Bool) async rethrows {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            if try await ok() { return }
            try? await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("等待超时: \(what)")
    }
}

let fullFrame = CGRect(x: 0, y: 0, width: 1, height: 1)
