// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

public enum MOBIError: Error, Sendable, Equatable { case notMOBI, drm, unsupportedCompression(Int), corrupt(String) }

/// A Mobipocket/Kindle book decoded into HTML parts and resources. Not Sendable; open one per task.
public final class MOBIBook {
    public let hasKF8: Bool
    public let metadata: BookMetadata
    public let manifest: BookManifest
    private let file: Data
    private let texts: [String: Data]          // text/partNNNN.html, styles/flowNNNN.css
    private let images: [String: Range<Int>]   // images/NNNNN.ext → byte range in `file`

    public convenience init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(data: Data) throws {
        let file = data.startIndex == 0 ? data : Data(data)
        let db = try PalmDB(file)
        let h0 = try Header(try db.rec(0))
        guard h0.encryption == 0 else { throw MOBIError.drm }

        // Standalone KF8 (version 8) or a joint file whose EXTH 121 points at the KF8 header record.
        var kf8: (base: Int, header: Header)?
        if h0.version == 8 { kf8 = (0, h0) }
        else if let b = h0.exth[121]?.first.flatMap({ try? $0.be32(0) }), b > 0, b < db.count,
                let h = try? Header(try db.rec(b)), h.version == 8 {
            kf8 = (b, h)
        }
        if let kf8, kf8.header.encryption != 0 { throw MOBIError.drm }

        // Images: joint files keep them once, after the MOBI6 text; fall back to the KF8 header's own pointer.
        let candidates = [h0.firstImage, kf8.flatMap { k in k.header.firstImage.map { $0 + k.base } }]
        let imgTable = MOBIBook.imageTable(db, candidates.compactMap { $0 })
        var imageRanges: [String: Range<Int>] = [:]
        for (n, img) in imgTable { imageRanges[MOBIBook.imagePath(n, img.ext)] = img.range }
        let ctx = BuildContext(db: db, images: imgTable)

        let title = h0.exth[503]?.first.map(lossyString) ?? h0.fullName ?? db.name
        var built: Built
        if let kf8 {
            built = try KF8.build(ctx, base: kf8.base, header: kf8.header)
        } else {
            built = try MOBI6.build(ctx, header: h0, title: title)
        }

        var meta = BookMetadata(title: title.isEmpty ? "Untitled" : title)
        meta.authors = (h0.exth[100] ?? []).map { Person(name: lossyString($0)) }
        meta.publisher = h0.exth[101]?.first.map(lossyString)
        meta.description = h0.exth[103]?.first.map(lossyString)
        meta.isbn = h0.exth[104]?.first.map(lossyString)
        meta.publishedDate = h0.exth[106]?.first.map(lossyString)
        meta.language = h0.exth[524]?.first.map(lossyString)
        meta.tags = (h0.exth[105] ?? []).map(lossyString)

        var cover: String?
        if let off = h0.exth[201]?.first.flatMap({ try? $0.be32(0) }), let img = imgTable[off + 1] {
            cover = MOBIBook.imagePath(off + 1, img.ext)
        }
        var texts: [String: Data] = built.styles
        var spine: [BookManifest.SpineItem] = []
        for (path, d) in built.parts {
            texts[path] = d
            spine.append(.init(href: path, mediaType: "text/html", length: Int64(d.count)))
        }
        built.parts = []

        self.file = file
        self.texts = texts
        self.images = imageRanges
        self.hasKF8 = kf8 != nil
        self.metadata = meta
        self.manifest = BookManifest(spine: spine, toc: built.toc, coverHref: cover)
    }

    /// PalmDB type+creator "BOOKMOBI" at bytes 60..<68.
    public static func isMOBI(_ head: Data) -> Bool {
        head.count >= 68 && Array(head.prefix(68).suffix(8)) == Array("BOOKMOBI".utf8)
    }

    public func coverData() -> Data? {
        manifest.coverHref.flatMap { try? data(forHref: $0) }
    }

    public func data(forHref href: String) throws -> Data {
        let path = String(href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        if let d = texts[path] { return d }
        if let r = images[path] { return Data(file[r]) }
        throw EPUBError.missingResource(path)
    }

    static func imagePath(_ n: Int, _ ext: String) -> String { String(format: "images/%05d.%@", n, ext) }

    /// Image records by 1-based number (record - firstImage + 1), starting at the first candidate that holds an image.
    /// Non-image records (fonts, FLIS, EOF…) are skipped but still count, so `recindex`/`kindle:embed` numbers stay right.
    private static func imageTable(_ db: PalmDB, _ candidates: [Int]) -> [Int: Image] {
        for first in candidates where first > 0 && first < db.count {
            guard sniff(db, first) != nil else { continue }
            var out: [Int: Image] = [:]
            for r in first..<db.count {
                if let ext = sniff(db, r) { out[r - first + 1] = Image(ext: ext, range: db.recs[r]) }
            }
            return out
        }
        return [:]
    }

    private static func sniff(_ db: PalmDB, _ r: Int) -> String? {
        let b = Array(db.data[db.recs[r]].prefix(12))
        if b.count >= 4, b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return "jpg" }
        if b.count >= 8, b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return "png" }
        if b.count >= 4, b[0] == 0x47, b[1] == 0x49, b[2] == 0x46, b[3] == 0x38 { return "gif" }
        if b.count >= 10, b[0] == 0x42, b[1] == 0x4D, b[6...9].allSatisfy({ $0 == 0 }) { return "bmp" }
        return nil
    }
}

// MARK: - Internals

struct Image { let ext: String; let range: Range<Int> }

struct BuildContext {
    let db: PalmDB
    let images: [Int: Image]
    func imagePath(_ n: Int) -> String? { images[n].map { MOBIBook.imagePath(n, $0.ext) } }
}

struct Built {
    var parts: [(path: String, data: Data)] = []
    var styles: [String: Data] = [:]
    var toc: [BookManifest.TOCEntry] = []
}

struct PalmDB {
    let data: Data
    let recs: [Range<Int>]
    var count: Int { recs.count }
    let name: String

    init(_ data: Data) throws {
        guard MOBIBook.isMOBI(data) else { throw MOBIError.notMOBI }
        let head = Array(data.prefix(78))
        guard head.count == 78 else { throw MOBIError.corrupt("short PalmDB header") }
        let n = try head.be16(76)
        guard n > 0, 78 + 8 * n <= data.count else { throw MOBIError.corrupt("record table out of range") }
        let table = Array(data[78..<78 + 8 * n])
        var offs = try (0..<n).map { try table.be32($0 * 8) }
        offs.append(data.count)
        for i in 0..<n where offs[i] > offs[i + 1] || offs[i] < 78 + 8 * n { throw MOBIError.corrupt("record \(i) offset out of order") }
        self.data = data
        self.recs = (0..<n).map { offs[$0]..<offs[$0 + 1] }
        self.name = lossyString(head.prefix(32).prefix { $0 != 0 })
    }

    func rec(_ i: Int) throws -> [UInt8] {
        guard i >= 0, i < recs.count else { throw MOBIError.corrupt("record \(i) out of range") }
        return Array(data[recs[i]])
    }
}

/// PalmDOC header + MOBI header (+ EXTH) of one "record 0".
struct Header {
    var compression = 0, textLength = 0, textRecords = 0, recordSize = 0, encryption = 0
    var version = 0, encoding = 1252, extraFlags = 0
    var fullName: String?
    var firstImage: Int?
    var fdst: Int?, ncx: Int?, frag: Int?, skel: Int?
    var exth: [Int: [[UInt8]]] = [:]

    init(_ r: [UInt8]) throws {
        compression = try r.be16(0)
        textLength = try r.be32(4)
        textRecords = try r.be16(8)
        recordSize = try r.be16(10)
        encryption = try r.be16(12)
        guard r.has("MOBI", at: 16) else { throw MOBIError.corrupt("no MOBI header") }
        let hlen = try r.be32(20)
        guard hlen >= 24, 16 + hlen <= r.count else { throw MOBIError.corrupt("bad MOBI header length") }
        // Fields past the header's declared length don't exist.
        func field(_ o: Int) -> Int? {
            guard o + 4 <= 16 + hlen, let v = try? r.be32(o) else { return nil }
            return v
        }
        func ptr(_ o: Int) -> Int? { field(o).flatMap { $0 == 0xFFFF_FFFF ? nil : $0 } }
        encoding = field(28) ?? 1252
        version = field(36) ?? 0
        firstImage = ptr(108)
        extraFlags = field(240) ?? 0
        fdst = ptr(0xC0); ncx = ptr(0xF4); frag = ptr(0xF8); skel = ptr(0xFC)
        if let o = field(84), let n = field(88), n < 4096, o >= 0, o + n <= r.count { fullName = lossyString(r[o..<o + n]) }
        if let flags = field(128), flags & 0x40 != 0 { exth = (try? Header.parseEXTH(r, 16 + hlen)) ?? [:] }
    }

    private static func parseEXTH(_ r: [UInt8], _ p: Int) throws -> [Int: [[UInt8]]] {
        guard r.has("EXTH", at: p) else { return [:] }
        let n = try r.be32(p + 8)
        var q = p + 12
        var out: [Int: [[UInt8]]] = [:]
        for _ in 0..<min(n, 1024) {
            let type = try r.be32(q), len = try r.be32(q + 4)
            guard len >= 8, q + len <= r.count else { throw MOBIError.corrupt("bad EXTH record") }
            out[type, default: []].append(Array(r[q + 8..<q + len]))
            q += len
        }
        return out
    }
}

enum PalmDoc {
    static let maxRecordOut = 65_536 + 1_024
    static let maxTotal = 256 << 20

    /// PalmDOC LZ77.
    static func decompress(_ s: [UInt8], limit: Int = maxRecordOut) throws -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(min(limit, s.count * 4))
        var i = 0
        while i < s.count {
            let c = s[i]
            i += 1
            switch c {
            case 0x01...0x08:
                guard i + Int(c) <= s.count else { throw MOBIError.corrupt("truncated literal run") }
                out += s[i..<i + Int(c)]
                i += Int(c)
            case 0x80...0xBF:
                guard i < s.count else { throw MOBIError.corrupt("truncated match") }
                let d = (Int(c) << 8 | Int(s[i])) & 0x3FFF
                i += 1
                let len = (d & 7) + 3, dist = d >> 3
                guard dist > 0, dist <= out.count else { throw MOBIError.corrupt("bad match distance") }
                guard out.count + len <= limit else { throw MOBIError.corrupt("record too large") }
                for _ in 0..<len { out.append(out[out.count - dist]) }
            case 0xC0...0xFF:
                out.append(0x20)
                out.append(c ^ 0x80)
            default:
                out.append(c)
            }
            guard out.count <= limit else { throw MOBIError.corrupt("record too large") }
        }
        return out
    }

    /// Length of the record's real text: drops the multibyte overlap and TBS trailing entries (extra-data flags).
    static func textEnd(_ r: [UInt8], flags: Int) throws -> Int {
        var end = r.count
        for bit in 1..<16 where flags & (1 << bit) != 0 {
            var size = 0, shift = 0, p = end, n = 0
            while true {
                guard p > 0, n < 4 else { throw MOBIError.corrupt("bad trailing entry") }
                p -= 1; n += 1
                size |= Int(r[p] & 0x7F) << shift
                shift += 7
                if r[p] & 0x80 != 0 { break }
            }
            guard size >= n, size <= end else { throw MOBIError.corrupt("bad trailing entry size") }
            end -= size
        }
        if flags & 1 != 0 {
            guard end > 0 else { throw MOBIError.corrupt("bad multibyte trailer") }
            let n = Int(r[end - 1] & 3) + 1
            guard n <= end else { throw MOBIError.corrupt("bad multibyte trailer") }
            end -= n
        }
        return end
    }

    /// All text records of the book whose record 0 is `base`, decompressed and joined, cut to the declared length.
    static func text(_ db: PalmDB, base: Int, _ h: Header) throws -> [UInt8] {
        switch h.compression {
        case 1, 2: break
        // ponytail: HUFF/CDIC (17480) not implemented, so such books fail import; add it with a hand-built HUFF/CDIC test record.
        case 17480: throw MOBIError.unsupportedCompression(17480)
        default: throw MOBIError.unsupportedCompression(h.compression)
        }
        guard base + h.textRecords < db.count else { throw MOBIError.corrupt("text records past end of file") }
        var out: [UInt8] = []
        for i in 1...max(h.textRecords, 1) where i <= h.textRecords {
            let r = try db.rec(base + i)
            let body = Array(r[0..<(try textEnd(r, flags: h.extraFlags))])
            out += h.compression == 2 ? try decompress(body) : body
            guard body.count <= maxRecordOut, out.count <= maxTotal else { throw MOBIError.corrupt("text too large") }
        }
        if out.count > h.textLength { out.removeLast(out.count - h.textLength) }
        return out
    }
}
