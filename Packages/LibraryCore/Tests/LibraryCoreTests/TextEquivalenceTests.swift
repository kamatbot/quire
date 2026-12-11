// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import LibraryCore

/// The single-scan `plainText` and the parallel `BookSearch` must give exactly what the regex / serial versions did.
/// Those versions live here as the reference.
struct TextEquivalenceTests {
    static func referenceMetaPlainText(_ html: String) -> String {
        var s = html.replacing(/<br\s*\/?>|<\/p>/.ignoresCase(), with: "\n")
        s = s.replacing(/<[^>]+>/, with: "")
        s = s.replacing(/&#(x?)([0-9a-fA-F]+);/) { m in
            UInt32(m.output.2, radix: m.output.1.isEmpty ? 10 : 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? ""
        }
        for (e, c) in [("&quot;", "\""), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: e, with: c)
        }
        s = s.replacingOccurrences(of: "\u{a0}", with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func referencePlainText(xhtml: Data) -> String {
        var s = String(decoding: xhtml, as: UTF8.self)
        s = s.replacing(/<(head|script|style)\b.*?<\/\1\s*>/.ignoresCase().dotMatchesNewlines(), with: "")
        s = s.replacing(/<\/(div|h[1-6]|li|blockquote|section|tr)\s*>/.ignoresCase(), with: "</p>")
        return referenceMetaPlainText(s)
    }

    static func referenceSearch(_ query: String, in chapters: [String], limit: Int) -> [BookSearch.Hit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2, limit > 0 else { return [] }
        var hits: [BookSearch.Hit] = []
        for (spineIndex, text) in chapters.enumerated() {
            var occurrence = 0
            var cursor = text.startIndex
            while cursor < text.endIndex,
                  let range = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: cursor..<text.endIndex) {
                guard !range.isEmpty else { break }
                hits.append(BookSearch.Hit(spineIndex: spineIndex, occurrence: occurrence, snippet: String(text[range]), matchRange: range))
                if hits.count >= limit { return hits }
                occurrence += 1
                cursor = range.upperBound
            }
        }
        return hits
    }

    static let xhtml: [String] = [
        // typical chapter: head with title+style, entities, nested blocks, inline markup
        """
        <?xml version="1.0" encoding="utf-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="en"><head><title>Chapter 1 &amp; more</title>
        <link rel="stylesheet" href="../style.css"/><style type="text/css">p { margin: 0 } /* > */</style></head>
        <body><section epub:type="chapter"><h1 class="t">Ch&#x2019;1 &#8212; Start</h1>
        <div class="x"><p>Tom &amp; Jerry<br/>ran &lt;fast&gt;.<br />Then&nbsp;stopped.<br class="x"/>Now.</p>
        <blockquote><p>&quot;Quoted&quot; &#38;lt; &amp;amp; &amp;#65; &#x41;&#66;</p></blockquote></div>
        <ul><li>one</li><li>two </li ></ul><table><tr><td>cell</td></tr></table>
        <script type="text/javascript">if (a < b && c > d) { x("</p>") }</script><p>After script</p></section></body></html>
        """,
        // upper case tags, odd spacing, comments, unclosed head/style, tag-like names
        "<HTML><HEAD><TITLE>x</TITLE></HEAD><BODY><P>Upper<BR>case</P><DIV >div</DIV ><H2>H</H2><header>keep</header><p>a<!-- c > d -->b</p></BODY></HTML>",
        "<p>unclosed <style>never closed</p><p>next</p><script>one</script> two <script>unclosed",
        "<p>Stray < sign and a > sign, and <b>bold</b></p><p>1 < 2</p>",
        "<p>x<></p><p><</p>text <br> <br/ > <br  /> <br\n/> end",
        // entities that are not entities
        "<p>&#xZZ; &#; &#x; &#12a; &#99999999999; &#xD800; &#0; &#65 &amp &Amp; &amp;amp; &#38;amp; &#x26;lt;</p>",
        // non-Latin text, combining marks, emoji, no-break spaces, ligatures
        "<p>日本語のテキスト、<ruby>漢<rt>かん</rt></ruby>字。\u{a0}Привет, мир! مرحبا بالعالم e\u{301}cole café ﬁn 😀 &#x1F600;</p>",
        "\n\n  <p>  padded  </p>  \n\t",
        "plain text with no markup at all & some < odd > bits",
        "",
        "<p>bad utf8 \u{fffd} </p>",
        // whitespace inside nested blocks
        "<div><div><p>a</p>\n<p>b</p></div>\n\n<h3>c</h3>\n</div>",
    ]

    @Test func plainTextMatchesTheRegexVersion() {
        for (n, x) in Self.xhtml.enumerated() {
            let data = Data(x.utf8)
            #expect(EPUB.plainText(xhtml: data) == Self.referencePlainText(xhtml: data), "xhtml #\(n)")
            #expect(MetadataLookup.plainText(x) == Self.referenceMetaPlainText(x), "description #\(n)")
        }
        var bad = Data("<p>a".utf8); bad.append(contentsOf: [0xE2, 0x82]); bad.append(contentsOf: Array("</p><p>b</p>".utf8))
        #expect(EPUB.plainText(xhtml: bad) == Self.referencePlainText(xhtml: bad))
    }

    @Test func plainTextMatchesOnAGeneratedBook() {
        var rng = SystemRandomNumberGenerator()
        let pieces = ["<p>", "</p>", "<div>", "</DIV>", "<br/>", "<em>", "</em>", "word ", "Ünï ", "&amp;", "&#8217;", "&nbsp;", "\n", " ",
                      "<script>x</script>", "<style>p{}</style>", "<h2>", "</h2 >", "&lt;", "日本 ", "<!-- c -->", "<a href=\"x\">", "</a>"]
        for _ in 0..<300 {
            let text = (0..<Int.random(in: 1...60, using: &rng)).map { _ in pieces.randomElement(using: &rng)! }.joined()
            let data = Data(text.utf8)
            #expect(EPUB.plainText(xhtml: data) == Self.referencePlainText(xhtml: data), "\(text)")
        }
    }

    @Test func searchMatchesTheSerialVersion() {
        let words = ["café", "Cafe", "CAFÉ", "naïve", "lighthouse", "Lighthouse", "harbor", "日本語", "e\u{301}cole", "École", "plain"]
        let chapters = (0..<60).map { c in (0..<40).map { w in words[(c * 7 + w * 3) % words.count] + (w % 5 == 0 ? ".\n" : " ") }.joined() }
        for q in ["cafe", "CAFÉ", "lighthouse", "ecole", "日本", "nomatch", "  harbor ", "a", "ai", "plain.\nca"] {
            for limit in [1, 7, 500] {
                let got = BookSearch.search(q, in: chapters, limit: limit)
                let want = Self.referenceSearch(q, in: chapters, limit: limit)
                #expect(got.map(\.id) == want.map(\.id), "\(q) limit \(limit)")
            }
        }
        #expect(!BookSearch.search("cafe", in: chapters).isEmpty)
    }
}
