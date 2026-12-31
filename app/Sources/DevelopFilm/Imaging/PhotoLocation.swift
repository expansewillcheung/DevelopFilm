import CryptoKit
import Foundation
import ImageIO

/// 照片文件里的拍摄地点: 查找与去除。
/// 不用 CGImageDestinationCopyImageSource: 实测它对 PNG 留下 EXIF 里的经纬度, 对 TIFF 留下旧的 XMP 原文。
/// 这里只在原位改写元数据字节, 文件长度与图像数据都不动
enum PhotoLocation {
    /// deep = false 只读文件开头与 ImageIO 认得的字段, 供导出前统计; 导出时一律整个文件查一遍
    static func isPresent(in url: URL, deep: Bool) throws -> Bool {
        if fields(url) { return true }
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var s = LocationScrubber(try (deep ? h.readToEnd() : h.read(upToCount: 4 << 20)) ?? Data())
        s.run()
        return s.found
    }

    /// 去掉这份文件里的地点, 再读回来确认。url 必须是导出用的副本; 抛出错误时副本不可用
    static func strip(_ url: URL) throws {
        dropAttributes(url)
        var s = LocationScrubber(try Data(contentsOf: url))
        s.run()
        guard !s.blocked else { throw CatalogError(message: "拍摄地点写在无法安全改写的位置, 没有导出这份文件。") }
        if !s.changed.isEmpty {
            let before = pixels(url)
            let h = try FileHandle(forWritingTo: url)
            do {
                for r in s.changed {
                    try h.seek(toOffset: UInt64(r.lowerBound))
                    try h.write(contentsOf: s.bytes[r])
                }
                try h.close()
            } catch { try? h.close(); throw error }
            guard let before, before == pixels(url) else { throw CatalogError(message: "去除拍摄地点后画面对不上, 没有导出这份文件。") }
        }
        guard CGImageSourceCreateWithURL(url as CFURL, nil).map(CGImageSourceGetCount) ?? 0 > 0, try !isPresent(in: url, deep: true) else {
            throw CatalogError(message: "无法确认拍摄地点已去除, 没有导出这份文件。")
        }
    }

    /// 访达与「照片」会把地点另存在扩展属性里, 拷贝时会跟着走
    static func dropAttributes(_ url: URL) {
        let path = url.path(percentEncoded: false), n = listxattr(path, nil, 0, 0)
        guard n > 0 else { return }
        var buf = [UInt8](repeating: 0, count: n)
        guard listxattr(path, &buf, n, 0) > 0 else { return }
        for name in buf.split(separator: 0).map({ String(decoding: $0, as: UTF8.self) }) where ["location", "latitude", "longitude"].contains(where: name.lowercased().contains) {
            removexattr(path, name, 0)
        }
    }

    static let iptcKeys: [CFString] = [
        kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCProvinceState, kCGImagePropertyIPTCCountryPrimaryLocationCode,
        kCGImagePropertyIPTCCountryPrimaryLocationName, kCGImagePropertyIPTCContentLocationCode, kCGImagePropertyIPTCContentLocationName, kCGImagePropertyIPTCExtLocationCreated, kCGImagePropertyIPTCExtLocationShown,
    ]

    /// ImageIO 读得到的地点字段
    static func fields(_ url: URL) -> Bool {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return false }
        for i in 0..<CGImageSourceGetCount(s) {
            let p = CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any] ?? [:]
            if let gps = p[kCGImagePropertyGPSDictionary] as? [String: Any], gps.keys.contains(where: { place("exif", "GPS" + $0, nil).tells }) { return true }
            if let iptc = p[kCGImagePropertyIPTCDictionary] as? [CFString: Any], iptcKeys.contains(where: { iptc[$0] != nil }) { return true }
            var hit = false
            if let m = CGImageSourceCopyMetadataAtIndex(s, i, nil) {
                CGImageMetadataEnumerateTagsUsingBlock(m, nil, nil) { _, t in
                    hit = place(CGImageMetadataTagCopyPrefix(t) as String? ?? "", CGImageMetadataTagCopyName(t) as String? ?? "", CGImageMetadataTagCopyNamespace(t) as String?).tells
                    return !hit
                }
            }
            if hit { return true }
        }
        return false
    }

    /// XMP 字段是否属于地点。strips: 要去掉; tells: 真能说明在哪里 (只有 GPS 时间、版本号的不算带地点)
    static func place(_ prefix: String, _ name: String, _ namespace: String?) -> (strips: Bool, tells: Bool) {
        let n = name.lowercased(), p = prefix.lowercased(), ns = namespace ?? ""
        let position = ["latitude", "longitude", "longtitude"].contains(where: n.contains) // 大疆把 longitude 拼错了
        if n.hasPrefix("gps") || position { return (true, position || n.hasPrefix("gpsaltitude") || n.hasPrefix("gpsdest") || n == "gpsareainformation" || n == "gpsposition" || n == "gpscoordinates") }
        let words: Set<String>
        if ns.hasPrefix("http://ns.adobe.com/photoshop/") || p == "photoshop" { words = ["city", "state", "country"] }
        else if ns.hasPrefix("http://iptc.org/std/") || p.hasPrefix("iptc4xmp") { words = ["location", "countrycode", "locationcreated", "locationshown", "city", "countryname", "provincestate", "sublocation", "worldregion"] }
        else if ns.contains("wgs84_pos") { words = ["lat", "long", "alt", "location"] }
        else { return (false, false) }
        return (words.contains(n), words.contains(n))
    }

    /// 解码后全部像素的摘要, 逐张算完即释放
    private static func pixels(_ url: URL) -> [SHA256.Digest]? {
        let o = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let s = CGImageSourceCreateWithURL(url as CFURL, o), CGImageSourceGetCount(s) > 0 else { return nil }
        var out: [SHA256.Digest] = []
        for i in 0..<CGImageSourceGetCount(s) {
            guard let d = autoreleasepool(invoking: { (CGImageSourceCreateImageAtIndex(s, i, o)?.dataProvider?.data as Data?).map { SHA256.hash(data: $0) } }) else { return nil }
            out.append(d)
        }
        return out
    }
}

/// 在整个文件里找 EXIF (TIFF 结构)、IPTC 与 XMP, 不管外面是 JPEG、HEIF、TIFF 还是 PNG。
/// 这样 JPEG 里附带的第二张图、HEIF 里的任意条目都查得到, 不必逐种解析容器
struct LocationScrubber {
    private(set) var bytes: [UInt8]
    private(set) var changed: [Range<Int>] = []
    private(set) var found = false
    /// 有地点, 但在压缩块之类改不了的地方
    private(set) var blocked = false

    init(_ d: Data) { bytes = [UInt8](d) }

    mutating func run() {
        hidden() // 要在改写之前看, 否则分段的 XMP 会被改掉而校验对不上
        for mark in ["II*\0", "MM\0*"] { for p in all(mark) { var seen: Set<Int> = []; tiff(p, p + Int(u32(p + 4, mark == "II*\0") ?? 0), mark == "II*\0", &seen) } }
        for p in all("8BIM\u{4}\u{4}") {
            guard let name = at(p + 6) else { continue }
            let q = p + 6 + (Int(name) + 2) & ~1
            if let n = u32(q, false), q + 4 + Int(n) <= bytes.count { iptc(q + 4..<q + 4 + Int(n)) }
        }
        var from = 0
        for p in all("http://www.w3.org/1999/02/22-rdf-syntax-ns#") where p >= from { from = xmp(p) }
        movie()
        fixPNG()
    }

    // MARK: 读写

    private func at(_ i: Int) -> UInt8? { bytes.indices.contains(i) ? bytes[i] : nil }
    private func u16(_ i: Int, _ little: Bool) -> UInt16? {
        guard i >= 0, i + 2 <= bytes.count else { return nil }
        return little ? UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8 : UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
    }
    private func u32(_ i: Int, _ little: Bool) -> UInt32? {
        guard let a = u16(i, little), let b = u16(i + 2, little) else { return nil }
        return little ? UInt32(a) | UInt32(b) << 16 : UInt32(a) << 16 | UInt32(b)
    }
    private func all(_ s: String, in r: Range<Int>? = nil) -> [Int] {
        let want = Array(s.utf8), r = r ?? 0..<bytes.count
        var out: [Int] = []
        bytes.withUnsafeBytes { b in
            var i = r.lowerBound
            while i < r.upperBound, let hit = memmem(b.baseAddress! + i, r.upperBound - i, want, want.count) {
                out.append(UnsafeRawPointer(hit) - b.baseAddress!)
                i = out.last! + 1
            }
        }
        return out
    }
    private mutating func put(_ new: [UInt8], at i: Int) {
        guard !new.isEmpty else { return }
        bytes.replaceSubrange(i..<i + new.count, with: new)
        changed.append(i..<i + new.count)
    }
    private mutating func fill(_ r: Range<Int>, _ v: UInt8) { put([UInt8](repeating: v, count: r.count), at: r.lowerBound) }

    // MARK: EXIF

    private static let sizes = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4]

    /// 目录项。类型不合法说明这不是真的 TIFF 结构, 只是图像数据里碰巧相同的几个字节
    private func entries(_ ifd: Int, _ little: Bool) -> [(tag: UInt16, type: Int, size: Int, at: Int)]? {
        guard let n = u16(ifd, little).map(Int.init), n > 0, n < 2000, ifd + 2 + n * 12 <= bytes.count else { return nil }
        var out: [(tag: UInt16, type: Int, size: Int, at: Int)] = []
        for i in 0..<n {
            let p = ifd + 2 + i * 12, type = Int(u16(p + 2, little)!)
            guard (1..<Self.sizes.count).contains(type) else { return nil }
            out.append((u16(p, little)!, type, Int(u32(p + 4, little)!) * Self.sizes[type], p))
        }
        return out
    }

    private mutating func tiff(_ base: Int, _ ifd: Int, _ little: Bool, _ seen: inout Set<Int>) {
        guard ifd > base, seen.count < 64, seen.insert(ifd).inserted, let list = entries(ifd, little) else { return }
        for e in list {
            let value = base + Int(u32(e.at + 8, little)!)
            switch e.tag {
            case 0x8769: tiff(base, value, little, &seen)
            case 0x014A:
                if e.size <= 4 { tiff(base, value, little, &seen) }
                else { for i in 0..<min(e.size / 4, 16) { if let o = u32(value + i * 4, little) { tiff(base, base + Int(o), little, &seen) } } }
            case 0x83BB: if e.size > 4, value + e.size <= bytes.count { iptc(value..<value + e.size) }
            default: break
            }
        }
        let end = ifd + 2 + list.count * 12
        if let next = u32(end, little), next > 0 { tiff(base, base + Int(next), little, &seen) }
        guard let g = list.first(where: { $0.tag == 0x8825 && ($0.type == 4 || $0.type == 13) }) else { return }
        let at = base + Int(u32(g.at + 8, little)!)
        if let gps = entries(at, little), gps.allSatisfy({ $0.tag < 64 }) {
            // 2 4 6 经纬度与海拔, 20 22 目的地, 28 地区名
            if gps.contains(where: { [2, 4, 6, 20, 22, 28].contains($0.tag) }) { found = true }
            for e in gps where e.size > 4 {
                let v = base + Int(u32(e.at + 8, little)!)
                if v + e.size <= bytes.count, e.size < 1 << 16 { fill(v..<v + e.size, 0) }
            }
            fill(at..<at + 2 + gps.count * 12, 0)
        }
        // 从目录里拿掉这一项: 后面的项与「下一个目录」指针前移
        let tail = min(end + 4, bytes.count)
        put(Array(bytes[g.at + 12..<tail]) + [UInt8](repeating: 0, count: 12), at: g.at)
        let n = UInt16(list.count - 1)
        put(little ? [UInt8(n & 255), UInt8(n >> 8)] : [UInt8(n >> 8), UInt8(n & 255)], at: ifd)
    }

    // MARK: IPTC

    private mutating func iptc(_ r: Range<Int>) {
        var i = r.lowerBound, keep: [UInt8] = [], hit = false
        while i + 5 <= r.upperBound, bytes[i] == 0x1C {
            var n = Int(u16(i + 3, false)!), head = 5
            if n & 0x8000 != 0 {
                let k = n & 0x7FFF
                guard k <= 4, i + 5 + k <= r.upperBound else { break }
                n = bytes[i + 5..<i + 5 + k].reduce(0) { $0 << 8 | Int($1) }
                head += k
            }
            guard i + head + n <= r.upperBound else { break }
            // 26 27 内容地点, 90 城市, 92 街道, 95 省, 100 101 国家
            if bytes[i + 1] == 2, [26, 27, 90, 92, 95, 100, 101].contains(bytes[i + 2]) { hit = true } else { keep += bytes[i..<i + head + n] }
            i += head + n
        }
        guard hit else { return }
        found = true
        keep += bytes[i..<r.upperBound]
        put(keep + [UInt8](repeating: 0, count: r.count - keep.count), at: r.lowerBound)
    }

    // MARK: XMP

    /// mark: RDF 命名空间出现的位置。返回这一段的结尾
    private mutating func xmp(_ mark: Int) -> Int {
        guard let s = bytes[..<mark].lastIndex(of: 0x3C) else { return mark + 1 }
        let root = String(decoding: bytes[(s + 1)..<mark].prefix { !Self.breaks.contains($0) }, as: UTF8.self)
        guard !root.isEmpty, let e = all("</\(root)>", in: mark..<min(bytes.count, mark + 32 << 20)).first else { return mark + 1 }
        var spaces: [String: String] = [:], i = s
        while let open = bytes[i..<e].firstIndex(of: 0x3C) {
            i = open + 1
            if let skip = [("!--", "-->"), ("![CDATA[", "]]>"), ("?", "?>")].first(where: { bytes[i..<e].starts(with: $0.0.utf8) }) {
                guard let close = all(skip.1, in: i..<e).first else { break }
                i = close + skip.1.utf8.count
                continue
            }
            if at(i) == 0x2F { continue }
            let name = word(&i, e)
            var attributes: [(name: String, range: Range<Int>, empty: Bool)] = []
            while true {
                blank(&i, e)
                guard i < e, bytes[i] != 0x3E, bytes[i] != 0x2F else { break }
                let from = i, key = word(&i, e)
                blank(&i, e)
                guard !key.isEmpty, at(i) == 0x3D else { break }
                i += 1
                blank(&i, e)
                guard i < e, let q = at(i), q == 0x22 || q == 0x27, let close = bytes[(i + 1)..<e].firstIndex(of: q) else { break }
                let value = bytes[(i + 1)..<close]
                if key.hasPrefix("xmlns:") { spaces[String(key.dropFirst(6))] = String(decoding: value, as: UTF8.self) }
                i = close + 1
                attributes.append((key, from..<i, value.allSatisfy { $0 == 0x20 }))
            }
            guard let gt = bytes[min(i, e)..<e].firstIndex(of: 0x3E) else { break }
            i = gt + 1
            let p = place(name, spaces)
            if p.strips {
                if bytes[gt - 1] != 0x2F {
                    guard let close = all("</\(name)>", in: i..<e).first else { blocked = true; break }
                    i = close + name.utf8.count + 3
                }
                if p.tells { found = true }
                fill(open..<i, 0x20)
                continue
            }
            for a in attributes {
                let p = place(a.name, spaces)
                if p.tells, !a.empty { found = true }
                if p.strips { fill(a.range, 0x20) }
            }
        }
        return e
    }
    private static let breaks: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D, 0x2F, 0x3E, 0x3D]
    private func word(_ i: inout Int, _ e: Int) -> String {
        let s = i
        while i < e, !Self.breaks.contains(bytes[i]) { i += 1 }
        return String(decoding: bytes[s..<i], as: UTF8.self)
    }
    private func blank(_ i: inout Int, _ e: Int) { while i < e, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 } }
    private func place(_ name: String, _ spaces: [String: String]) -> (strips: Bool, tells: Bool) {
        let p = name.split(separator: ":", maxSplits: 1).map(String.init)
        return p.count == 2 && p[0] != "xmlns" ? PhotoLocation.place(p[0], p[1], spaces[p[0]]) : (false, false)
    }

    // MARK: 其他容器

    /// 改不了、但看得懂的地方: 有地点就整份拒绝
    private mutating func hidden() {
        var blobs: [Data] = []
        // 超过 64 KB 的 XMP 在 JPEG 里分段存放并带校验
        let mark = "http://ns.adobe.com/xmp/extension/\0"
        var parts: [(Int, ArraySlice<UInt8>)] = []
        for p in all(mark) {
            let q = p + mark.utf8.count + 40
            if let n = u16(p - 2, false), let o = u32(q - 4, false), q <= p - 2 + Int(n), p - 2 + Int(n) <= bytes.count { parts.append((Int(o), bytes[q..<p - 2 + Int(n)])) }
        }
        if !parts.isEmpty { blobs.append(parts.sorted { $0.0 < $1.0 }.reduce(into: Data()) { $0.append(contentsOf: $1.1) }) }
        for c in chunks where ["tEXt", "zTXt", "iTXt"].contains(c.type) {
            let d = bytes[c.data]
            guard let z = d.firstIndex(of: 0) else { continue }
            let old = String(decoding: d[..<z], as: UTF8.self).hasPrefix("Raw profile type")
            var text = Data(d[(z + 1)...]), packed = c.type == "zTXt"
            if packed { text = Data(text.dropFirst()) }
            if c.type == "iTXt" {
                packed = text.first == 1
                text = Data(text.dropFirst(2))
                for _ in 0..<2 { if let n = text.firstIndex(of: 0) { text = Data(text[(n + 1)...]) } }
            }
            guard packed || old else { continue }
            if packed { text = (try? (Data(text.dropFirst(2)) as NSData).decompressed(using: .zlib) as Data) ?? Data() }
            blobs.append(old ? Self.hex(text) : text)
        }
        for b in blobs {
            var s = LocationScrubber(b)
            s.run()
            if s.found { found = true; blocked = true }
        }
    }

    /// ImageMagick 把 EXIF 写成十六进制文字: 换行、类型、换行、长度、换行、内容
    private static func hex(_ d: Data) -> Data {
        let digits = d.split(separator: 0x0A).dropFirst(2).joined().compactMap { Character(UnicodeScalar($0)).hexDigitValue.map(UInt8.init) }
        return Data(stride(from: 0, to: digits.count - 1, by: 2).map { digits[$0] << 4 | digits[$0 + 1] })
    }

    /// 动态照片: JPEG 末尾附带的短片另有一份地点
    private mutating func movie() {
        for p in all("xyz") where p >= 5 && bytes[p - 1] == 0xA9 {
            guard let size = u32(p - 5, false).map(Int.init), (13...512).contains(size), let n = u16(p + 3, false), Int(n) + 12 <= size, p - 5 + size <= bytes.count, [0x2B, 0x2D].contains(bytes[p + 7]) else { continue }
            found = true
            put(Array("free".utf8) + [UInt8](repeating: 0, count: size - 8), at: p - 1)
        }
        if !all("com.apple.quicktime.location").isEmpty { found = true; blocked = true }
    }

    private var chunks: [(type: String, data: Range<Int>)] {
        guard bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else { return [] }
        var out: [(type: String, data: Range<Int>)] = [], i = 8
        while let n = u32(i, false).map(Int.init), i + 12 + n <= bytes.count {
            out.append((String(decoding: bytes[i + 4..<i + 8], as: UTF8.self), i + 8..<i + 8 + n))
            i += 12 + n
        }
        return out
    }
    /// PNG 每块自带校验, 改过的要重算
    private mutating func fixPNG() {
        let edited = changed
        for c in chunks where edited.contains(where: { $0.overlaps(c.data) }) {
            var crc = ~UInt32(0)
            for b in bytes[c.data.lowerBound - 4..<c.data.upperBound] {
                crc ^= UInt32(b)
                for _ in 0..<8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xEDB88320 : crc >> 1 }
            }
            crc = ~crc
            put([UInt8(crc >> 24), UInt8(crc >> 16 & 255), UInt8(crc >> 8 & 255), UInt8(crc & 255)], at: c.data.upperBound)
        }
    }
}
