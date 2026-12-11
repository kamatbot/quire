// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

extension EPUB {
    /// Readable text of one XHTML chapter: no head/script/style, block ends as line breaks, entities decoded.
    public static func plainText(xhtml: Data) -> String {
        plainText(utf8: Array(String(decoding: xhtml, as: UTF8.self).utf8), epub: true)
    }

    /// One scan instead of a dozen regex/replace passes (those were 99% of opening Search or the companion on a
    /// long book). `epub` also drops head/script/style and ends `div`, `h1`–`h6`, `li`, `blockquote`, `section`, `tr`
    /// like `</p>`; without it (book descriptions) only `<br>` and `</p>` break lines. Tags go, then numeric
    /// entities, then the five named ones, in that order, as the regex version did.
    // ponytail: ASCII tag names and whitespace only; a `<` with no `>` after it stays text.
    static func plainText(utf8 s: [UInt8], epub: Bool) -> String {
        var out = [UInt8]()
        out.reserveCapacity(s.count)
        s.withUnsafeBufferPointer { s in
            let n = s.count
            var i = 0
            while i < n {
                let b = s[i]
                guard b == 0x3C else { out.append(b); i += 1; continue }
                if let (len, newline) = special(s, i, epub) {
                    if newline { out.append(0x0A) }
                    i += len
                    continue
                }
                // Any other tag, `<[^>]+>`: runs to the next `>`, skipping over specials (they ended up as "\n" or
                // nothing before the generic strip in the regex version, so their `>` is not this tag's).
                var k = i + 1
                while k < n, s[k] != 0x3E {
                    if s[k] == 0x3C, let (len, _) = special(s, k, epub) { k += len } else { k += 1 }
                }
                if k < n, k > i + 1 { i = k + 1 } else { out.append(b); i += 1 }
            }
        }
        out = decodeNamed(decodeNumeric(out))
        return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// At a `<`: a removed head/script/style element (length, no output) or a line break (length, "\n"); else nil.
    private static func special(_ s: UnsafeBufferPointer<UInt8>, _ i: Int, _ epub: Bool) -> (Int, Bool)? {
        let n = s.count
        func lower(_ j: Int) -> UInt8 { j < n ? s[j] | 0x20 : 0 }
        func word(_ j: Int) -> Bool { j < n && (s[j] == 0x5F || s[j] >= 0x80 || (s[j] | 0x20 >= 0x61 && s[j] | 0x20 <= 0x7A) || (s[j] >= 0x30 && s[j] <= 0x39)) }
        func name(_ j: Int, _ w: StaticString) -> Bool {
            for (k, c) in UnsafeBufferPointer(start: w.utf8Start, count: w.utf8CodeUnitCount).enumerated() where lower(j + k) != c { return false }
            return true
        }
        func spaces(_ j: Int) -> Int { var j = j; while j < n, s[j] == 0x20 || (s[j] >= 9 && s[j] <= 13) { j += 1 }; return j }

        if epub, i + 1 < n, s[i + 1] != 0x2F {
            for w: StaticString in ["head", "script", "style"] where name(i + 1, w) && !word(i + 1 + w.utf8CodeUnitCount) {
                // The element runs to the first `</name\s*>`; with no closer it is just an ordinary tag.
                var j = i + 1 + w.utf8CodeUnitCount
                while j + 1 < n {
                    if s[j] == 0x3C, s[j + 1] == 0x2F, name(j + 2, w) {
                        let e = spaces(j + 2 + w.utf8CodeUnitCount)
                        if e < n, s[e] == 0x3E { return (e + 1 - i, false) }
                    }
                    j += 1
                }
            }
        }
        if name(i + 1, "br") { // <br>, <br/>, <br />
            var j = spaces(i + 3)
            if j < n, s[j] == 0x2F { j += 1 }
            if j < n, s[j] == 0x3E { return (j + 1 - i, true) }
        }
        guard i + 1 < n, s[i + 1] == 0x2F else { return nil }
        if lower(i + 2) == 0x70, i + 3 < n, s[i + 3] == 0x3E { return (4, true) } // </p>
        guard epub else { return nil }
        for w: StaticString in ["div", "li", "blockquote", "section", "tr", "h1", "h2", "h3", "h4", "h5", "h6"] where name(i + 2, w) {
            let j = spaces(i + 2 + w.utf8CodeUnitCount)
            if j < n, s[j] == 0x3E { return (j + 1 - i, true) }
        }
        return nil
    }

    /// `&#38;` and `&#x26;` to the character; a number that is no character vanishes, as before.
    private static func decodeNumeric(_ s: [UInt8]) -> [UInt8] {
        guard s.contains(0x26) else { return s }
        func hex(_ b: UInt8) -> Bool { (b >= 0x30 && b <= 0x39) || (b | 0x20 >= 0x61 && b | 0x20 <= 0x66) }
        var out = [UInt8]()
        out.reserveCapacity(s.count)
        var i = 0
        while i < s.count {
            if s[i] == 0x26, i + 2 < s.count, s[i + 1] == 0x23 {
                let isHex = s[i + 2] == 0x78
                let start = i + (isHex ? 3 : 2)
                var k = start
                while k < s.count, hex(s[k]) { k += 1 }
                if k > start, k < s.count, s[k] == 0x3B {
                    let digits = String(decoding: s[start..<k], as: UTF8.self)
                    if let v = UInt32(digits, radix: isHex ? 16 : 10), let u = Unicode.Scalar(v) { UTF8.encode(u) { out.append($0) } }
                    i = k + 1
                    continue
                }
            }
            out.append(s[i])
            i += 1
        }
        return out
    }

    /// `&quot; &lt; &gt; &nbsp; &amp;` and a literal no-break space to their plain characters. One pass is the same
    /// as five because none of the replacements contains an `&` except `&amp;`, which came last.
    private static func decodeNamed(_ s: [UInt8]) -> [UInt8] {
        guard s.contains(where: { $0 == 0x26 || $0 == 0xC2 }) else { return s }
        let names: [(StaticString, UInt8)] = [("&quot;", 0x22), ("&lt;", 0x3C), ("&gt;", 0x3E), ("&nbsp;", 0x20), ("&amp;", 0x26)]
        var out = [UInt8]()
        out.reserveCapacity(s.count)
        var i = 0
        scan: while i < s.count {
            if s[i] == 0x26 {
                for (w, c) in names where i + w.utf8CodeUnitCount <= s.count
                    && s[i..<i + w.utf8CodeUnitCount].elementsEqual(UnsafeBufferPointer(start: w.utf8Start, count: w.utf8CodeUnitCount)) {
                    out.append(c)
                    i += w.utf8CodeUnitCount
                    continue scan
                }
            } else if s[i] == 0xC2, i + 1 < s.count, s[i + 1] == 0xA0 {
                out.append(0x20)
                i += 2
                continue
            }
            out.append(s[i])
            i += 1
        }
        return out
    }
}

extension Library {
    /// Plain text of every spine item, index-aligned with the book's manifest spine. Opens the book file, so call it
    /// off the main actor. Empty if the book is not an EPUB on this device or has no stored manifest.
    // ponytail: whole book in memory (a long novel is ~1–2 MB of text); stream per chapter if huge books matter.
    public func chapterTexts(of bookId: String) async throws -> [String] {
        guard let url = try await fileURL(of: bookId), ["epub", "mobi", "azw3", "cbz"].contains(url.pathExtension),
              FileManager.default.fileExists(atPath: url.path) else { return [] }
        // The stored manifest has the spine (the reader needs it too), so only the zip is opened: no OPF/TOC re-parse.
        guard let spine = try await manifest(of: bookId)?.spine else { return [] }
        if url.pathExtension == "cbz" { return spine.map { _ in "" } } // pages are images
        // The zip is read in order (it is not thread-safe); stripping the markup is the slow part and fans out.
        let raw: [Data?]
        if url.pathExtension == "epub" {
            let zip = try EPUBArchive(url: url)
            raw = spine.map { try? zip.data(forHref: $0.href) }
        } else {
            let book = try MOBIBook(url: url)
            raw = spine.map { try? book.data(forHref: $0.href) }
        }
        let slices = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let size = (raw.count + slices - 1) / slices
        return await withTaskGroup(of: (Int, [String]).self) { group in
            for start in stride(from: 0, to: raw.count, by: max(size, 1)) {
                group.addTask { (start, raw[start..<min(start + size, raw.count)].map { $0.map(EPUB.plainText(xhtml:)) ?? "" }) }
            }
            var parts: [(Int, [String])] = []
            for await part in group { parts.append(part) }
            return parts.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
    }
}
