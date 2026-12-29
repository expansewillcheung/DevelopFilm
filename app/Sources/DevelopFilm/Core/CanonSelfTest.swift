import CoreGraphics
import Foundation
import ImageIO

/// 佳能 RAW 自检。合成文件总会跑; 设 DEVELOPFILM_RAW_SAMPLES=文件夹 时再用真实 RAW 走一遍应用内的解码 (只读)。
enum CanonSelfTest {
    typealias Check = (Bool, String) -> Void

    static func run(_ check: Check) async throws {
        print("\n佳能 RAW")
        try synthetic(check)
        let iso: ([CFString: Any]) -> Double? = Importer.iso
        check(iso([kCGImagePropertyExifISOSpeedRatings: [400.0]]) == 400 && iso([kCGImagePropertyExifISOSpeed: 125.0]) == 125
            && iso([kCGImagePropertyExifISOSpeedRatings: [65535.0], kCGImagePropertyExifRecommendedExposureIndex: 102400.0]) == 102400 && iso([:]) == nil, "感光度: 旧字段缺失或溢出时读取新字段")
        if let dir = ProcessInfo.processInfo.environment["DEVELOPFILM_RAW_SAMPLES"] { try await samples(URL(fileURLWithPath: dir), check) }
    }

    // MARK: 合成文件

    private static func be32(_ v: Int) -> Data { Data([24, 16, 8, 0].map { UInt8(v >> $0 & 255) }) }
    private static func le16(_ v: Int) -> Data { Data([UInt8(v & 255), UInt8(v >> 8 & 255)]) }
    private static func le32(_ v: Int) -> Data { le16(v & 0xFFFF) + le16(v >> 16) }
    private static func join(_ p: [Data]) -> Data { p.reduce(into: Data()) { $0.append($1) } }
    private static func box(_ t: String, _ d: Data) -> Data { join([be32(d.count + 8), Data(t.utf8), d]) }

    /// 上半红、下半蓝, 用来核对方向
    private static func jpeg(_ w: Int, _ h: Int) -> Data {
        let d = NSMutableData()
        guard let c = ImageSupport.bitmap(w, h, ImageSupport.sRGB), let to = CGImageDestinationCreateWithData(d, "public.jpeg" as CFString, 1, nil) else { return Data() }
        c.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        c.fill(CGRect(x: 0, y: h / 2, width: w, height: h - h / 2))
        c.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: w, height: h / 2))
        guard let im = c.makeImage() else { return Data() }
        CGImageDestinationAddImage(to, im, nil)
        CGImageDestinationFinalize(to)
        return d as Data
    }

    private enum V { case short(Int), long(Int), text(String) }
    private static func ifd(_ es: [(Int, V)], base: Int, next: Int = 0) -> Data {
        var head = le16(es.count), ext = Data()
        for (tag, v) in es {
            head.append(le16(tag))
            switch v {
            case .short(let x): head.append(join([le16(3), le32(1), le16(x), le16(0)]))
            case .long(let x): head.append(join([le16(4), le32(1), le32(x)]))
            case .text(let s):
                head.append(join([le16(2), le32(s.utf8.count + 1), le32(base + 2 + es.count * 12 + 4 + ext.count)]))
                ext.append(Data(s.utf8) + [0])
            }
        }
        return join([head, le32(next), ext])
    }
    private static func tiff(_ es: [(Int, V)]) -> Data { join([Data("II".utf8), le16(42), le32(8), ifd(es, base: 8)]) }

    private static func cr3(orientation: Int, space: Int = 1) -> Data {
        let small = jpeg(160, 120), mid = jpeg(1620, 1080), full = jpeg(3000, 2000), zero = Data(count: 4)
        let canon = join([
            Data([0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0, 0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48]),
            box("CMT1", tiff([(0x110, .text("Canon EOS R6 Mark III")), (0x112, .short(orientation))])), box("CMT2", tiff([(0xA001, .short(space))])),
            box("THMB", join([zero, Data([0, 160, 0, 120]), be32(small.count), zero, small])),
        ])
        func trak(_ at: Int, _ n: Int) -> Data {
            box("trak", box("mdia", box("minf", box("stbl", join([box("stsz", join([zero, be32(n), be32(1)])), box("co64", join([zero, be32(1), zero, be32(at)]))])))))
        }
        func moov(_ at: Int) -> Data { box("moov", join([box("uuid", canon), trak(at, full.count), trak(at + full.count, 5000)])) }
        let ftyp = box("ftyp", Data("crx \0\0\0\u{1}crx isom".utf8))
        let preview = box("uuid", join([
            Data([0xEA, 0xF4, 0x2B, 0x5E, 0x1C, 0x98, 0x4B, 0x88, 0xB9, 0xFB, 0xB7, 0xDC, 0x40, 0x6E, 0x4D, 0x16]), Data(count: 8),
            box("PRVW", join([Data(count: 6), Data([0, 1, 6, 84, 4, 56]), be32(mid.count), mid])),
        ]))
        let at = ftyp.count + moov(0).count + preview.count + 8
        return join([ftyp, moov(at), preview, box("mdat", join([full, Data(repeating: 7, count: 5000)]))])
    }

    private static func cr2(orientation: Int) -> Data {
        let small = jpeg(160, 120), full = jpeg(3000, 2000)
        func make(_ exif: Int, _ second: Int, _ data: Int) -> [Data] {
            [ifd([(0x110, .text("Canon EOS 5D Mark III")), (0x111, .long(data)), (0x112, .short(orientation)), (0x117, .long(full.count)), (0x8769, .long(exif))], base: 16, next: second),
             ifd([(0xA001, .short(1))], base: exif), ifd([(0x201, .long(data + full.count)), (0x202, .long(small.count))], base: second)]
        }
        let n = make(0, 0, 0).map(\.count)
        let exif = 16 + n[0], second = exif + n[1], data = second + n[2]
        return join([Data("II".utf8), le16(42), le32(16), Data("CR".utf8), Data([2, 0, 0, 0, 0, 0])] + make(exif, second, data) + [full, small])
    }

    /// 每边中点偏红还是偏蓝: 上 右 下 左
    private static func sides(_ im: CGImage) -> String {
        guard let c = ImageSupport.bitmap(im.width, im.height, ImageSupport.sRGB) else { return "" }
        c.draw(im, in: CGRect(x: 0, y: 0, width: im.width, height: im.height))
        guard let p = c.data?.assumingMemoryBound(to: UInt8.self) else { return "" }
        let (w, h) = (im.width, im.height)
        return [(w / 2, h / 10), (w * 9 / 10, h / 2 + h / 20), (w / 2, h * 9 / 10), (w / 10, h / 2 + h / 20)].map { x, y in
            p[y * c.bytesPerRow + x * 4] > p[y * c.bytesPerRow + x * 4 + 2] ? "红" : "蓝"
        }.joined()
    }

    private static func synthetic(_ check: Check) throws {
        let u = URL.temporaryDirectory.appending(path: "df-canon-\(UUID().uuidString).CR3")
        defer { try? FileManager.default.removeItem(at: u) }
        for (name, make, sizes) in [("CR3", { cr3(orientation: $0) }, [1620, 3000]), ("CR2", { cr2(orientation: $0) }, [3000])] as [(String, (Int) -> Data, [Int])] {
            try make(1).write(to: u)
            check(CanonRaw(u)?.previews.map(\.width) == sizes, "\(name): 找到内嵌预览, 去掉带黑边的小图")
            var good = true
            for o in 1...8 {
                try make(o).write(to: u)
                // 与系统对同一方向标记的处理比对
                let e = jpeg(300, 200) as CFData, d = NSMutableData()
                guard let s = CGImageSourceCreateWithData(e, nil), let to = CGImageDestinationCreateWithData(d, "public.jpeg" as CFString, 1, nil) else { good = false; continue }
                CGImageDestinationAddImageFromSource(to, s, 0, [kCGImagePropertyOrientation: o] as CFDictionary)
                CGImageDestinationFinalize(to)
                guard let ref = CGImageSourceCreateWithData(d, nil).flatMap({ CGImageSourceCreateThumbnailAtIndex($0, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 300, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) }),
                      let own = CanonRaw.thumbnail(u, pixel: 300) else { good = false; continue }
                if own.width != ref.width || own.height != ref.height || sides(own) != sides(ref) { good = false }
            }
            check(good, "\(name): 8 种方向与系统一致")
            let whole = make(1)
            var g = SystemRandomNumberGenerator(), bad = 0
            for i in 0..<600 {
                var d = whole
                if i % 3 == 0 { d = d.prefix(Int.random(in: 0..<whole.count, using: &g)) } else { for _ in 0..<(1 + i % 24) { d[Int.random(in: 0..<20000, using: &g)] = i % 2 == 0 ? 255 : UInt8.random(in: 0...255, using: &g) } }
                try d.write(to: u)
                bad += CanonRaw(u)?.previews.filter { $0.offset + UInt64($0.length) > UInt64(d.count) }.count ?? 0
            }
            check(bad == 0, "\(name): 600 个残缺文件不崩溃、不越界")
        }
        try cr3(orientation: 1, space: 65535).write(to: u)
        check(CanonRaw.thumbnail(u, pixel: 1024) == nil, "机内 Adobe RGB 交给系统处理")
    }

    // MARK: 真实文件

    private static func samples(_ dir: URL, _ check: Check) async throws {
        let all = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { ["cr3", "cr2"].contains($0.pathExtension.lowercased()) }.sorted { $0.path < $1.path }
        let files = stride(from: 0, to: all.count, by: max(1, all.count / 12)).map { all[$0] }
        guard !files.isEmpty else { return check(false, "样片文件夹里没有佳能 RAW") }
        var nine = 0, negative: Float = 0, sameSize = 0, worst: Float = 0, iso = 0, own = 0.0, system = 0.0, decode: [Double] = []
        for (n, u) in files.enumerated() {
            let t0 = Date(), a = ImageSupport.thumbnail(u, pixel: 1600), t1 = Date(), b = ImageSupport.systemThumbnail(u, pixel: 1600), t2 = Date()
            own += t1.timeIntervalSince(t0); system += t2.timeIntervalSince(t1)
            if let a, let b, CanonRaw.thumbnail(u, pixel: 64) != nil {
                if abs(a.width - b.width) <= 1, abs(a.height - b.height) <= 1 { sameSize += 1 }
                worst = max(worst, difference(a, b))
            }
            if let s = CGImageSourceCreateWithURL(u as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any], Importer.iso(p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]) != nil { iso += 1 }
            let start = Date()
            let s = try await RawDecoder.shared.source(id: Int64(-1000 - n), path: u.path(percentEncoded: false), edit: .neutral, maxPixel: 2560)
            decode.append(Date().timeIntervalSince(start) * 1000)
            if await RawDecoder.shared.info(path: u.path(percentEncoded: false)).decoder.contains("RAW 9") { nine += 1 }
            let px = try await Renderer.shared.analysisPixels(s, longEdge: 1024)
            let below = (0..<px.width * px.height).filter { min(px.pixels[$0 * 4], px.pixels[$0 * 4 + 1], px.pixels[$0 * 4 + 2]) < 0 }.count
            negative = max(negative, 100 * Float(below) / Float(px.width * px.height))
            RawDecoder.shared.trimCaches()
        }
        // 预取会查图库里的编辑, 只在独立图库里跑。取消预取时曾死锁, 重现时会停在这里
        if ProcessInfo.processInfo.environment["DEVELOPFILM_HOME"] != nil {
            for i in 0..<60 {
                RawDecoder.shared.prefetch((0..<2).map { (id: Int64(-2000 - (i + $0) % files.count), path: files[(i + $0) % files.count].path(percentEncoded: false)) }, maxPixel: 1024)
                try await Task.sleep(for: .milliseconds(i % 5 * 20))
            }
            RawDecoder.shared.trimCaches()
            check(true, "快速翻页时反复取消预取不死锁")
        }
        check(nine == files.count, "Apple RAW 9 解码 \(nine)/\(files.count)")
        check(negative < 1, String(format: "暗部不被截断: 负值像素最多 %.2f%%", negative))
        check(sameSize == files.count && worst < 4, String(format: "内嵌预览与系统读取一致 %d/%d, 最大平均差 %.2f/255", sameSize, files.count, worst))
        check(iso == files.count, "读到感光度 \(iso)/\(files.count)")
        print(String(format: "  1600 像素预览 %.0f ms (系统 %.0f ms); 2560 解码 首张 %.0f ms, 其余中位数 %.0f ms", own * 1000 / Double(files.count), system * 1000 / Double(files.count), decode[0], decode.count > 1 ? decode.dropFirst().sorted()[(decode.count - 1) / 2] : decode[0]))
    }

    /// 缩到很小后的平均差, 避开两种缩放算法的细节差别
    private static func difference(_ a: CGImage, _ b: CGImage) -> Float {
        guard let x = ImageSupport.resized(a, to: CGSize(width: 48, height: 48)), let y = ImageSupport.resized(b, to: CGSize(width: 48, height: 48)),
              let p = x.dataProvider?.data as Data?, let q = y.dataProvider?.data as Data? else { return 255 }
        var sum: Float = 0
        for r in 0..<48 { for c in 0..<48 { for k in 0..<3 { sum += abs(Float(p[r * x.bytesPerRow + c * 4 + k]) - Float(q[r * y.bytesPerRow + c * 4 + k])) } } }
        return sum / Float(48 * 48 * 3)
    }
}
