// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

// Byte-level helpers and the INDX/TAGX/CNCX reader shared by MOBI6 (NCX) and KF8 (SKEL, FRAG, NCX).
// Everything reads from untrusted bytes: every access is bounds-checked and throws `.corrupt`.

extension Array where Element == UInt8 {
    func be16(_ o: Int) throws -> Int {
        guard o >= 0, o + 2 <= count else { throw MOBIError.corrupt("truncated at \(o)") }
        return Int(self[o]) << 8 | Int(self[o + 1])
    }

    func be32(_ o: Int) throws -> Int {
        guard o >= 0, o + 4 <= count else { throw MOBIError.corrupt("truncated at \(o)") }
        return Int(self[o]) << 24 | Int(self[o + 1]) << 16 | Int(self[o + 2]) << 8 | Int(self[o + 3])
    }

    /// First index of an ASCII pattern in `from..<to`; `ci` compares case-insensitively (pattern must be lowercase).
    func find(_ pat: String, from: Int = 0, to: Int? = nil, ci: Bool = false) -> Int? {
        let p = Array(pat.utf8), end = Swift.min(to ?? count, count)
        guard !p.isEmpty, from >= 0, end - from >= p.count else { return nil }
        @inline(__always) func lc(_ b: UInt8) -> UInt8 { ci && b >= 65 && b <= 90 ? b + 32 : b }
        var i = from
        while i <= end - p.count {
            if lc(self[i]) == p[0] {
                var j = 1
                while j < p.count, lc(self[i + j]) == p[j] { j += 1 }
                if j == p.count { return i }
            }
            i += 1
        }
        return nil
    }

    func has(_ pat: String, at o: Int, ci: Bool = false) -> Bool {
        let p = Array(pat.utf8)
        guard o >= 0, o + p.count <= count else { return false }
        for (k, c) in p.enumerated() {
            let b = self[o + k]
            if (ci && b >= 65 && b <= 90 ? b + 32 : b) != c { return false }
        }
        return true
    }

    /// Forward varint as used in INDX entries: 7 bits per byte, the last byte has the high bit set.
    func varint(_ p: inout Int, limit: Int? = nil) throws -> Int {
        let end = Swift.min(limit ?? count, count)
        var v = 0
        for _ in 0..<5 {
            guard p < end else { throw MOBIError.corrupt("truncated varint") }
            let b = self[p]
            p += 1
            v = v << 7 | Int(b & 0x7F)
            if b & 0x80 != 0 { return v }
        }
        throw MOBIError.corrupt("overlong varint")
    }
}

func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }

func lossyString(_ b: some Collection<UInt8>) -> String {
    String(data: Data(b), encoding: .utf8) ?? String(data: Data(b), encoding: .windowsCP1252) ?? String(decoding: b, as: UTF8.self)
}

/// Tags stripped, entities decoded, whitespace collapsed.
func plainText(_ b: some Collection<UInt8>) -> String {
    var out = [UInt8](), inTag = false
    for c in b {
        if c == 0x3C { inTag = true } else if c == 0x3E, inTag { inTag = false } else if !inTag { out.append(c) }
    }
    var s = lossyString(out)
    if s.contains("&") {
        var r = "", i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].prefix(12).firstIndex(of: ";") {
                let ent = s[s.index(after: i)..<semi]
                let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]
                var ch: String?
                if let n = named[String(ent)] { ch = n }
                else if ent.hasPrefix("#x") || ent.hasPrefix("#X"), let v = UInt32(ent.dropFirst(2), radix: 16), let u = Unicode.Scalar(v) { ch = String(u) }
                else if ent.hasPrefix("#"), let v = UInt32(ent.dropFirst()), let u = Unicode.Scalar(v) { ch = String(u) }
                if let ch { r += ch; i = s.index(after: semi); continue }
            }
            r.append(s[i])
            i = s.index(after: i)
        }
        s = r
    }
    return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

struct IndexEntry {
    var ident: [UInt8]
    var tags: [Int: [Int]]
}

struct MOBIIndex {
    var entries: [IndexEntry] = []
    var cncx: [UInt8] = []

    /// String at `off` in the concatenated CNCX records: varint length, then UTF-8.
    func label(at off: Int) -> String? {
        var p = off
        guard off >= 0, let n = try? cncx.varint(&p), n >= 0, p + n <= cncx.count else { return nil }
        return lossyString(cncx[p..<p + n])
    }

    /// Reads the index whose header record is `idx`: header (TAGX), data records, then CNCX records.
    static func read(_ db: PalmDB, at idx: Int) throws -> MOBIIndex {
        let h = try db.rec(idx)
        guard h.has("INDX", at: 0) else { throw MOBIError.corrupt("no INDX at record \(idx)") }
        let dataCount = try h.be32(24), cncxCount = try h.be32(52), tagx = try h.be32(180)
        guard dataCount <= db.count, cncxCount <= db.count, h.has("TAGX", at: tagx) else { throw MOBIError.corrupt("bad index header") }
        let tagxLen = try h.be32(tagx + 4), ctrlCount = try h.be32(tagx + 8)
        guard tagxLen >= 12, tagx + tagxLen <= h.count, ctrlCount <= 16 else { throw MOBIError.corrupt("bad TAGX") }
        var tagDefs: [(tag: Int, nvals: Int, mask: Int, eof: Bool)] = []
        var q = tagx + 12
        while q + 4 <= tagx + tagxLen {
            tagDefs.append((Int(h[q]), Int(h[q + 1]), Int(h[q + 2]), h[q + 3] & 1 != 0))
            q += 4
        }

        var out = MOBIIndex()
        for r in idx + 1..<idx + 1 + dataCount {
            let d = try db.rec(r)
            guard d.has("INDX", at: 0) else { throw MOBIError.corrupt("no INDX at record \(r)") }
            let idxt = try d.be32(20), n = try d.be32(24)
            guard n <= 0xFFFF, d.has("IDXT", at: idxt), idxt + 4 + 2 * n <= d.count else { throw MOBIError.corrupt("bad IDXT") }
            let offs = try (0..<n).map { try d.be16(idxt + 4 + 2 * $0) }
            for (k, start) in offs.enumerated() {
                let end = k + 1 < n ? offs[k + 1] : idxt
                guard start < end, end <= d.count else { throw MOBIError.corrupt("bad index entry bounds") }
                out.entries.append(try parseEntry(d, start, end, ctrlCount, tagDefs))
            }
        }
        for r in idx + 1 + dataCount..<idx + 1 + dataCount + cncxCount { out.cncx += try db.rec(r) }
        return out
    }

    private static func parseEntry(_ d: [UInt8], _ start: Int, _ end: Int, _ ctrlCount: Int,
                                   _ defs: [(tag: Int, nvals: Int, mask: Int, eof: Bool)]) throws -> IndexEntry {
        var p = start
        let il = Int(d[p])
        p += 1
        guard p + il + ctrlCount <= end else { throw MOBIError.corrupt("index entry too short") }
        let ident = Array(d[p..<p + il])
        p += il
        let ctrl = Array(d[p..<p + ctrlCount])
        p += ctrlCount

        var present: [(tag: Int, nvals: Int, count: Int, bytes: Int)] = []
        var ci = 0
        for t in defs {
            if t.eof { ci += 1; continue }
            guard ci < ctrl.count else { throw MOBIError.corrupt("TAGX/control byte mismatch") }
            let v = Int(ctrl[ci]) & t.mask
            if v == 0 || t.mask == 0 { continue }
            if v == t.mask {
                if t.mask.nonzeroBitCount > 1 { present.append((t.tag, t.nvals, 0, try d.varint(&p, limit: end))) }
                else { present.append((t.tag, t.nvals, 1, 0)) }
            } else {
                present.append((t.tag, t.nvals, v >> t.mask.trailingZeroBitCount, 0))
            }
        }
        var tags: [Int: [Int]] = [:]
        for t in present {
            var vals: [Int] = []
            if t.bytes > 0 {
                guard t.bytes <= end - start else { throw MOBIError.corrupt("tag byte length too large") }
                var used = 0
                while used < t.bytes {
                    let b = p
                    vals.append(try d.varint(&p, limit: end))
                    used += p - b
                }
            } else {
                guard t.count * t.nvals <= 4096 else { throw MOBIError.corrupt("too many tag values") }
                for _ in 0..<t.count * t.nvals { vals.append(try d.varint(&p, limit: end)) }
            }
            tags[t.tag, default: []] += vals
        }
        return IndexEntry(ident: ident, tags: tags)
    }
}

/// Flat rows (parent = index of another row, nil for top level) → nested entries. Nil rows are skipped;
/// cycles and anything deeper than 16 levels are dropped, so hostile input can't recurse without bound.
func nestTOC(_ rows: [(title: String, href: String, parent: Int?)?]) -> [BookManifest.TOCEntry] {
    var kids: [Int: [Int]] = [:], roots: [Int] = []
    for (i, r) in rows.enumerated() {
        guard let r else { continue }
        if let p = r.parent, p != i, p >= 0, p < rows.count, rows[p] != nil { kids[p, default: []].append(i) } else { roots.append(i) }
    }
    var seen = Set<Int>()
    func build(_ i: Int, _ depth: Int) -> BookManifest.TOCEntry? {
        guard depth < 16, let r = rows[i], seen.insert(i).inserted else { return nil }
        return .init(title: r.title, href: r.href, children: (kids[i] ?? []).compactMap { build($0, depth + 1) })
    }
    return roots.compactMap { build($0, 0) }
}

/// First heading's text, else "Part N".
func partTitle(_ html: [UInt8], _ n: Int) -> String {
    for lvl in 1...6 {
        if let s = html.find("<h\(lvl)", ci: true), let gt = html.find(">", from: s), let e = html.find("</h\(lvl)", from: gt, ci: true) {
            let t = plainText(html[gt + 1..<e])
            if !t.isEmpty { return t }
        }
    }
    return "Part \(n)"
}
