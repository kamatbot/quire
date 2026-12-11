// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

/// MOBI6: one HTML blob split at `<mbp:pagebreak/>`, links by byte offset (`filepos`), images by `recindex`.
enum MOBI6 {
    static func build(_ ctx: BuildContext, header h: Header, title: String) throws -> Built {
        let t = try PalmDoc.text(ctx.db, base: 0, h)
        let bodyStart = t.find("<body", ci: true).flatMap { s in t.find(">", from: s).map { $0 + 1 } } ?? 0
        var bodyEnd = t.count
        var s = bodyStart
        while let r = t.find("</body>", from: s, ci: true) { bodyEnd = r; s = r + 1 }

        // Parts: body text split at page breaks; empty ones dropped.
        var ranges: [Range<Int>] = []
        s = bodyStart
        while let pb = t.find("<mbp:pagebreak", from: s, to: bodyEnd, ci: true) {
            ranges.append(s..<pb)
            var e = (t.find(">", from: pb, to: bodyEnd) ?? bodyEnd - 1) + 1
            if t.has("</mbp:pagebreak>", at: e, ci: true) { e += 16 }
            s = min(e, bodyEnd)
        }
        ranges.append(s..<bodyEnd)
        ranges = ranges.filter { r in t[r].contains { !isSpace($0) } }
        guard !ranges.isEmpty else { throw MOBIError.corrupt("book has no text") }

        // Part containing a text offset (offsets in page-break gaps go to the next part) and the offset clamped into it.
        func locate(_ pos: Int) -> (part: Int, eff: Int) {
            var lo = 0, hi = ranges.count - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if ranges[mid].upperBound > pos { hi = mid } else { lo = mid + 1 }
            }
            return (lo, min(max(pos, ranges[lo].lowerBound), ranges[lo].upperBound))
        }
        func partPath(_ i: Int) -> String { String(format: "text/part%04d.html", i) }

        // Link targets: every `<a filepos=N>` plus NCX entries, each becomes an `fpN` anchor.
        let ncx = h.ncx.flatMap { try? MOBIIndex.read(ctx.db, at: $0) }
        var targets = Set<Int>()
        var i = bodyStart
        while let f = t.find("filepos=", from: i, to: bodyEnd, ci: true) {
            if f > 0, isSpace(t[f - 1]), let (v, _) = number(t, f + 8) { targets.insert(v) }
            i = f + 8
        }
        for e in ncx?.entries ?? [] { if let p = e.tags[1]?.first { targets.insert(p) } }
        var anchors = [[(eff: Int, pos: Int)]](repeating: [], count: ranges.count)
        for pos in targets.sorted() {
            let l = locate(pos)
            anchors[l.part].append((l.eff, pos))
        }
        for k in anchors.indices { anchors[k].sort { $0.eff < $1.eff } }

        var built = Built()
        var htmlBodies: [[UInt8]] = []
        for (k, r) in ranges.enumerated() {
            let body = render(t, r, anchors[k], ctx, locate: { locate($0).part }, partPath: partPath)
            htmlBodies.append(body)
            let text = decode(body, h.encoding)
            let doc = "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>\(escape(title))</title></head><body>\(text)</body></html>"
            built.parts.append((partPath(k), Data(doc.utf8)))
        }

        // TOC: NCX index if present, else the guide's toc page links, else one entry per part.
        func href(_ pos: Int) -> String { partPath(locate(pos).part) + "#fp\(pos)" }
        if let ncx, !ncx.entries.isEmpty {
            built.toc = nestTOC(ncx.entries.map { e in
                guard let pos = e.tags[1]?.first, let l = e.tags[3]?.first.flatMap(ncx.label(at:)), !l.isEmpty else { return nil }
                return (l, href(pos), e.tags[21]?.first)
            })
        }
        if built.toc.isEmpty, let g = t.find("type=\"toc\"", to: bodyStart, ci: true) ?? t.find("type=toc", to: bodyStart, ci: true),
           let f = t.find("filepos=", from: g, to: bodyStart, ci: true), let (tocPos, _) = number(t, f + 8) {
            let page = ranges[locate(tocPos).part]
            var rows: [(title: String, href: String, parent: Int?)?] = []
            var p = max(tocPos, page.lowerBound)
            while let a = t.find("<a ", from: p, to: page.upperBound, ci: true), let gt = t.find(">", from: a, to: page.upperBound) {
                let end = t.find("</a>", from: gt, to: page.upperBound, ci: true) ?? page.upperBound
                if let fp = t.find("filepos=", from: a, to: gt, ci: true), let (v, _) = number(t, fp + 8) {
                    let label = plainText(t[gt + 1..<end])
                    if !label.isEmpty { rows.append((label, href(v), nil)) }
                }
                p = end
            }
            built.toc = nestTOC(rows)
        }
        if built.toc.isEmpty {
            built.toc = htmlBodies.enumerated().map { .init(title: partTitle($1, $0 + 1), href: partPath($0), children: []) }
        }
        return built
    }

    /// Digits (optionally quoted) at `p`; returns the value and the index after it.
    private static func number(_ t: [UInt8], _ p: Int) -> (Int, Int)? {
        var q = p
        if q < t.count, t[q] == 0x22 || t[q] == 0x27 { q += 1 }
        var v = 0, n = 0
        while q < t.count, t[q] >= 0x30, t[q] <= 0x39, n < 12 { v = v * 10 + Int(t[q] - 0x30); q += 1; n += 1 }
        guard n > 0 else { return nil }
        if q < t.count, t[q] == 0x22 || t[q] == 0x27 { q += 1 }
        return (v, q)
    }

    private static func render(_ t: [UInt8], _ r: Range<Int>, _ anchors: [(eff: Int, pos: Int)], _ ctx: BuildContext,
                               locate: (Int) -> Int, partPath: (Int) -> String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(r.count + 256)
        var a = 0, i = r.lowerBound
        func anchorsUpTo(_ p: Int) {
            while a < anchors.count, anchors[a].eff <= p { out += Array("<a id=\"fp\(anchors[a].pos)\"></a>".utf8); a += 1 }
        }
        while i < r.upperBound {
            anchorsUpTo(i)
            if t[i] == 0x3C {
                let j = t.find(">", from: i, to: r.upperBound).map { $0 + 1 } ?? r.upperBound
                out += rewrite(Array(t[i..<j]), ctx, locate: locate, partPath: partPath)
                i = j
            } else {
                var j = i
                let stop = a < anchors.count ? min(anchors[a].eff, r.upperBound) : r.upperBound
                while j < stop, t[j] != 0x3C { j += 1 }
                out += t[i..<j]
                i = j
            }
        }
        anchorsUpTo(Int.max)
        return out
    }

    /// `<img recindex=N>` → `src`, `<a filepos=N>` → `href`.
    private static func rewrite(_ tag: [UInt8], _ ctx: BuildContext, locate: (Int) -> Int, partPath: (Int) -> String) -> [UInt8] {
        let attr: String, isImg: Bool
        if tag.has("<img", at: 0, ci: true) { attr = "recindex="; isImg = true }
        else if tag.has("<a", at: 0, ci: true), tag.count > 2, isSpace(tag[2]) { attr = "filepos="; isImg = false }
        else { return tag }
        var from = 0
        while let f = tag.find(attr, from: from, ci: true) {
            from = f + attr.count
            guard f > 0, isSpace(tag[f - 1]), let (v, end) = number(tag, f + attr.count) else { continue }
            let repl: String
            if isImg { repl = ctx.imagePath(v).map { "src=\"../\($0)\"" } ?? "" }
            else { repl = "href=\"\(partPath(locate(v)).dropFirst(5))#fp\(v)\"" }
            return Array(tag[0..<f]) + Array(repl.utf8) + Array(tag[end...])
        }
        return tag
    }

    private static func decode(_ b: [UInt8], _ encoding: Int) -> String {
        if encoding == 65001 { return String(decoding: b, as: UTF8.self) }
        return String(data: Data(b), encoding: .windowsCP1252) ?? String(data: Data(b), encoding: .isoLatin1) ?? ""
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
