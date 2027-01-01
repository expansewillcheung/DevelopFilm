@testable import DevelopFilm
import Vision
import XCTest

final class TagNameTests: TestCase {
    private func isChinese(_ s: String) -> Bool { s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } }

    /// 系统升级后若多出标签, 这里会列出缺哪些
    func testEveryVisionLabelHasAChineseName() {
        let ids = ClassifyImageRequest().supportedIdentifiers
        XCTAssertGreaterThan(ids.count, 1000)
        XCTAssertEqual(ids.filter { !isChinese(TagNames.localized($0)) }, [], "缺中文名")
        let same = Dictionary(grouping: ids, by: TagNames.localized).filter { $0.value.count > 1 }
        XCTAssertEqual(same, [:], "显示名重复, 侧栏里分不清")
        XCTAssertEqual(TagNames.localized("not_a_label"), "not a label")
    }

    func testChineseWordsFindTheirLabels() {
        let supported = Set(ClassifyImageRequest().supportedIdentifiers)
        let cases: [(String, has: [String], not: [String])] = [
            ("海边", ["ocean", "beach", "shore"], []), ("沙滩", ["beach"], []), ("海滩", ["beach"], []),
            ("花", ["flower", "rose", "tulip"], ["peanut", "popcorn", "broccoli", "cauliflower", "fireworks", "marshmallow", "vase"]),
            ("花生", ["peanut"], ["flower"]), ("玫瑰", ["rose"], []), ("向日", ["sunflower"], []),
            ("狗", ["dog", "corgi", "poodle"], ["hotdog", "hyena"]), ("猫", ["cat", "adult_cat", "kitten"], ["owl", "panda", "chinchilla"]),
            ("牛", ["cow", "bison"], ["snail", "beef", "rhinoceros"]), ("马", ["horse"], ["seahorse", "hippopotamus", "zebra", "potato"]),
            ("鸡", ["fried_chicken"], ["cocktail", "egg"]), ("海", ["ocean"], ["seal", "seahorse", "poster"]), ("山", ["mountain"], ["goat"]),
            ("车", ["automobile", "bus", "bicycle"], ["train_station", "wheel", "rollercoaster"]), ("鸟", ["bird", "gull"], ["nest"]),
            ("椅", ["chair", "wheelchair", "armchair"], []), ("鸭", [], ["baseball_hat"]),
            ("老虎", ["tiger"], ["pliers"]), ("小提琴", ["violin"], ["cello"]), ("琴", ["piano", "violin", "guitar"], []),
            ("寿司", ["sushi"], []), ("西红柿", ["tomato"], []), ("番茄", ["tomato"], []), ("自行车", ["bicycle"], []), ("日落", ["sunset_sunrise"], []),
            ("考拉", ["koala"], []), ("suv", ["suv"], []), ("ＳＵＶ", ["suv"], []),
        ]
        for (w, has, not) in cases {
            let got = Set(TagNames.matches(in: w)[w] ?? [])
            XCTAssertTrue(got.isSuperset(of: has), "「\(w)」缺 \(Set(has).subtracting(got))")
            XCTAssertTrue(got.isDisjoint(with: not), "「\(w)」误中 \(got.intersection(not))")
            XCTAssertTrue(got.isSubset(of: supported), "「\(w)」对应了不存在的标签 \(got.subtracting(supported))")
        }
        // 太泛的单字不展开成一大片
        for w in ["子", "机", "大", "的"] { XCTAssertNil(TagNames.matches(in: w)[w], w) }
        XCTAssertEqual(TagNames.matches(in: "海边　狗").keys.sorted(), ["海边", "狗"].sorted())
    }

    /// 从输入中文到查出照片, 走真实的查询路径
    func testSearchesTheLibraryInChinese() async throws {
        let c = try Catalog(url: dir.appending(path: "Library.db"))
        let tags = [["beach", "outdoor"], ["peanut", "food"], ["rose", "flower"], ["corgi", "dog"], ["hotdog", "food"]]
        _ = try await c.importItems((1...tags.count).map { item("/x/\($0).jpg") })
        for (i, t) in tags.enumerated() {
            try await c.saveAnalysis(["id": i + 1, "metrics": [String: Any](), "faces": [Any](), "tags": t.map { [$0, 0.9] as [Any] }, "print": ""])
        }
        for (text, want) in [("海边", [1]), ("沙滩 户外", [1]), ("花", [3]), ("花生", [2]), ("玫瑰", [3]), ("狗", [4]), ("柯基", [4]), ("食物", [2, 5]), ("狗 食物", []), ("rose", [3])] as [(String, [Int64])] {
            var f = AssetFilter()
            f.text = text
            let got = try await c.cells(f).map(\.id).sorted()
            XCTAssertEqual(got, want, "「\(text)」")
        }
    }
}
