import CoreGraphics
import Foundation
import ImageIO

/// 佳能 CR2 / CR3 容器解析: 只读文件头, 直接取出大小合适的内嵌 JPEG。
/// 系统接口总是解整张全尺寸预览, 列表与选片时慢数倍。
/// 文件内的所有偏移与长度都不可信, 越界一律返回 nil。
struct CanonRaw: Sendable {
    struct Preview: Sendable, Equatable { var offset: UInt64; var length: Int; var width: Int; var height: Int }
    enum Container: Sendable { case cr2, cr3 }

    let container: Container
    private(set) var previews: [Preview] = [] // 由小到大
    private(set) var orientation = 1
    private(set) var model: String?
    /// 机内色彩空间为 sRGB。Adobe RGB 的内嵌 JPEG 可能不带描述文件, 交给系统处理
    private(set) var srgb = false

    init?(_ url: URL) {
        guard let f = Reader(url) else { return nil }
        guard let head = f.read(0, 16) else { return nil }
        if head.ascii(4, 4) == "ftyp", head.ascii(8, 4) == "crx " {
            container = .cr3
            parseCR3(f)
        } else if head.ascii(8, 2) == "CR", head.ascii(0, 2) == "II" {
            container = .cr2
            parseCR2(f)
        } else { return nil }
        previews = previews.compactMap { Self.verified($0, f) }.sorted { $0.width * $0.height < $1.width * $1.height }
        // 160×120 的小图常带黑边, 与主预览比例不同的不用
        if let full = previews.last {
            let aspect = Double(full.width) / Double(full.height)
            previews.removeAll { abs(Double($0.width) / Double($0.height) / aspect - 1) > 0.02 }
        }
    }

    /// 长边不小于 pixel 的最小预览; 都不够大则取最大的
    func preview(for pixel: Int) -> Preview? { previews.first { max($0.width, $0.height) >= pixel } ?? previews.last }

    /// 已摆正的内嵌预览。留 1/4 余量再缩小: 1620 的小预览直接当 1600 用会偏软, 影响清晰度与人脸评分。
    /// 没有足够大的预览时返回 nil, 由调用方走系统解码。
    static func thumbnail(_ url: URL, pixel: Int) -> CGImage? {
        guard let c = CanonRaw(url), c.srgb, let p = c.preview(for: pixel * 5 / 4), max(p.width, p.height) >= min(pixel, 1600), let d = jpeg(url, p),
              let s = CGImageSourceCreateWithData(d as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let im = CGImageSourceCreateThumbnailAtIndex(s, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixel, kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return oriented(im, c.orientation)
    }

    /// 内嵌 JPEG 按传感器方向存放, 方向只写在 RAW 的元数据里
    static func oriented(_ im: CGImage, _ o: Int) -> CGImage? {
        guard o != 1 else { return im }
        let (w, h) = (CGFloat(im.width), CGFloat(im.height))
        let m: CGAffineTransform? = switch o {
        case 2: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case 3: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 4: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case 5: CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case 6: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 7: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 8: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        default: nil
        }
        guard let m, let c = ImageSupport.bitmap(o >= 5 ? im.height : im.width, o >= 5 ? im.width : im.height, im.colorSpace ?? ImageSupport.sRGB) else { return nil }
        c.interpolationQuality = .none
        c.concatenate(m)
        c.draw(im, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage()
    }

    static func jpeg(_ url: URL, _ p: Preview) -> Data? { Reader(url)?.read(p.offset, p.length) }

    // MARK: CR3 (ISO BMFF)

    private static let canonUUID: [UInt8] = [0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0, 0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48]
    private static let previewUUID: [UInt8] = [0xEA, 0xF4, 0x2B, 0x5E, 0x1C, 0x98, 0x4B, 0x88, 0xB9, 0xFB, 0xB7, 0xDC, 0x40, 0x6E, 0x4D, 0x16]
    private struct Box { var type: String; var start: UInt64; var end: UInt64 }

    private static func boxes(_ f: Reader, _ from: UInt64, _ to: UInt64) -> [Box] {
        var out: [Box] = [], at = from
        while out.count < 256, at < to, to - at >= 8, let h = f.read(at, 8), let small = h.u32(0, big: true), let type = h.ascii(4, 4) {
            var size = UInt64(small), header: UInt64 = 8
            if small == 1 {
                guard let l = f.read(at + 8, 8), let hi = l.u32(0, big: true), let lo = l.u32(4, big: true) else { break }
                size = UInt64(hi) << 32 | UInt64(lo)
                header = 16
            } else if small == 0 { size = to - at }
            guard size >= header, size <= to - at else { break }
            out.append(Box(type: type, start: at + header, end: at + size))
            at += size
        }
        return out
    }

    private mutating func parseCR3(_ f: Reader) {
        for b in Self.boxes(f, 0, f.size) {
            if b.type == "moov" {
                for m in Self.boxes(f, b.start, b.end) {
                    if m.type == "uuid", m.end - m.start >= 16, f.read(m.start, 16)?.bytes == Self.canonUUID {
                        for c in Self.boxes(f, m.start + 16, m.end) { parseCanonBox(f, c) }
                    } else if m.type == "trak" { parseTrack(f, m) }
                }
            } else if b.type == "uuid", b.end - b.start > 24, f.read(b.start, 16)?.bytes == Self.previewUUID {
                // uuid 后有 8 字节计数, 再是 PRVW
                for c in Self.boxes(f, b.start + 24, b.end) where c.type == "PRVW" {
                    guard let h = f.read(c.start, 16), let n = h.u32(12, big: true) else { continue }
                    previews.append(Preview(offset: c.start + 16, length: Int(n), width: 0, height: 0))
                }
            }
        }
    }

    private mutating func parseCanonBox(_ f: Reader, _ c: Box) {
        guard c.end - c.start < 4 << 20 else { return }
        switch c.type {
        case "CMT1":
            guard let d = f.read(c.start, Int(c.end - c.start)), let t = TIFF(d), let ifd = t.ifd(t.first) else { return }
            parseMain(t, ifd)
        case "CMT2":
            guard let d = f.read(c.start, Int(c.end - c.start)), let t = TIFF(d), let ifd = t.ifd(t.first) else { return }
            parseExif(t, ifd)
        case "THMB":
            guard let h = f.read(c.start, 16), let n = h.u32(8, big: true) else { return }
            previews.append(Preview(offset: c.start + 16, length: Int(n), width: 0, height: 0))
        default: break
        }
    }

    /// 第一条轨是全尺寸 JPEG; RAW 轨由 verified 的 JPEG 检查剔除
    private mutating func parseTrack(_ f: Reader, _ trak: Box) {
        func child(_ b: Box?, _ type: String) -> Box? { b.flatMap { b in Self.boxes(f, b.start, b.end).first { $0.type == type } } }
        guard let stbl = child(child(child(trak, "mdia"), "minf"), "stbl"), let sz = child(stbl, "stsz"), let h = f.read(sz.start, 12), let fixed = h.u32(4, big: true) else { return }
        guard let length = fixed != 0 ? fixed : f.read(sz.start + 12, 4)?.u32(0, big: true) else { return }
        var offset: UInt64?
        if let co = child(stbl, "co64"), let d = f.read(co.start + 8, 8), let hi = d.u32(0, big: true), let lo = d.u32(4, big: true) { offset = UInt64(hi) << 32 | UInt64(lo) }
        else if let co = child(stbl, "stco"), let d = f.read(co.start + 8, 4), let v = d.u32(0, big: true) { offset = UInt64(v) }
        if let offset { previews.append(Preview(offset: offset, length: Int(length), width: 0, height: 0)) }
    }

    // MARK: CR2 (TIFF)

    private mutating func parseCR2(_ f: Reader) {
        // 元数据与 MakerNote 都在文件开头; 预览只记录位置
        guard let d = f.read(0, Int(min(f.size, 1 << 20))), let t = TIFF(d), let main = t.ifd(t.first) else { return }
        parseMain(t, main)
        if let e = main.value(0x8769), let exif = t.ifd(e) {
            parseExif(t, exif)
        }
        if let o = main.value(0x111), let n = main.value(0x117) { previews.append(Preview(offset: UInt64(o), length: n, width: 0, height: 0)) }
        if let thumb = t.ifd(main.next), let o = thumb.value(0x201), let n = thumb.value(0x202) { previews.append(Preview(offset: UInt64(o), length: n, width: 0, height: 0)) }
    }

    // MARK: 标签

    private mutating func parseMain(_ t: TIFF, _ i: TIFF.IFD) {
        if let o = i.value(0x112), (1...8).contains(o) { orientation = o }
        model = t.string(i, 0x110) ?? model
    }
    private mutating func parseExif(_ t: TIFF, _ i: TIFF.IFD) {
        srgb = i.value(0xA001) == 1
    }

    /// 确认确实是 JPEG 并读出真实尺寸 (容器里记录的尺寸不一定准)
    private static func verified(_ p: Preview, _ f: Reader) -> Preview? {
        guard p.length > 64, UInt64(p.length) <= f.size, p.offset <= f.size - UInt64(p.length), let d = f.read(p.offset, min(p.length, 256 << 10)) else { return nil }
        guard d.u16(0, big: true) == 0xFFD8 else { return nil }
        var at = 2
        while let m = d.u16(at, big: true), m >> 8 == 0xFF {
            let c = m & 0xFF
            if c == 0xFF { at += 1; continue }
            guard let n = d.u16(at + 2, big: true), n >= 2 else { return nil }
            // CR2 的 RAW 数据是无损 JPEG (SOF3), 不能当预览
            if c == 0xC0 || c == 0xC1 || c == 0xC2 {
                guard let h = d.u16(at + 5, big: true), let w = d.u16(at + 7, big: true), w > 0, h > 0 else { return nil }
                return Preview(offset: p.offset, length: p.length, width: Int(w), height: Int(h))
            }
            if c == 0xDA || (0xC3...0xCF).contains(c) && c != 0xC4 && c != 0xC8 && c != 0xCC { return nil }
            at += 2 + Int(n)
        }
        return nil
    }

    // MARK: 读取

    /// 用 pread 而不是内存映射: 存储卡中途拔出时只会读失败, 不会崩溃
    private final class Reader {
        private let fd: Int32
        let size: UInt64
        init?(_ url: URL) {
            fd = open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            var s = stat()
            guard fstat(fd, &s) == 0, s.st_size > 16 else { close(fd); return nil }
            size = UInt64(s.st_size)
        }
        deinit { if fd >= 0 { close(fd) } }
        func read(_ at: UInt64, _ n: Int) -> Data? {
            guard n > 0, UInt64(n) <= size, at <= size - UInt64(n) else { return nil }
            var d = Data(count: n), got = 0
            let ok = d.withUnsafeMutableBytes { p -> Bool in
                while got < n {
                    let k = pread(fd, p.baseAddress! + got, n - got, off_t(at) + off_t(got))
                    if k < 0, errno == EINTR { continue }
                    if k <= 0 { return false }
                    got += k
                }
                return true
            }
            return ok ? d : nil
        }
    }

    private struct TIFF {
        struct Entry { var tag: UInt16; var type: UInt16; var count: Int; var offset: Int; var value: Int? }
        struct IFD {
            var entries: [Entry]; var next: Int
            func entry(_ t: UInt16) -> Entry? { entries.first { $0.tag == t } }
            func value(_ t: UInt16) -> Int? { entry(t)?.value }
        }
        let data: Data, big: Bool, first: Int
        init?(_ d: Data) {
            guard let bom = d.ascii(0, 2), bom == "II" || bom == "MM" else { return nil }
            big = bom == "MM"
            guard d.u16(2, big: big) == 42, let o = d.u32(4, big: big) else { return nil }
            data = d
            first = Int(o)
        }
        func ifd(_ at: Int) -> IFD? {
            guard at >= 8, let n = data.u16(at, big: big), n <= 1024 else { return nil }
            var es: [Entry] = []
            for i in 0..<Int(n) {
                let p = at + 2 + i * 12
                guard let tag = data.u16(p, big: big), let type = data.u16(p + 2, big: big), let c = data.u32(p + 4, big: big), let raw = data.u32(p + 8, big: big) else { return nil }
                let unit = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8][Int(type)] ?? 1
                let inline = Int(c) * unit <= 4
                let value: Int? = type == 3 ? data.u16(p + 8, big: big).map(Int.init) : type == 4 ? Int(raw) : nil
                es.append(Entry(tag: tag, type: type, count: Int(c), offset: inline ? p + 8 : Int(raw), value: c >= 1 ? value : nil))
            }
            return IFD(entries: es, next: Int(data.u32(at + 2 + Int(n) * 12, big: big) ?? 0))
        }
        func string(_ i: IFD, _ tag: UInt16) -> String? {
            guard let e = i.entry(tag), e.type == 2, e.count > 1, e.count < 4096, let b = data.slice(e.offset, e.count) else { return nil }
            let s = String(decoding: b.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
    }
}

private extension Data {
    var bytes: [UInt8] { [UInt8](self) }
    func slice(_ at: Int, _ n: Int) -> Data? {
        guard at >= 0, n >= 0, n <= count, at <= count - n else { return nil }
        return self[(startIndex + at)..<(startIndex + at + n)]
    }
    func u16(_ at: Int, big: Bool) -> UInt16? {
        guard let s = slice(at, 2) else { return nil }
        let (a, b) = (UInt16(s[s.startIndex]), UInt16(s[s.startIndex + 1]))
        return big ? a << 8 | b : b << 8 | a
    }
    func u32(_ at: Int, big: Bool) -> UInt32? {
        guard let a = u16(at, big: big), let b = u16(at + 2, big: big) else { return nil }
        return big ? UInt32(a) << 16 | UInt32(b) : UInt32(b) << 16 | UInt32(a)
    }
    func ascii(_ at: Int, _ n: Int) -> String? { slice(at, n).flatMap { String(bytes: $0, encoding: .ascii) } }
}
