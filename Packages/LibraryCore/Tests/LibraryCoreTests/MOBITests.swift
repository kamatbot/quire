// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import LibraryCore

/// Fixtures are one EPUB converted by calibre three ways (see Resources/): old MOBI6, KF8 (azw3), joint MOBI6+KF8.
struct MOBITests {
    struct Case: Sendable, CustomTestStringConvertible {
        let file: String
        let kf8: Bool
        var testDescription: String { file }
    }
    static let cases = [Case(file: "old.mobi", kf8: false), Case(file: "kf8.azw3", kf8: true), Case(file: "both.mobi", kf8: true)]

    static func url(_ name: String) -> URL {
        Bundle.module.resourceURL!.appending(path: "Resources/\(name)")
    }
    static func bytes(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }

    static func titles(_ toc: [BookManifest.TOCEntry]) -> [String] {
        toc.flatMap { [$0.title] + titles($0.children) }
    }
    static func shape(_ toc: [BookManifest.TOCEntry]) -> [[String]] {
        toc.map { [$0.title] + titles($0.children) }
    }

    static func decodable(_ d: Data) -> Bool {
        guard let s = CGImageSourceCreateWithData(d as CFData, nil) else { return false }
        return CGImageSourceCreateImageAtIndex(s, 0, nil) != nil
    }

    @Test(arguments: cases)
    func parses(_ c: Case) throws {
        let head = try Self.bytes(c.file).prefix(68)
        #expect(MOBIBook.isMOBI(Data(head)))

        let book = try MOBIBook(url: Self.url(c.file))
        #expect(book.hasKF8 == c.kf8)
        #expect(book.metadata.title == "Fixture Book")
        #expect(book.metadata.authors.map(\.name) == ["Ada Testwriter"])
        #expect(book.metadata.publisher == "Quire Press")
        #expect(book.metadata.language == "en")

        let cover = try #require(book.coverData())
        #expect(Self.decodable(cover))

        #expect(!book.manifest.spine.isEmpty)
        var allText = ""
        var refs: [(from: String, ref: String)] = []
        for item in book.manifest.spine {
            #expect(item.mediaType == "text/html")
            #expect(item.href.hasPrefix("text/part") && item.href.hasSuffix(".html"))
            let d = try book.data(forHref: item.href)
            #expect(Int64(d.count) == item.length)
            let html = String(decoding: d, as: UTF8.self)
            #expect(html.contains("<html") && html.contains("<body") && html.contains("</html>"))
            allText += html
            for m in html.matches(of: /(?:src|href)="([^"]+)"/) { refs.append((item.href, String(m.1))) }
        }
        #expect(allText.contains("Lanterns swayed above the harbour at midnight."))

        // Every resource a part points at resolves, relative to the part's own path.
        #expect(!refs.isEmpty)
        var sawImage = false
        for (from, ref) in refs where !ref.hasPrefix("http") {
            let base = URL(string: "quire://book/\(from)")!
            let path = String(URL(string: ref, relativeTo: base)!.path.dropFirst())
            _ = try book.data(forHref: path)
            sawImage = sawImage || path.hasPrefix("images/")
        }
        #expect(sawImage)

        // TOC: same titles and nesting as the EPUB's, every href readable.
        let epub = try EPUB(url: Self.url("fixture.epub"))
        #expect(Self.titles(book.manifest.toc) == Self.titles(epub.manifest.toc))
        // MOBI6's NCX carries no parent links (calibre writes it flat); KF8's does.
        if c.kf8 { #expect(Self.shape(book.manifest.toc) == Self.shape(epub.manifest.toc)) }
        func check(_ es: [BookManifest.TOCEntry]) throws {
            for e in es {
                let path = String(e.href.split(separator: "#").first ?? "")
                #expect(book.manifest.spine.contains { $0.href == path })
                _ = try book.data(forHref: e.href)
                try check(e.children)
            }
        }
        try check(book.manifest.toc)
        #expect(throws: EPUBError.missingResource("images/99999.jpg")) { try book.data(forHref: "images/99999.jpg") }
    }

    @Test func kf8Styles() throws {
        let book = try MOBIBook(url: Self.url("kf8.azw3"))
        let css = try book.data(forHref: "styles/flow0001.css")
        #expect(String(decoding: css, as: UTF8.self).contains("display"))
    }

    @Test func drmThrows() throws {
        for name in ["old.mobi", "kf8.azw3", "both.mobi"] {
            var d = try Self.bytes(name)
            let rec0 = Int(d[78]) << 24 | Int(d[79]) << 16 | Int(d[80]) << 8 | Int(d[81])
            d[rec0 + 13] = 2  // PalmDOC header encryption field
            #expect(throws: MOBIError.drm) { try MOBIBook(data: d) }
        }
    }

    @Test func notMOBI() {
        #expect(throws: MOBIError.notMOBI) { try MOBIBook(data: Data("hello".utf8)) }
        #expect(!MOBIBook.isMOBI(Data(count: 100)))
    }

    @Test func truncatedAndGarbageThrow() throws {
        for name in ["old.mobi", "kf8.azw3", "both.mobi"] {
            let d = try Self.bytes(name)
            for n in [0, 10, 67, 68, 77, 100, 300, d.count / 2] {
                #expect(throws: (any Error).self, "\(name) truncated to \(n)") { try MOBIBook(data: d.prefix(n)) }
            }
        }
        // Valid magic, random body.
        var g = Data(count: 4000)
        g.replaceSubrange(60..<68, with: Data("BOOKMOBI".utf8))
        var x: UInt64 = 12345
        for i in 68..<g.count { x = x &* 6364136223846793005 &+ 1442695040888963407; g[i] = UInt8(truncatingIfNeeded: x >> 33) }
        #expect(throws: (any Error).self) { try MOBIBook(data: g) }
    }

    /// Flip bytes all over the fixtures: any outcome but a crash or hang is fine.
    @Test func corruptionNeverCrashes() throws {
        var x: UInt64 = 99
        func next() -> Int { x = x &* 6364136223846793005 &+ 1442695040888963407; return Int(x >> 33) }
        for name in ["old.mobi", "kf8.azw3", "both.mobi"] {
            let orig = try Self.bytes(name)
            for _ in 0..<150 {
                var d = orig
                for _ in 0..<(1 + next() % 8) { d[next() % d.count] = UInt8(truncatingIfNeeded: next()) }
                if let b = try? MOBIBook(data: d) {
                    for s in b.manifest.spine { _ = try? b.data(forHref: s.href) }
                }
            }
        }
    }

    @Test func palmDocDecompress() throws {
        // "abc", a 5-byte match at distance 3, space+'t' (0xF4), a 2-byte literal run, a lone literal.
        let packed: [UInt8] = [0x61, 0x62, 0x63, 0x80, 0x1A, 0xF4, 0x02, 0x68, 0x69, 0x21]
        #expect(String(decoding: try PalmDoc.decompress(packed), as: UTF8.self) == "abcabcab thi!")
        #expect(throws: MOBIError.self) { try PalmDoc.decompress([0x80, 0x08]) }       // distance past start
        #expect(throws: MOBIError.self) { try PalmDoc.decompress([0x05, 0x61]) }       // literal run truncated
        #expect(throws: MOBIError.self) { try PalmDoc.decompress([0x61, 0x80, 0x0B], limit: 3) }  // output cap
    }

    @Test func trailingEntries() throws {
        // text "hi", multibyte byte (low bits 0 → 1 byte), then a TBS entry [0x01, 0x82] (size 2, high bit marks the size byte).
        let r: [UInt8] = [0x68, 0x69, 0x00, 0x01, 0x82]
        #expect(try PalmDoc.textEnd(r, flags: 0b11) == 2)
        #expect(try PalmDoc.textEnd(r, flags: 0) == 5)
        #expect(throws: MOBIError.self) { try PalmDoc.textEnd([0x01, 0xFF], flags: 0b10) }  // size larger than record
    }

    /// Import end to end: stored format follows the KF8 flag, metadata, manifest and book text come through.
    @Test(arguments: cases) func importsThroughLibrary(_ c: Case) async throws {
        let library = try Library(root: Fixtures.tempDir().appending(path: "Lib"))
        guard case .imported(let id) = await library.importFiles([Self.url(c.file)])[0] else { Issue.record("not imported"); return }
        let book = try #require(try await library.books(BookQuery()).first { $0.id == id })
        #expect(book.format == (c.kf8 ? .azw3 : .mobi))
        #expect(try await library.metadata(of: id)?.title == "Fixture Book")
        let spine = try #require(try await library.manifest(of: id)?.spine)
        #expect(!spine.isEmpty)
        let text = try await library.chapterTexts(of: id).joined(separator: " ")
        #expect(text.count > 100)
    }
}
