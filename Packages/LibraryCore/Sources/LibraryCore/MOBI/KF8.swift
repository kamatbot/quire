// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

/// KF8 (AZW3): skeleton + fragment indexes rebuild the HTML parts, FDST splits off the CSS/SVG flows.
enum KF8 {
    static func build(_ ctx: BuildContext, base: Int, header h: Header) throws -> Built {
        let db = ctx.db
        let t = try PalmDoc.text(db, base: base, h)
        guard let skelRec = h.skel, let fragRec = h.frag else { throw MOBIError.corrupt("KF8 without skeleton/fragment index") }
        let skels = try MOBIIndex.read(db, at: base + skelRec).entries
        let frags = try MOBIIndex.read(db, at: base + fragRec).entries
        guard skels.count <= 100_000, frags.count <= 200_000 else { throw MOBIError.corrupt("too many parts") }

        // Flows: FDST gives (start, end) pairs; flow 0 is the markup, the rest are CSS/SVG.
        var flows: [Range<Int>] = [0..<t.count]
        if let f = h.fdst, let fd = try? db.rec(base + f), fd.has("FDST", at: 0) {
            let off = try fd.be32(4), n = try fd.be32(8)
            guard n >= 1, n <= 100_000, off + 8 * n <= fd.count else { throw MOBIError.corrupt("bad FDST") }
            flows = try (0..<n).map { k in
                let s = try fd.be32(off + 8 * k), e = try fd.be32(off + 8 * k + 4)
                guard s <= e, e <= t.count else { throw MOBIError.corrupt("flow out of range") }
                return s..<e
            }
        }

        // Assemble: skeleton text with its fragments inserted. Fragments follow their skeleton in the raw text, in order;
        // an insert position is a raw-text offset as if every earlier part were already assembled.
        var raws: [[UInt8]] = [], regions: [Range<Int>] = [], fidToPart: [Int] = []
        var cursor = 0
        for e in skels {
            guard let g = e.tags[6], g.count >= 2, let cnt = e.tags[1]?.first, cnt >= 0, cursor + cnt <= frags.count else { throw MOBIError.corrupt("bad skeleton entry") }
            let (start, len) = (g[0], g[1])
            guard start >= 0, len >= 0, start + len <= t.count else { throw MOBIError.corrupt("skeleton out of range") }
            var doc = Array(t[start..<start + len])
            var ptr = start + len
            for fe in frags[cursor..<cursor + cnt] {
                guard let fg = fe.tags[6], fg.count >= 2, fg[1] >= 0, ptr + fg[1] <= t.count,
                      let ins = Int(String(decoding: fe.ident, as: UTF8.self)).map({ $0 - start }), ins >= 0, ins <= doc.count
                else { throw MOBIError.corrupt("bad fragment entry") }
                doc.insert(contentsOf: t[ptr..<ptr + fg[1]], at: ins)
                ptr += fg[1]
                fidToPart.append(raws.count)
            }
            cursor += cnt
            raws.append(doc)
            regions.append(start..<ptr)
        }
        guard !raws.isEmpty else { throw MOBIError.corrupt("book has no parts") }

        var styleNames: [Int: String] = [:]
        for k in flows.indices.dropFirst() {
            let f = t[flows[k]].drop { isSpace($0) }
            styleNames[k] = String(format: "styles/flow%04d.%@", k, f.first == 0x3C ? "svg" : "css")
        }

        var built = Built()
        for (k, raw) in raws.enumerated() {
            built.parts.append((String(format: "text/part%04d.html", k),
                                Data(rewrite(raw, ctx, fidToPart: fidToPart, styleNames: styleNames))))
        }
        for (k, name) in styleNames.sorted(by: { $0.key < $1.key }) {
            built.styles[name] = Data(rewrite(Array(t[flows[k]]), ctx, fidToPart: fidToPart, styleNames: styleNames))
        }

        // TOC from the NCX index; positions are raw-text offsets, mapped to the part whose region holds them.
        func part(at pos: Int) -> Int? { regions.firstIndex { $0.contains(pos) } }
        if let n = h.ncx, n < db.count, let ncx = try? MOBIIndex.read(db, at: base + n) {
            let rows: [(title: String, href: String, parent: Int?)?] = ncx.entries.map { e in
                var k: Int?
                if let fid = e.tags[6]?.first, fid >= 0, fid < fidToPart.count { k = fidToPart[fid] }
                else if let pos = e.tags[1]?.first { k = part(at: pos) }
                guard let k, let label = e.tags[3]?.first.flatMap(ncx.label(at:)), !label.isEmpty else { return nil }
                return (label, String(format: "text/part%04d.html", k), e.tags[21]?.first)
            }
            built.toc = nestTOC(rows)
        }
        if built.toc.isEmpty {
            built.toc = raws.enumerated().map { .init(title: partTitle($1, $0 + 1), href: String(format: "text/part%04d.html", $0), children: []) }
        }
        return built
    }

    /// `kindle:embed:XXXX` → image, `kindle:flow:XXXX` → stylesheet/svg, `kindle:pos:fid:XXXX:off:YYYY` → the part.
    /// Paths are relative to `text/` and `styles/` (both one level below the book root).
    // ponytail: pos links land on the part's top, not the exact `off` anchor; add id anchors per fragment for precision.
    private static func rewrite(_ b: [UInt8], _ ctx: BuildContext, fidToPart: [Int], styleNames: [Int: String]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        while let k = b.find("kindle:", from: i) {
            out += b[i..<k]
            i = k
            var repl: String?
            var end = k
            if b.has("kindle:embed:", at: k), let (n, e) = base32(b, k + 13, 4) {
                end = e
                repl = ctx.imagePath(n).map { "../" + $0 }
            } else if b.has("kindle:flow:", at: k), let (n, e) = base32(b, k + 12, 4) {
                end = e
                repl = styleNames[n].map { "../" + $0 }
            } else if b.has("kindle:pos:fid:", at: k), let (n, e) = base32(b, k + 15, 4), b.has(":off:", at: e), let (_, e2) = base32(b, e + 5, 10) {
                end = e2
                repl = n < fidToPart.count ? String(format: "part%04d.html", fidToPart[n]) : nil
            }
            guard let repl else { out.append(b[k]); i = k + 1; continue }
            // Drop the `?mime=…` suffix.
            if end < b.count, b[end] == 0x3F { while end < b.count, ![0x22, 0x27, 0x29, 0x3C, 0x3E, 0x20, 0x0A].contains(b[end]) { end += 1 } }
            out += Array(repl.utf8)
            i = end
        }
        out += b[i...]
        return out
    }

    /// Fixed-width base32 (0-9, A-V) at `p`.
    private static func base32(_ b: [UInt8], _ p: Int, _ width: Int) -> (Int, Int)? {
        guard p + width <= b.count else { return nil }
        var v = 0
        for c in b[p..<p + width] {
            let d: Int
            switch c {
            case 0x30...0x39: d = Int(c) - 0x30
            case 0x41...0x56: d = Int(c) - 0x41 + 10
            case 0x61...0x76: d = Int(c) - 0x61 + 10
            default: return nil
            }
            v = v << 5 | d
        }
        return (v, p + width)
    }
}
