// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import ImageIO
import Synchronization
import Testing
import ZIPFoundation
@testable import LibraryCore

// Serialized: the timing tests must not share the CPU with the bulk-import test.
@Suite(.serialized) struct LibraryCoreTests {

    // MARK: 1. EPUB parsing

    @Test func parsesEPUB3() throws {
        let url = Fixtures.tempDir().appending(path: "b.epub")
        let cover = Fixtures.png()
        try Fixtures.zip(Fixtures.epub3(cover: cover), to: url)
        let epub = try EPUB(url: url)
        let m = epub.metadata
        #expect(m.title == "The Left Hand of Darkness")
        #expect(m.authors == [Person(name: "Ursula K. Le Guin", sortName: "Le Guin, Ursula K.")]) // editor excluded
        #expect(m.language == "en")
        #expect(m.publisher == "Ace")
        #expect(m.isbn == "9780441478125")
        #expect(m.tags == ["Science Fiction", "Classics"])
        #expect(m.series == "Hainish Cycle")
        #expect(m.seriesIndex == 4)
        #expect(epub.manifest.spine.map(\.href) == ["OEBPS/Text/ch 1.xhtml", "OEBPS/Text/ch2.xhtml"])
        #expect(epub.manifest.spine[0].length == Int64(Fixtures.xhtml("<p>One</p>").count))
        #expect(epub.manifest.toc == [
            .init(title: "Chapter One", href: "OEBPS/Text/ch 1.xhtml",
                  children: [.init(title: "Section", href: "OEBPS/Text/ch2.xhtml#s1", children: [])]),
            .init(title: "Chapter Two", href: "OEBPS/Text/ch2.xhtml", children: []),
        ])
        #expect(epub.manifest.coverHref == "OEBPS/images/front.png")
        #expect(try epub.coverData() == cover)
        #expect(try epub.data(forHref: "OEBPS/Text/ch2.xhtml#s1") == Fixtures.xhtml("<p id=\"s1\">Two two</p>"))
    }

    @Test func parsesEPUB2() throws {
        let url = Fixtures.tempDir().appending(path: "b.epub")
        let entries = Fixtures.epub2()
        try Fixtures.zip(entries, to: url)
        let epub = try EPUB(url: url)
        let m = epub.metadata
        #expect(m.title == "The Two Towers")
        #expect(m.authors == [Person(name: "J. R. R. Tolkien", sortName: "Tolkien, J. R. R.")])
        #expect(m.language == "en-GB")
        #expect(m.isbn == "0261102362")
        #expect(m.tags == ["Fantasy"])
        #expect(m.series == "The Lord of the Rings")
        #expect(m.seriesIndex == 2)
        #expect(epub.manifest.spine.map(\.href) == ["OPS/c.html", "OPS/a.html", "OPS/b.html"])
        #expect(epub.manifest.toc == [
            .init(title: "Book Three", href: "OPS/c.html",
                  children: [.init(title: "Departure", href: "OPS/a.html#x", children: [])]),
            .init(title: "Book Four", href: "OPS/b.html", children: []),
        ])
        #expect(epub.manifest.coverHref == "OPS/img/cv.png")
        #expect(try epub.coverData() == entries.first { $0.0 == "OPS/img/cv.png" }!.1)
    }

    /// A book with thousands of files must not cost a directory scan per chapter (a real 1,381-file EPUB took minutes).
    @Test func parsesManyChapterEPUBQuickly() throws {
        let n = 3000
        let ids = (0..<n).map { "c\($0)" }
        let opf = """
            <?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Long</dc:title></metadata>
            <manifest>\(ids.map { "<item id=\"\($0)\" href=\"\($0).xhtml\" media-type=\"application/xhtml+xml\"/>" }.joined())</manifest>
            <spine>\(ids.map { "<itemref idref=\"\($0)\"/>" }.joined())</spine></package>
            """
        let container = #"<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="book.opf"/></rootfiles></container>"#
        let url = Fixtures.tempDir().appending(path: "long.epub")
        try Fixtures.zip([("mimetype", Data("application/epub+zip".utf8)), ("META-INF/container.xml", Data(container.utf8)),
                          ("book.opf", Data(opf.utf8))] + ids.map { ("\($0).xhtml", Data("<html><body><p>x</p></body></html>".utf8)) }, to: url)
        let start = ContinuousClock.now
        let epub = try EPUB(url: url)
        let took = ContinuousClock.now - start
        #expect(epub.manifest.spine.count == n)
        #expect(epub.manifest.spine.allSatisfy { $0.length > 0 })
        #expect(took < .seconds(2), "parsed \(n) chapters in \(took)")
    }

    @Test func rejectsHostileOrBrokenEPUBs() throws {
        let dir = Fixtures.tempDir()

        let traversal = dir.appending(path: "traversal.epub")
        try Fixtures.zip(Fixtures.epub3() + [("../evil.txt", Data("x".utf8))], to: traversal)
        #expect(throws: EPUBError.unsafePath("../evil.txt")) { try EPUB(url: traversal) }

        let good = dir.appending(path: "good.epub")
        try Fixtures.zip(Fixtures.epub3(), to: good)
        let bytes = try Data(contentsOf: good)
        let truncated = dir.appending(path: "truncated.epub")
        try bytes.prefix(bytes.count / 2).write(to: truncated)
        #expect(throws: EPUBError.corruptZip) { try EPUB(url: truncated) }

        let noSpine = dir.appending(path: "nospine.epub")
        let entries = Fixtures.epub3().map { e -> (String, Data) in
            guard e.0.hasSuffix(".opf") else { return e }
            let opf = String(decoding: e.1, as: UTF8.self)
                .replacingOccurrences(of: #"<spine>.*</spine>"#, with: "", options: .regularExpression)
            return (e.0, Data(opf.utf8))
        }
        try Fixtures.zip(entries, to: noSpine)
        #expect(throws: EPUBError.missingSpine) { try EPUB(url: noSpine) }

        let garbage = dir.appending(path: "garbage.epub")
        try Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: garbage)
        #expect(throws: EPUBError.corruptZip) { try EPUB(url: garbage) }

        let badXML = dir.appending(path: "badxml.epub")
        try Fixtures.zip(Fixtures.epub3().map { $0.0.hasSuffix(".opf") ? ($0.0, Data("<package><metadata>".utf8)) : $0 }, to: badXML)
        #expect(throws: EPUBError.self) { try EPUB(url: badXML) }

        #expect(throws: EPUBError.unsafePath("../../x")) { try EPUB.resolve("../../x", base: "OEBPS/") }
    }

    /// The reader's opener: serves entry bytes without container/OPF (none here), same path checks as import.
    @Test func archiveServesEntriesAndRejectsTraversal() throws {
        let dir = Fixtures.tempDir()
        let plain = dir.appending(path: "plain.epub")
        try Fixtures.zip([("OEBPS/a.xhtml", Data("<p>hi</p>".utf8))], to: plain)
        let zip = try EPUBArchive(url: plain)
        #expect(try zip.data(forHref: "OEBPS/a.xhtml#frag") == Data("<p>hi</p>".utf8))
        #expect(throws: EPUBError.missingResource("OEBPS/b.xhtml")) { try zip.data(forHref: "OEBPS/b.xhtml") }

        let traversal = dir.appending(path: "traversal.epub")
        try Fixtures.zip([("OEBPS/a.xhtml", Data()), ("../evil.txt", Data("x".utf8))], to: traversal)
        #expect(throws: EPUBError.unsafePath("../evil.txt")) { try EPUBArchive(url: traversal) }
    }

    // MARK: 2. Import

    @Test func chapterTextIsReadableText() async throws {
        let html = Data("""
            <html><head><title>Nope</title><style>p{}</style></head><body><h1>Ch&#x2019;1</h1>
            <p>Tom &amp; Jerry<br/>ran.</p><div>End&nbsp;here</div><script>x()</script></body></html>
            """.utf8)
        #expect(EPUB.plainText(xhtml: html) == "Ch\u{2019}1\n\nTom & Jerry\nran.\nEnd here")
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        try Fixtures.zip(Fixtures.epub3(), to: dir.appending(path: "b.epub"))
        guard case .imported(let id) = await library.importFiles([dir.appending(path: "b.epub")]).first else { Issue.record("import"); return }
        #expect(try await library.chapterTexts(of: id) == ["One", "Two two"])
    }

    @Test func bookSearchFindsAcrossChaptersDiacriticsAndCap() {
        let longPrefix = "Earlier in the afternoon they walked down the boulevard past many shops toward "
        let longSuffix = " where the music played softly through the evening air until midnight came."
        let chapters = [
            longPrefix + "the Café on the corner" + longSuffix + " Later another cafe opened.",
            "Nothing relevant in this chapter.",
            "A third CAFÉ appeared\nwith a café sign.",
        ]

        // Short queries ignored.
        #expect(BookSearch.search("", in: chapters).isEmpty)
        #expect(BookSearch.search("c", in: chapters).isEmpty)
        #expect(BookSearch.search(" c ", in: chapters).isEmpty)

        // Matches across chapters, "cafe" finds "Café", nth counting per chapter, snippet contains exact match.
        let hits = BookSearch.search("cafe", in: chapters)
        #expect(hits.count == 4)
        #expect(hits.map(\.spineIndex) == [0, 0, 2, 2])
        #expect(hits.map(\.occurrence) == [0, 1, 0, 1])
        #expect(hits.map { String($0.snippet[$0.matchRange]) } == ["Café", "cafe", "CAFÉ", "café"])
        #expect(hits[0].snippet.hasPrefix("…"))
        #expect(hits[0].snippet.hasSuffix("…"))
        #expect(!hits[2].snippet.contains("\n"))

        // Results capped at 500.
        let many = [Array(repeating: "whale", count: 600).joined(separator: " ")]
        #expect(BookSearch.search("whale", in: many).count == BookSearch.limit)
    }

    @Test func importsEPUBAndPDF() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let epubURL = dir.appending(path: "book.epub")
        try Fixtures.zip(Fixtures.epub3(), to: epubURL)
        let pdfURL = dir.appending(path: "paper.pdf")
        Fixtures.pdf(to: pdfURL, title: "On Computable Numbers", author: "Alan Turing")
        let fakeEPUB = dir.appending(path: "actually-a-pdf.epub")
        Fixtures.pdf(to: fakeEPUB, title: "Disguised", author: "Nobody")

        let results = await library.importFiles([epubURL, pdfURL, fakeEPUB])
        guard case .imported(let epubId) = results[0], case .imported(let pdfId) = results[1],
              case .imported(let fakeId) = results[2] else { Issue.record("\(results)"); return }

        let all = try await library.books(BookQuery())
        #expect(all.count == 3)
        let byId = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        #expect(byId[epubId]?.format == .epub)
        #expect(byId[epubId]?.authors == "Ursula K. Le Guin")
        #expect(byId[pdfId]?.title == "On Computable Numbers")
        #expect(byId[pdfId]?.authors == "Alan Turing")
        #expect(byId[fakeId]?.format == .pdf) // detected by content
        #expect(try await library.fileURL(of: fakeId)?.pathExtension == "pdf")

        for id in [epubId, pdfId, fakeId] {
            let file = try #require(try await library.fileURL(of: id))
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(file.path.contains("/Books/"))
            let sha = try #require(byId[id]?.coverSHA)
            for size in [Library.CoverSize.grid, .detail] {
                let thumb = library.coverURL(sha: sha, size: size)
                let src = try #require(CGImageSourceCreateWithURL(thumb as CFURL, nil))
                let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
                let h = props[kCGImagePropertyPixelHeight] as! Int
                #expect(abs(h - (size == .grid ? 400 : 900)) <= 2 || (size == .detail && abs(h - 1200) <= 2),
                        "\(size) height \(h)") // detail never upscales past the 900px fixture
            }
        }
        #expect(try await library.manifest(of: epubId)?.spine.count == 2)
        #expect(try await library.metadata(of: epubId)?.series == "Hainish Cycle")

        let again = await library.importFiles([epubURL])
        #expect(again == [.duplicate(bookId: epubId)])
        let twiceInOneCall = await library.importFiles([pdfURL, pdfURL])
        #expect(twiceInOneCall == [.duplicate(bookId: pdfId), .duplicate(bookId: pdfId)])
        #expect(try await library.books(BookQuery()).count == 3)

        let junk = dir.appending(path: "notes.epub")
        try Data("hello".utf8).write(to: junk)
        guard case .failed = await library.importFiles([junk])[0] else { Issue.record("junk imported"); return }
    }

    /// A book synced from another device has its row but no file; opening that same file here must store it.
    @Test func importingACloudOnlyBooksFileStoresIt() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let src = dir.appending(path: "book.epub")
        try Fixtures.zip(Fixtures.epub3(), to: src)
        guard case .imported(let id) = await library.importFiles([src]).first else { Issue.record("import failed"); return }
        try FileManager.default.removeItem(at: try #require(try await library.fileURL(of: id)))
        try await library.pool.write { db in try db.execute(sql: "DELETE FROM bookManifest") } // synced rows have none
        #expect(try await library.isDownloaded(id) == false)

        #expect(await library.importFiles([src]) == [.duplicate(bookId: id)])
        #expect(try await library.isDownloaded(id))
        #expect(try await library.manifest(of: id)?.spine.isEmpty == false)
        #expect(try await library.books(BookQuery()).count == 1)
        // File present, manifest gone (stored by build 25): the reader's lookup rebuilds it.
        try await library.pool.write { db in try db.execute(sql: "DELETE FROM bookManifest") }
        #expect(try await library.manifest(of: id)?.spine.isEmpty == false)
    }

    @Test func protectedEPUBIsSkippedButObfuscatedFontsAreAllowed() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let locked = dir.appending(path: "locked.epub")
        let readable = dir.appending(path: "readable.epub")
        func book(_ algorithm: String) -> [(String, Data)] {
            let xml = "<encryption><EncryptionMethod Algorithm=\"\(algorithm)\"/></encryption>"
            return Fixtures.epub3() + [("META-INF/encryption.xml", Data(xml.utf8))]
        }
        try Fixtures.zip(book("http://www.w3.org/2001/04/xmlenc#aes128-cbc"), to: locked)
        try Fixtures.zip(book("http://www.idpf.org/2008/embedding"), to: readable)
        let results = await library.importFiles([locked, readable])
        #expect(results[0] == .failed(reason: ImportError.drm.description))
        guard case .imported = results[1] else { Issue.record("readable EPUB was skipped"); return }
    }

    @Test func incompleteCopiesAreRepairedWithoutLosingPosition() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let source = dir.appending(path: "source.epub")
        try Fixtures.zip(Fixtures.epub3(), to: source)
        guard case .imported(let id) = await library.importFiles([source]).first else { Issue.record("import failed"); return }
        try await library.setReadingState(id, locator: "chapter-4", progress: 0.4)
        let copy = try #require(try await library.fileURL(of: id))
        #expect(try await library.matchesFile(source, bookID: id))
        #expect(try await library.localBookIDs([id, "unknown", id]) == [id])
        try Data([1, 2]).write(to: copy)
        #expect(try await !library.matchesFile(copy, bookID: id))
        #expect(try await library.localBookIDs([id]).isEmpty)
        #expect(try await !library.isDownloaded(id))
        #expect(await library.importFiles([source]) == [.duplicate(bookId: id)])
        #expect(try await library.isDownloaded(id))
        #expect(try Data(contentsOf: copy) == Data(contentsOf: source))
        #expect(try await library.readingLocator(of: id) == "chapter-4")
        #expect(try await library.summary(id: id)?.progress == 0.4)
        try await library.deleteBook(id)
        #expect(try await library.localBookIDs([id]).isEmpty)
    }

    @Test func writesJPEGThumbnailsAndFindsLegacyHEIC() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let epubURL = dir.appending(path: "book.epub")
        try Fixtures.zip(Fixtures.epub3(), to: epubURL)
        let seen = Mutex<[Int]>([])
        let results = await library.importFiles([epubURL]) { i in seen.withLock { $0.append(i) } }
        guard case .imported(let id) = results[0] else { Issue.record("\(results)"); return }
        #expect(seen.withLock { $0 } == [0])

        let sha = try #require(try await library.books(BookQuery()).first { $0.id == id }?.coverSHA)
        let fm = FileManager.default
        for name in ["grid", "detail"] {
            let file = library.coverURL(sha: sha, size: name == "grid" ? .grid : .detail)
            #expect(file.lastPathComponent == "\(sha)-\(name).jpg")
            #expect(fm.fileExists(atPath: file.path))
            #expect(try Data(contentsOf: file).prefix(2) == Data([0xFF, 0xD8])) // JPEG magic
        }

        // coverURL stays pure .jpg path construction (zero filesystem stat calls); existingCoverURL resolves legacy .heic.
        let old = String(repeating: "ab", count: 32)
        let legacy = library.coverURL(sha: old, size: .grid).deletingPathExtension().appendingPathExtension("heic")
        try fm.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: legacy)
        #expect(library.coverURL(sha: old, size: .grid).pathExtension == "jpg")
        #expect(library.existingCoverURL(sha: old, size: .grid) == legacy)
        #expect(library.existingCoverURL(sha: old, size: .detail).pathExtension == "jpg") // nothing there: the new name
        let jpg = legacy.deletingPathExtension().appendingPathExtension("jpg")
        try Data("y".utf8).write(to: jpg)
        #expect(library.existingCoverURL(sha: old, size: .grid) == jpg)
    }

    @Test func xmlSubtreeTextKeepsDocumentOrder() throws {
        let root = try XMLNode.parse(Data("<a>x<b>1 <c>2</c>  3</b>y<![CDATA[z]]></a>".utf8))
        #expect(root.allText == "x1 2 3yz")
        #expect(root.first("c")?.allText == "2")
        #expect(root.first("b")?.allText == "1 2 3")
    }

    // MARK: 3. Performance at scale

    @Test func performanceAtScale() async throws {
        let library = try Library(root: Fixtures.tempDir())
        let n = 20_000
        let seedStart = ContinuousClock.now
        try await library.pool.write { db in
            var rng = SplitMix(seed: 42)
            for i in 0..<n {
                let m = Synthetic.book(i, &rng)
                _ = try Library.insertBook(db, metadata: m, format: i % 10 == 0 ? .pdf : .epub,
                                           fileSHA: String(format: "%064x", i), fileSize: 1000, coverSHA: nil, manifest: nil,
                                           addedAt: Date(timeIntervalSince1970: 1_600_000_000 + Double(i * 60)),
                                           hlc: library.clock.now())
            }
            // ~1% of books started or finished, so Up Next has series to work through.
            try db.execute(sql: """
                INSERT INTO readingState (bookId, locator, progress, updatedAt, hlc)
                SELECT id, '', CASE WHEN rowid % 3 = 0 THEN 1 ELSE 0.5 END, rowid, 'x' FROM book WHERE rowid % 97 = 0
                """)
        }
        print("⏱ seeded \(n) books in \(ms(ContinuousClock.now - seedStart)) ms")

        let author = try await library.pool.read { db in
            try String.fetchOne(db, sql: "SELECT a.name FROM author a JOIN bookAuthor ba ON ba.authorId = a.id GROUP BY a.id ORDER BY count(*) DESC LIMIT 1")!
        }

        func time(_ label: String, limit: Double, _ body: () async throws -> Int) async throws {
            let cold = ContinuousClock.now
            var rows = try await body()
            let coldMs = ms(ContinuousClock.now - cold)
            var samples: [Double] = []
            for _ in 0..<9 {
                let t = ContinuousClock.now
                rows = try await body()
                samples.append(ms(ContinuousClock.now - t))
            }
            let median = samples.sorted()[samples.count / 2]
            print("⏱ \(label): \(rows) rows, cold \(fmt(coldMs)) ms, median \(fmt(median)) ms (limit \(Int(limit)) ms)")
            #expect(median < limit, "\(label) median \(median) ms")
        }

        try await time("first 200 by title", limit: 15) { try await library.books(BookQuery(sort: .title), offset: 0, limit: 200).count }
        try await time("200 at offset 15000 by title", limit: 25) { try await library.books(BookQuery(sort: .title), offset: 15_000, limit: 200).count }
        try await time("FTS prefix 'dra'", limit: 25) { try await library.books(BookQuery(search: "dra"), limit: 200).count }
        try await time("filter author '\(author)'", limit: 10) { try await library.books(BookQuery(filter: .author(author)), limit: 200).count }
        // Informational (not in the acceptance list):
        try await time("first 200 by author", limit: 50) { try await library.books(BookQuery(sort: .author), limit: 200).count }
        try await time("200 at offset 15000 by date added", limit: 50) { try await library.books(BookQuery(sort: .dateAdded), offset: 15_000, limit: 200).count }
        try await time("filter tag 'Fantasy'", limit: 50) { try await library.books(BookQuery(filter: .tag("Fantasy")), limit: 200).count }
        try await time("filter up next", limit: 25) { try await library.books(BookQuery(filter: .upNext), limit: 200).count }
        try await time("sidebar counts (with up next)", limit: 50) { try await library.pool.read { try Library.sidebarCounts($0).upNext } }
        try await time("count(all)", limit: 50) { try await library.pool.read { try BookQuery().count($0) } }
        try await time("FTS 'dra' count", limit: 50) { try await library.pool.read { try BookQuery(search: "dra").count($0) } }

        let hits = try await library.books(BookQuery(search: "dra"), limit: 5)
        #expect(!hits.isEmpty)
    }

    // MARK: 4. Bulk import

    @Test func bulkImport300() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let urls = (0..<300).map { dir.appending(path: "bulk-\($0).epub") }
        let cover = Fixtures.png(width: 500, height: 750)
        for (i, url) in urls.enumerated() {
            // Same cover bytes for all → exercises the shared-thumbnail path; titles differ so every file hash differs.
            try Fixtures.zip(Fixtures.epub3(title: "Bulk Book \(i)", cover: i % 3 == 0 ? Fixtures.png(seed: i) : cover), to: url)
        }
        let start = ContinuousClock.now
        let results = await library.importFiles(urls)
        let elapsed = ms(ContinuousClock.now - start)
        let imported = results.filter { if case .imported = $0 { true } else { false } }.count
        print("⏱ bulk import: \(imported)/300 in \(fmt(elapsed)) ms → \(fmt(300 / (elapsed / 1000))) books/s")
        #expect(imported == 300)
        #expect(try await library.pool.read { try BookQuery().count($0) } == 300)
    }

    // MARK: 5. HLC

    @Test func hlcMonotonicAndMergeable() {
        let wall = Mutex<Int64>(1_700_000_000_000)
        let clock = HLC(deviceId: "dev1", wallClock: { wall.withLock { $0 } })
        var last = ""
        for i in 0..<10_000 {
            wall.withLock { w in
                if i % 7 == 0 { w += 1 }
                if i == 5_000 { w -= 60_000 } // NTP steps the clock back a minute
            }
            let h = clock.now()
            #expect(h > last, "not increasing at \(i): \(h) <= \(last)")
            last = h
        }
        #expect(last.count == 15 + 1 + 4 + 1 + 4)

        let future = HLC.format(ms: 1_800_000_000_000, counter: 0xFFFF, deviceId: "dev2")
        clock.receive(future)
        let after = clock.now()
        #expect(after > future)
        clock.receive("garbage")
        #expect(clock.now() > after)

        var rng = SplitMix(seed: 7)
        let samples = (0..<2000).map { _ in
            (Int64(rng.next() % 2_000_000_000_000), Int(rng.next() % 0x10000), ["a", "b", "zz"][Int(rng.next() % 3)])
        }
        let byString = samples.sorted { HLC.format(ms: $0.0, counter: $0.1, deviceId: $0.2) < HLC.format(ms: $1.0, counter: $1.1, deviceId: $1.2) }
        let byLogic = samples.sorted { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }
        #expect(byString.map { "\($0)" } == byLogic.map { "\($0)" })
    }

    // MARK: 6. Tombstones

    @Test func tombstonesDisappearEverywhere() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let a = dir.appending(path: "a.epub"), b = dir.appending(path: "b.epub")
        try Fixtures.zip(Fixtures.epub3(title: "Doomed Book", extraSubject: "Doomed"), to: a)
        try Fixtures.zip(Fixtures.epub3(title: "Survivor"), to: b)
        let r = await library.importFiles([a, b])
        guard case .imported(let doomed) = r[0], case .imported(let survivor) = r[1] else { Issue.record("\(r)"); return }
        let coll = try await library.createCollection(named: "Shelf")
        try await library.addBook(doomed, toCollection: coll)
        try await library.addBook(survivor, toCollection: coll)
        try await library.setReadingState(doomed, locator: #"{"href":"x"}"#, progress: 0.5)
        try await library.pool.write { try $0.execute(sql: "UPDATE book SET dirty = 0") }
        let file = try #require(try await library.fileURL(of: doomed))

        try await library.deleteBook(doomed)

        let queries: [BookQuery] = [
            BookQuery(), BookQuery(sort: .author), BookQuery(sort: .dateAdded), BookQuery(sort: .recentlyRead),
            BookQuery(filter: .author("Ursula K. Le Guin")), BookQuery(filter: .tag("Classics")),
            BookQuery(filter: .series("Hainish Cycle")), BookQuery(filter: .collection(id: coll)),
            BookQuery(filter: .format(.epub)), BookQuery(filter: .status(.reading)), BookQuery(search: "doom"),
            BookQuery(search: "Le Gu"),
        ]
        for q in queries {
            let ids = try await library.books(q).map(\.id)
            #expect(!ids.contains(doomed), "\(q)")
        }
        #expect(try await library.books(BookQuery(search: "surv")).map(\.id) == [survivor])
        #expect(try await library.metadata(of: doomed) == nil)
        let (deleted, dirty, fts) = try await library.pool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT deleted, dirty FROM book WHERE id = ?", arguments: [doomed])!
            return (row["deleted"] as Bool, row["dirty"] as Bool,
                    try Int.fetchOne(db, sql: "SELECT count(*) FROM bookSearch WHERE bookSearch MATCH 'doomed'")!)
        }
        #expect(deleted && dirty)
        #expect(fts == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // Re-importing the same bytes after deletion is allowed (unique index ignores tombstones).
        guard case .imported = await library.importFiles([a])[0] else { Issue.record("re-import failed"); return }
    }

    @Test func mutationsStampHLC() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let a = dir.appending(path: "a.epub")
        try Fixtures.zip(Fixtures.epub3(), to: a)
        guard case .imported(let id) = await library.importFiles([a])[0] else { Issue.record("import"); return }
        func hlc() async throws -> String {
            try await library.pool.read { try String.fetchOne($0, sql: "SELECT hlc FROM book WHERE id = ?", arguments: [id])! }
        }
        var before = try await hlc()
        try await library.addTag("Favourites", to: id)
        #expect(try await hlc() > before)
        #expect(try await library.books(BookQuery(filter: .tag("favourites"))).map(\.id) == [id]) // NOCASE tags
        #expect(try await library.books(BookQuery(search: "favo")).map(\.id) == [id])
        before = try await hlc()
        try await library.removeTag("Favourites", from: id)
        #expect(try await hlc() > before)
        #expect(try await library.books(BookQuery(filter: .tag("Favourites"))).isEmpty)

        var m = try #require(try await library.metadata(of: id))
        m.title = "An Edited Title"
        m.authors = [Person(name: "New Author")]
        try await library.updateMetadata(id, m)
        let row = try await library.books(BookQuery(search: "edited")).first
        #expect(row?.title == "An Edited Title" && row?.authors == "New Author")
        #expect(try await library.books(BookQuery(filter: .author("Ursula K. Le Guin"))).isEmpty)

        try await library.setReadingState(id, locator: "{}", progress: 1)
        #expect(try await library.books(BookQuery(filter: .status(.finished))).first?.progress == 1)

        // Observation emits the initial value, then again after a write.
        var iterator = library.observe { try BookQuery(filter: .status(.reading)).fetch($0) }.makeAsyncIterator()
        #expect(try await iterator.next()?.isEmpty == true)
        try await library.setReadingState(id, locator: "{}", progress: 0.3)
        #expect(try await iterator.next()?.first?.progress == 0.3)
    }

    @Test func collectionsLifecycle() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let a = dir.appending(path: "a.epub"), b = dir.appending(path: "b.epub")
        try Fixtures.zip(Fixtures.epub3(title: "Book One"), to: a)
        try Fixtures.zip(Fixtures.epub3(title: "Book Two"), to: b)
        let imported = await library.importFiles([a, b])
        guard case .imported(let b1) = imported[0], case .imported(let b2) = imported[1] else {
            Issue.record("\(imported)"); return
        }

        func row(_ id: String) async throws -> (name: String, hlc: String, dirty: Bool, deleted: Bool) {
            try await library.pool.read { db in
                let r = try #require(try Row.fetchOne(db, sql: "SELECT name, hlc, dirty, deleted FROM collection WHERE id = ?", arguments: [id]))
                return (r["name"], r["hlc"], r["dirty"], r["deleted"])
            }
        }
        func clearDirty(_ id: String) async throws {
            try await library.pool.write { try $0.execute(sql: "UPDATE collection SET dirty = 0 WHERE id = ?", arguments: [id]) }
        }
        func sidebarCollections() async throws -> [BookGroup] {
            try await library.pool.read { try Library.sidebarCounts($0).collections }
        }

        // Create
        let c1 = try await library.createCollection(named: "Favorites")
        let c2 = try await library.createCollection(named: "To Read")
        var state = try await row(c1)
        #expect(state.name == "Favorites" && state.dirty && !state.deleted && !state.hlc.isEmpty)
        #expect(try await sidebarCollections() == [
            BookGroup(id: c1, name: "Favorites", count: 0),
            BookGroup(id: c2, name: "To Read", count: 0),
        ])
        #expect(try await library.collectionIDs(containing: b1).isEmpty)

        // Add
        try await clearDirty(c1)
        var before = state.hlc
        try await library.addBook(b1, toCollection: c1)
        state = try await row(c1)
        #expect(state.dirty && state.hlc > before)

        try await clearDirty(c1)
        before = state.hlc
        try await library.addBook(b2, toCollection: c1)
        state = try await row(c1)
        #expect(state.dirty && state.hlc > before)
        try await library.addBook(b1, toCollection: c2)

        #expect(try await sidebarCollections() == [
            BookGroup(id: c1, name: "Favorites", count: 2),
            BookGroup(id: c2, name: "To Read", count: 1),
        ])
        #expect(try await library.collectionIDs(containing: b1) == [c1, c2])
        #expect(try await library.collectionIDs(containing: b2) == [c1])
        #expect(Set(try await library.books(BookQuery(filter: .collection(id: c1))).map(\.id)) == [b1, b2])

        var menuIter = library.observeCollectionMenu().makeAsyncIterator()
        let menu = try #require(try await menuIter.next())
        #expect(menu.items.map(\.id) == [c1, c2])
        #expect(menu.contains(b1, in: c1) && menu.contains(b1, in: c2) && menu.contains(b2, in: c1) && !menu.contains(b2, in: c2))

        // Remove
        try await clearDirty(c1)
        before = state.hlc
        try await library.removeBook(b1, fromCollection: c1)
        state = try await row(c1)
        #expect(state.dirty && state.hlc > before)
        #expect(try await sidebarCollections() == [
            BookGroup(id: c1, name: "Favorites", count: 1),
            BookGroup(id: c2, name: "To Read", count: 1),
        ])
        #expect(try await library.collectionIDs(containing: b1) == [c2])
        #expect(try await library.books(BookQuery(filter: .collection(id: c1))).map(\.id) == [b2])

        // Rename
        try await clearDirty(c1)
        before = state.hlc
        try await library.renameCollection(c1, to: "All-Time Best")
        state = try await row(c1)
        #expect(state.name == "All-Time Best" && state.dirty && !state.deleted && state.hlc > before)
        #expect(try await sidebarCollections() == [
            BookGroup(id: c1, name: "All-Time Best", count: 1),
            BookGroup(id: c2, name: "To Read", count: 1),
        ])

        // Delete (tombstone + removes collectionBook rows + hidden from sidebar/queries)
        try await clearDirty(c1)
        before = state.hlc
        try await library.deleteCollection(c1)
        state = try await row(c1)
        #expect(state.deleted && state.dirty && state.hlc > before)
        let remainingEdges = try await library.pool.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM collectionBook WHERE collectionId = ?", arguments: [c1])!
        }
        #expect(remainingEdges == 0)
        #expect(try await sidebarCollections() == [BookGroup(id: c2, name: "To Read", count: 1)])
        #expect(try await library.collectionIDs(containing: b2).isEmpty)
        #expect(try await library.books(BookQuery(filter: .collection(id: c1))).isEmpty)
        #expect(try await library.books(BookQuery()).count == 2) // books themselves remain
    }

    // MARK: 7. Metadata lookup

    @Test func metadataLookupMergesAndTolerates() async throws {
        let session = StubProtocol.session()
        let png = Fixtures.png(width: 400, height: 600, seed: 5)
        StubProtocol.set([
            "openlibrary.org": Data(#"""
                {"docs":[{"title":"Dune","author_name":["Frank Herbert"],"isbn":["0441013597","9780441013593"],
                 "publisher":["Ace"],"first_publish_year":1965,"subject":["Science fiction","Deserts"],"cover_i":12345},
                 {"title":null},{"nope":1}]}
                """#.utf8),
            "www.googleapis.com": Data(#"""
                {"items":[{"volumeInfo":{"title":"Dune","authors":["Frank Herbert"],"description":"Desert planet.",
                  "industryIdentifiers":[{"type":"ISBN_13","identifier":"9780441013593"}],
                  "imageLinks":{"thumbnail":"http://books.google.com/x.jpg"}}},
                 {"volumeInfo":{"title":"Dune Messiah","authors":["Frank Herbert"],"publishedDate":"1969",
                  "industryIdentifiers":[{"type":"ISBN_13","identifier":"9780593098233"}]}},
                 {"volumeInfo":{}}, 42]}
                """#.utf8),
            "covers.openlibrary.org": png,
        ])
        let both = await MetadataLookup.search(title: "Dune", author: "Herbert", session: session)
        try #require(both.map(\.title) == ["Dune", "Dune Messiah"])
        #expect(both[0].source == .openLibrary)
        #expect(both[0].description == "Desert planet.") // filled from Google
        #expect(both[0].isbn == "9780441013593")
        #expect(both[0].coverURL?.absoluteString == "https://covers.openlibrary.org/b/id/12345-L.jpg")
        #expect(both[1].source == .googleBooks)
        #expect(StubProtocol.requested().contains { $0.contains("title=Dune") })

        let byISBN = await MetadataLookup.search(title: "ignored", isbn: "978-0441013593", session: session)
        #expect(!byISBN.isEmpty)
        #expect(StubProtocol.requested().contains { $0.contains("isbn=9780441013593") || $0.contains("isbn:9780441013593") })

        StubProtocol.set(["openlibrary.org": Data("{not json".utf8), "www.googleapis.com": StubProtocol.get("www.googleapis.com")!])
        let googleOnly = await MetadataLookup.search(title: "Dune", session: session)
        #expect(googleOnly.map(\.source) == [.googleBooks, .googleBooks])

        StubProtocol.set(["openlibrary.org": StubProtocol.get("openlibrary.org") ?? Data(), "www.googleapis.com": Data(count: 5 << 20)])
        #expect(await MetadataLookup.search(title: "Dune", session: session).allSatisfy { $0.source == .openLibrary })

        // Store titles are cleaned before searching; Apple results come first and are filtered by author.
        #expect(MetadataLookup.searchTitles("The Raven Scholar (Eternal Path Trilogy)") == ["The Raven Scholar"])
        #expect(MetadataLookup.searchTitles("Bladeborn Saga 0003: An Echo of Titans") == ["Bladeborn Saga 0003", "An Echo of Titans"])
        StubProtocol.set([
            "openlibrary.org": Data(#"{"docs":[]}"#.utf8),
            "itunes.apple.com": Data(#"""
                {"results":[{"trackName":"The Raven Scholar","artistName":"Antonia Hodgson","releaseDate":"2025-04-17T07:00:00Z",
                  "description":"<p>A <i>murder</i> &amp; a&#xa0;contest.</p><p>Second&#39;s.</p>","genres":["Fantasy","Books"],
                  "artworkUrl100":"https://is1-ssl.mzstatic.com/x/100x100bb.jpg"},
                 {"trackName":"The World of Macabre","artistName":"Various"},
                 {"trackName":"Economic Bubbles","artistName":"Antonia Hodgson"}, 7]}
                """#.utf8),
        ])
        let apple = await MetadataLookup.search(title: "The Raven Scholar (Eternal Path Trilogy)", author: "Antonia Hodgson", session: session)
        try #require(apple.map(\.source) == [.appleBooks])
        #expect(apple[0].description == "A murder & a contest.\nSecond's.")
        #expect(apple[0].publishedDate == "2025-04-17" && apple[0].subjects == ["Fantasy"])
        #expect(apple[0].coverURL?.absoluteString == "https://is1-ssl.mzstatic.com/x/1000x1000bb.jpg")
        #expect(StubProtocol.requested().contains { $0.contains("title=The Raven Scholar&") })

        // Apply: writes fields, downloads + thumbnails the cover.
        StubProtocol.set(["covers.openlibrary.org": png])
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let a = dir.appending(path: "a.epub")
        try Fixtures.zip(Fixtures.epub3(title: "dune scan", cover: nil), to: a)
        guard case .imported(let id) = await library.importFiles([a])[0] else { Issue.record("import"); return }
        try await library.applyMetadata(both[0], to: id, session: session)
        let m = try #require(try await library.metadata(of: id))
        #expect(m.title == "Dune" && m.authors.map(\.name) == ["Frank Herbert"] && m.isbn == "9780441013593")
        #expect(m.tags.contains("Deserts"))
        let sha = try #require(try await library.books(BookQuery(search: "dune")).first?.coverSHA)
        #expect(FileManager.default.fileExists(atPath: library.coverURL(sha: sha, size: .grid).path))
    }

    @Test func metadataEditionsAndHardcoverSeries() async throws {
        let session = StubProtocol.session()
        // Open Library: the matched edition's title/ISBN/cover win for an ISBN match; `lang` is sent as two letters.
        StubProtocol.set([
            "openlibrary.org": Data(#"""
                {"docs":[{"title":"The Final Empire","author_name":["Brandon Sanderson"],"isbn":["0765311780"],"cover_i":1,
                  "editions":{"docs":[{"title":"El imperio final","language":["spa"],"isbn":["8466658890","9788466658898"],
                  "cover_i":2,"publisher":["Ediciones B"]}]}}]}
                """#.utf8),
            "api.hardcover.app": Data(#"""
                {"data":{"search":{"results":{"found":1,"hits":[{"document":{"title":"The Final Empire",
                  "author_names":["Brandon  Sanderson"],"release_year":2006,"isbns":["9780765311788"],
                  "image":{"url":"https://assets.hardcover.app/x.jpg"},
                  "featured_series":{"position":1,"series":{"name":"Mistborn"}}}}, 3]}}}}
                """#.utf8),
        ])
        let es = await MetadataLookup.search(isbn: "9788466658898", language: "es-ES", session: session)
        try #require(es.first?.source == .openLibrary)
        #expect(es[0].title == "El imperio final" && es[0].isbn == "9788466658898" && es[0].publisher == "Ediciones B")
        #expect(es[0].coverURL?.absoluteString == "https://covers.openlibrary.org/b/id/2-L.jpg")
        #expect(StubProtocol.requested().contains { $0.contains("lang=es") && $0.contains("fields=key,") })
        #expect(!StubProtocol.requested().contains { $0.contains("hardcover") }) // no token, no Hardcover call

        // A title match keeps an English edition's work title.
        StubProtocol.set(["openlibrary.org": Data(#"""
            {"docs":[{"title":"Mistborn","author_name":["Brandon Sanderson"],
              "editions":{"docs":[{"title":"Mistborn Trilogy","language":["eng"],"isbn":["9781429989817"]}]}}]}
            """#.utf8), "api.hardcover.app": StubProtocol.get("api.hardcover.app")!])
        #expect(await MetadataLookup.search(title: "Mistborn", session: session).first?.title == "Mistborn")

        // Hardcover (with a pasted "Bearer …" token): listed first with its series, which other sources' same book inherits.
        StubProtocol.set(["openlibrary.org": Data(#"{"docs":[{"title":"The Final Empire","author_name":["Brandon Sanderson"]}]}"#.utf8),
                          "api.hardcover.app": StubProtocol.get("api.hardcover.app")!])
        let hc = await MetadataLookup.search(title: "The Final Empire", author: "Brandon Sanderson", hardcoverToken: " Bearer abc ",
                                             session: session)
        try #require(hc.map(\.source) == [.hardcover, .openLibrary])
        #expect(hc[0].authors == ["Brandon Sanderson"] && hc[0].publishedDate == "2006")
        #expect(hc.allSatisfy { $0.series == "Mistborn" && $0.seriesIndex == 1 })
        #expect(MetadataLookup.hardcoverToken(" Bearer abc ") == "abc")
    }

    // MARK: 8. Series

    /// Titles from a real library (series metadata missing), plus the other supported spellings.
    static let seriesTitles: [(String, SeriesMatch?)] = [
        ("Bladeborn Saga 0003: An Echo of Titans", .init(title: "An Echo of Titans", series: "Bladeborn Saga", index: 3)),
        ("Blood of a Novice: An Anchored Worlds Novel (The Eternal Ephemera, Book One)",
         .init(title: "Blood of a Novice: An Anchored Worlds Novel", series: "The Eternal Ephemera", index: 1)),
        ("The Fetters of Fate", nil),
        ("Ghost of the Shadowfort: The Bladeborn Saga, Book Two", .init(title: "Ghost of the Shadowfort", series: "The Bladeborn Saga", index: 2)),
        ("Locklands", nil),
        ("Mark of the Fool 10: A Progression Fantasy Epic", nil),
        ("O'Connor, Bryce - The Wings of War Series - Books 1 - 4", nil),
        ("Of Ancients Unbound: The Bladeborn Saga, Book Seven", .init(title: "Of Ancients Unbound", series: "The Bladeborn Saga", index: 7)),
        ("The Shadow of Dread: The Bladeborn Saga, Book Six", .init(title: "The Shadow of Dread", series: "The Bladeborn Saga", index: 6)),
        ("The Solace of Hope: The Eternal Ephemera, Book Three", .init(title: "The Solace of Hope", series: "The Eternal Ephemera", index: 3)),
        ("Steel Sharpens (The Eternal Ephemera, Book Two)", .init(title: "Steel Sharpens", series: "The Eternal Ephemera", index: 2)),
        ("Web of Aeons: A Progression Fantasy Epic (The Mana Arts Saga Book 4)",
         .init(title: "Web of Aeons: A Progression Fantasy Epic", series: "The Mana Arts Saga", index: 4)),
        ("Web of Dreams: A Progression Fantasy Epic (The Mana Arts Saga Book 2)",
         .init(title: "Web of Dreams: A Progression Fantasy Epic", series: "The Mana Arts Saga", index: 2)),
        ("The Winds of War: The Bladeborn Saga, Book Four", .init(title: "The Winds of War", series: "The Bladeborn Saga", index: 4)),
        ("Dune Messiah (Dune #2)", .init(title: "Dune Messiah", series: "Dune", index: 2)),
        ("Children of Dune (Dune Chronicles, #3)", .init(title: "Children of Dune", series: "Dune Chronicles", index: 3)),
        ("God Emperor: Dune Chronicles Book 4.5", .init(title: "God Emperor", series: "Dune Chronicles", index: 4.5)),
        ("Last Light (Some Cycle, Book Twenty)", .init(title: "Last Light", series: "Some Cycle", index: 20)),
        ("The Wings of War (Wings of War, Books 1 - 4)", nil),
    ]

    @Test func parsesSeriesFromTitles() {
        let known = SeriesParser.canonicalNames(["Bladeborn Saga": 1, "Mana Arts": 2])
        for (title, expected) in Self.seriesTitles {
            let got = SeriesParser.parse(title, known: known)
            print("| \(title) | \(got.map { "\($0.title) | \($0.series) | \($0.index.formatted())" } ?? "nil") |")
            #expect(got == expected, "\(title)")
        }
        #expect(SeriesParser.parse("Bladeborn Saga 0003: An Echo of Titans") == nil) // series not known yet
        // A known series is reported under the library's spelling.
        #expect(SeriesParser.parse("The Bladeborn Saga 8: Next", known: known)?.series == "Bladeborn Saga")

        #expect(Set(["The Bladeborn Saga", "Bladeborn Saga", "bladeborn", "Bladeborn Series"].map(SeriesParser.key)) == ["bladeborn"])
        #expect(SeriesParser.key("The Founders Trilogy") != SeriesParser.key("The Founders Cycle Two"))
        #expect(SeriesParser.canonicalNames(["Bladeborn": 1, "Bladeborn Saga": 1, "The Bladeborn Saga": 4, "Dune": 1])
                == ["bladeborn": "The Bladeborn Saga", "dune": "Dune"])
        #expect(SeriesParser.canonicalNames(["Bladeborn": 2, "The Bladeborn Saga": 2])["bladeborn"] == "The Bladeborn Saga") // tie → longest
    }

    @Test func seriesBackfillUnifiesAndIsIdempotent() async throws {
        let root = Fixtures.tempDir()
        let first = try Library(root: root)
        let existing: [String: (String, Double)] = ["Bladeborn Saga 0003: An Echo of Titans": ("Bladeborn Saga", 3),
                                                    "The Fetters of Fate": ("Bladeborn", 5), "Locklands": ("The Founders Trilogy", 3)]
        let given = Self.seriesTitles.prefix(14).map { ($0.0, existing[$0.0]?.0, existing[$0.0]?.1) }
        try await first.pool.write { db in
            for (i, (title, series, index)) in given.enumerated() {
                _ = try Library.insertBook(db, metadata: BookMetadata(title: title, series: series, seriesIndex: index), format: .epub,
                                           fileSHA: String(format: "%064x", i), fileSize: 1, coverSHA: nil, manifest: nil, hlc: first.clock.now())
            }
            try db.execute(sql: "UPDATE book SET dirty = 0; DELETE FROM meta WHERE key = 'seriesBackfill'")
        }
        var library = try Library(root: root)
        await library.runDeferredStartupMaintenance()

        func snapshot() async throws -> [String] {
            try await library.pool.read { db in
                try Row.fetchAll(db, sql: "SELECT title, series, seriesIndex, hlc, dirty FROM book ORDER BY fileSHA").map(\.description)
            }
        }
        let after = try await library.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT series, dirty FROM book").map { ($0["series"] as String?, $0["dirty"] as Bool) }
        }
        #expect(after.filter(\.1).count == 11) // all but Locklands, Mark of the Fool, the omnibus
        #expect(Set(after.compactMap(\.0))
                == ["The Bladeborn Saga", "The Eternal Ephemera", "The Founders Trilogy", "The Mana Arts Saga"])
        let bladeborn = try await library.books(BookQuery(filter: .series("The Bladeborn Saga")))
        #expect(bladeborn.map(\.title) == ["Ghost of the Shadowfort", "Bladeborn Saga 0003: An Echo of Titans", "The Winds of War",
                                           "The Fetters of Fate", "The Shadow of Dread", "Of Ancients Unbound"])
        #expect(try await library.books(BookQuery(search: "ephemera")).count == 3) // reindexed
        let status = try await library.pool.read { try Library.seriesStatus($0, series: "The Bladeborn Saga") }
        #expect(status.missing == [1])

        try await library.pool.write { try $0.execute(sql: "UPDATE book SET dirty = 0") }
        let settled = try await snapshot()
        library = try Library(root: root)
        await library.runDeferredStartupMaintenance()
        #expect(try await snapshot() == settled)
        try await library.pool.write { try $0.execute(sql: "DELETE FROM meta WHERE key = 'seriesBackfill'") }
        library = try Library(root: root) // the pass itself finds nothing left to do
        await library.runDeferredStartupMaintenance()
        #expect(try await snapshot() == settled)
    }

    @Test func importParsesSeriesAndUsesLibrarySpelling() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        func epub(_ title: String, series: String) throws -> URL {
            let url = dir.appending(path: "\(UUID().uuidString).epub")
            try Fixtures.zip(Fixtures.epub3(title: title, cover: nil).map {
                $0.0.hasSuffix(".opf") ? ($0.0, Data(String(decoding: $0.1, as: UTF8.self)
                    .replacingOccurrences(of: "Hainish Cycle</meta>", with: "\(series)</meta>").utf8)) : $0
            }, to: url)
            return url
        }
        let r = await library.importFiles([try epub("Steel Sharpens (The Eternal Ephemera, Book Two)", series: "")])
            + library.importFiles([try epub("The Solace of Hope", series: "Eternal Ephemera")])
        guard case .imported(let a) = r[0], case .imported(let b) = r[1] else { Issue.record("\(r)"); return }
        let ma = try #require(try await library.metadata(of: a))
        #expect(ma.title == "Steel Sharpens" && ma.series == "The Eternal Ephemera" && ma.seriesIndex == 2)
        #expect(try await library.metadata(of: b)?.series == "The Eternal Ephemera") // the library's spelling
    }

    @Test func nextVolumeAndUpNext() async throws {
        let library = try Library(root: Fixtures.tempDir())
        func add(_ title: String, _ series: String?, _ index: Double?) async throws -> String {
            try await library.pool.write { db in
                try Library.insertBook(db, metadata: BookMetadata(title: title, series: series, seriesIndex: index), format: .epub,
                                       fileSHA: UUID().uuidString, fileSize: 1, coverSHA: nil, manifest: nil, hlc: library.clock.now())
            }
        }
        func status(_ s: String) async throws -> SeriesStatus { try await library.pool.read { try Library.seriesStatus($0, series: s) } }
        func read(_ id: String, _ p: Double) async throws { try await library.setReadingState(id, locator: "{}", progress: p) }

        let s2 = try await add("S two", "S", 2), s3 = try await add("S three", "S", 3)
        let s4 = try await add("S four", "S", 4), s6 = try await add("S six", "S", 6)
        var st = try await status("S")
        #expect(st.missing == [1, 5])
        #expect(st.next?.id == s2) // nothing started: first volume
        try await read(s3, 1)
        #expect(try await status("S").next?.id == s4) // first unfinished after the highest finished
        try await read(s6, 0.5)
        try await read(s2, 0.3)
        #expect(try await status("S").next?.id == s2) // in progress, lowest index
        for id in [s2, s4, s6] { try await read(id, 1) }
        st = try await status("S")
        #expect(st.next?.id == s2) // all finished: first volume

        // Up Next: one next unfinished volume per started series.
        let a1 = try await add("Alpha 1", "A", 1), a2 = try await add("Alpha 2", "A", 2)
        _ = try await add("Alpha 3", "A", 3)
        let b1 = try await add("Beta 1", "B", 1)
        _ = try await add("Beta 2", "B", 2)
        _ = try await add("Gamma 1", "C", 1) // never started
        let lone = try await add("Standalone", nil, nil)
        try await read(a1, 1)
        try await read(b1, 0.4)
        try await read(lone, 0.5)
        let upNext = try await library.books(BookQuery(filter: .upNext))
        #expect(upNext.map(\.id) == [a2, b1]) // S is all finished; title order
        #expect(try await library.pool.read { try BookQuery(filter: .upNext).count($0) } == 2)
        #expect(try await library.books(BookQuery(filter: .upNext, search: "beta")).map(\.id) == [b1])
        #expect(try await library.pool.read { try Library.sidebarCounts($0).upNext } == 2)
    }

    // MARK: 9. Calibre import

    @Test func importsCalibreLibraryFixture() async throws {
        let base = Fixtures.tempDir()
        let calRoot = base.appending(path: "CalibreLib")
        let fm = FileManager.default
        try fm.createDirectory(at: calRoot, withIntermediateDirectories: true)

        // Real file outside the calibre folder that hostile entries attempt to reach.
        let outsideEPUB = base.appending(path: "outside.epub")
        try Fixtures.zip(Fixtures.epub3(title: "Secret"), to: outsideEPUB)

        // Book 1: EPUB with no embedded cover, plus a calibre cover.jpg.
        let dir1 = calRoot.appending(path: "Ursula K. Le Guin/Left Hand (1)")
        try fm.createDirectory(at: dir1, withIntermediateDirectories: true)
        try Fixtures.zip(Fixtures.epub3(title: "Raw EPUB Title", cover: nil), to: dir1.appending(path: "left_hand.epub"))
        try Fixtures.png(width: 300, height: 450, seed: 2).write(to: dir1.appending(path: "cover.jpg"))

        // Book 2: PDF.
        let dir2 = calRoot.appending(path: "Alan Turing/Computable (2)")
        try fm.createDirectory(at: dir2, withIntermediateDirectories: true)
        Fixtures.pdf(to: dir2.appending(path: "computable.pdf"), title: "PDF Raw", author: "Unknown")

        // Book 4: symlink inside the calibre folder escaping to outside.epub.
        let dir4 = calRoot.appending(path: "Evil/Symlink (4)")
        try fm.createDirectory(at: dir4, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: dir4.appending(path: "escape.epub"), withDestinationURL: outsideEPUB)

        // Build metadata.db from calibre 6.11's CREATE TABLE statements, minus books.isbn/lccn (newer calibre drops them; ISBNs live in identifiers).
        let dbQueue = try DatabaseQueue(path: calRoot.appending(path: "metadata.db").path)
        try await dbQueue.write { db in
            try db.execute(sql: """
                CREATE TABLE authors ( id   INTEGER PRIMARY KEY,
                                              name TEXT NOT NULL COLLATE NOCASE,
                                              sort TEXT COLLATE NOCASE,
                                              link TEXT NOT NULL DEFAULT "",
                                              UNIQUE(name)
                                             );
                CREATE TABLE books ( id      INTEGER PRIMARY KEY AUTOINCREMENT,
                                             title     TEXT NOT NULL DEFAULT 'Unknown' COLLATE NOCASE,
                                             sort      TEXT COLLATE NOCASE,
                                             timestamp TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                                             pubdate   TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                                             series_index REAL NOT NULL DEFAULT 1.0,
                                             author_sort TEXT COLLATE NOCASE,
                                             path TEXT NOT NULL DEFAULT "",
                                             flags INTEGER NOT NULL DEFAULT 1,
                                             uuid TEXT,
                                             has_cover BOOL DEFAULT 0,
                                             last_modified TIMESTAMP NOT NULL DEFAULT "2000-01-01 00:00:00+00:00");
                CREATE TABLE books_authors_link ( id INTEGER PRIMARY KEY,
                                                          book INTEGER NOT NULL,
                                                          author INTEGER NOT NULL,
                                                          UNIQUE(book, author)
                                                        );
                CREATE TABLE books_publishers_link ( id INTEGER PRIMARY KEY,
                                                          book INTEGER NOT NULL,
                                                          publisher INTEGER NOT NULL,
                                                          UNIQUE(book)
                                                        );
                CREATE TABLE books_series_link ( id INTEGER PRIMARY KEY,
                                                          book INTEGER NOT NULL,
                                                          series INTEGER NOT NULL,
                                                          UNIQUE(book)
                                                        );
                CREATE TABLE books_tags_link ( id INTEGER PRIMARY KEY,
                                                          book INTEGER NOT NULL,
                                                          tag INTEGER NOT NULL,
                                                          UNIQUE(book, tag)
                                                        );
                CREATE TABLE comments ( id INTEGER PRIMARY KEY,
                                              book INTEGER NOT NULL,
                                              text TEXT NOT NULL COLLATE NOCASE,
                                              UNIQUE(book)
                                            );
                CREATE TABLE data ( id     INTEGER PRIMARY KEY,
                                            book   INTEGER NOT NULL,
                                            format TEXT NOT NULL COLLATE NOCASE,
                                            uncompressed_size INTEGER NOT NULL,
                                            name TEXT NOT NULL,
                                            UNIQUE(book, format)
                );
                CREATE TABLE identifiers  ( id     INTEGER PRIMARY KEY,
                                                    book   INTEGER NOT NULL,
                                                    type   TEXT NOT NULL DEFAULT "isbn" COLLATE NOCASE,
                                                    val    TEXT NOT NULL COLLATE NOCASE,
                                                    UNIQUE(book, type)
                        );
                CREATE TABLE publishers ( id   INTEGER PRIMARY KEY,
                                                  name TEXT NOT NULL COLLATE NOCASE,
                                                  sort TEXT COLLATE NOCASE,
                                                  UNIQUE(name)
                                             );
                CREATE TABLE series ( id   INTEGER PRIMARY KEY,
                                              name TEXT NOT NULL COLLATE NOCASE,
                                              sort TEXT COLLATE NOCASE,
                                              UNIQUE (name)
                                             );
                CREATE TABLE tags ( id   INTEGER PRIMARY KEY,
                                            name TEXT NOT NULL COLLATE NOCASE,
                                            UNIQUE (name)
                                             );

                INSERT INTO authors (id, name, sort) VALUES
                    (1, 'Ursula K. Le Guin', 'Guin, Ursula K. Le'),
                    (2, 'Alan Turing', 'Turing, Alan'),
                    (3, 'Alonzo Church', 'Church, Alonzo');
                INSERT INTO series (id, name, sort) VALUES (1, 'Hainish Cycle', 'Hainish Cycle');
                INSERT INTO publishers (id, name) VALUES (1, 'Ace'), (2, 'LMS');
                INSERT INTO tags (id, name) VALUES (1, 'a'), (2, 'b'), (3, 'Math');

                INSERT INTO books (id, title, pubdate, series_index, author_sort, path, has_cover) VALUES
                    (1, 'The Left Hand of Darkness', '1969-03-01 00:00:00+00:00', 2.0, 'Le Guin, Ursula K.', 'Ursula K. Le Guin/Left Hand (1)', 1),
                    (2, 'On Computable Numbers', '0101-01-01 00:00:00+00:00', 1.0, 'Turing, Alan & Church, Alonzo', 'Alan Turing/Computable (2)', 0),
                    (3, 'Path Traversal Attack', '2020-01-01', 1.0, 'Attacker', '..', 0),
                    (4, 'Symlink Escape Attack', '2020-01-01', 1.0, 'Attacker', 'Evil/Symlink (4)', 0),
                    (5, 'Kindle Only', '2020-01-01', 1.0, 'Nobody', 'Nobody/Kindle (5)', 0);

                INSERT INTO books_authors_link (id, book, author) VALUES (1, 1, 1), (2, 2, 2), (3, 2, 3);
                INSERT INTO books_series_link (id, book, series) VALUES (1, 1, 1);
                INSERT INTO books_publishers_link (id, book, publisher) VALUES (1, 1, 1), (2, 2, 2);
                INSERT INTO books_tags_link (id, book, tag) VALUES (1, 1, 1), (2, 1, 2), (3, 2, 3);
                INSERT INTO comments (id, book, text) VALUES (1, 1, '<p>Hi &amp; <i>welcome</i></p><p>Line 2</p>');
                INSERT INTO identifiers (id, book, type, val) VALUES (1, 1, 'isbn', '9780441478125');

                INSERT INTO data (id, book, format, uncompressed_size, name) VALUES
                    (1, 1, 'EPUB', 100, 'left_hand'),
                    (2, 2, 'PDF', 100, 'computable'),
                    (3, 3, 'EPUB', 100, 'outside'),
                    (4, 4, 'EPUB', 100, 'escape'),
                    (5, 5, 'MOBI', 100, 'kindle');
                """)
        }

        let library = try Library(root: base.appending(path: "QuireLib"))
        let progress = Mutex<[(Int, Int)]>([])
        let report = try await library.importCalibreLibrary(at: calRoot) { done, total in
            progress.withLock { $0.append((done, total)) }
        }

        #expect(report.imported == 2)
        #expect(report.duplicates == 0)
        #expect(report.skipped == [
            .init(title: "Path Traversal Attack", reason: "unsafe path"),
            .init(title: "Symlink Escape Attack", reason: "unsafe path"),
            .init(title: "Kindle Only", reason: "unsupported format (MOBI)"),
        ])
        let ticks = progress.withLock { $0 }
        #expect(ticks.last?.0 == 5 && ticks.last?.1 == 5)

        let all = try await library.books(BookQuery())
        #expect(all.count == 2)

        let epubRow = try #require(all.first { $0.format == .epub })
        let epubMeta = try #require(try await library.metadata(of: epubRow.id))
        #expect(epubMeta.title == "The Left Hand of Darkness")
        #expect(epubMeta.authors == [Person(name: "Ursula K. Le Guin", sortName: "Le Guin, Ursula K.")])
        #expect(epubMeta.series == "Hainish Cycle")
        #expect(epubMeta.seriesIndex == 2.0)
        #expect(epubMeta.tags == ["a", "b"])
        #expect(epubMeta.description == "Hi & welcome\nLine 2")
        #expect(epubMeta.publisher == "Ace")
        #expect(epubMeta.isbn == "9780441478125")
        #expect(epubMeta.publishedDate == "1969-03-01")
        // Cover came from calibre's cover.jpg since the EPUB had none.
        let epubCoverSHA = try #require(epubRow.coverSHA)
        #expect(fm.fileExists(atPath: library.coverURL(sha: epubCoverSHA, size: .grid).path))

        let pdfRow = try #require(all.first { $0.format == .pdf })
        let pdfMeta = try #require(try await library.metadata(of: pdfRow.id))
        #expect(pdfMeta.title == "On Computable Numbers")
        #expect(pdfMeta.authors == [Person(name: "Alan Turing", sortName: "Turing, Alan"),
                                    Person(name: "Alonzo Church", sortName: "Church, Alonzo")])
        #expect(pdfMeta.series == nil && pdfMeta.seriesIndex == nil)
        #expect(pdfMeta.publishedDate == nil) // "0101-01-01" = unknown
        #expect(pdfMeta.publisher == "LMS")
        #expect(pdfMeta.tags == ["Math"])

        // Re-importing the same calibre library counts existing books as duplicates and keeps metadata intact.
        // Pretend everything synced, then re-import: existing books must not be touched (dirty stays 0, hlc unchanged).
        try await library.pool.write { try $0.execute(sql: "UPDATE book SET dirty = 0") }
        let hlcsBefore = try await library.pool.read { try String.fetchAll($0, sql: "SELECT hlc FROM book ORDER BY id") }
        let again = try await library.importCalibreLibrary(at: calRoot)
        #expect(again.imported == 0 && again.duplicates == 2 && again.skipped.count == 3)
        #expect(Set(report.importedIDs) == Set(all.map(\.id)))
        #expect(report.duplicateIDs.isEmpty && again.importedIDs.isEmpty)
        #expect(again.duplicateIDs == report.importedIDs)
        let after = try await library.pool.read { (try Int.fetchOne($0, sql: "SELECT count(*) FROM book WHERE dirty = 1"),
                                                   try String.fetchAll($0, sql: "SELECT hlc FROM book ORDER BY id")) }
        #expect(after.0 == 0 && after.1 == hlcsBefore)
        #expect(try await library.metadata(of: epubRow.id) == epubMeta)
    }

    @Test func importsRealCalibreLibrary() async throws {
        let calRoot = URL(filePath: "/tmp/quire-calibre-test")
        guard FileManager.default.fileExists(atPath: calRoot.appending(path: "metadata.db").path) else {
            return // skipped when the calibredb-generated test library isn't present
        }
        let library = try Library(root: Fixtures.tempDir().appending(path: "RealCalibreQuire"))
        let report = try await library.importCalibreLibrary(at: calRoot)
        print("📚 real calibre import: imported=\(report.imported) duplicates=\(report.duplicates) skipped=\(report.skipped)")

        #expect(report.imported == 3)
        #expect(report.duplicates == 0)
        #expect(report.skipped == [.init(title: "Unsupported Notes", reason: "unsupported format (TXT)")])

        let all = try await library.books(BookQuery())
        #expect(all.count == 3)

        let leftHand = try #require(all.first { $0.title == "The Left Hand of Darkness" })
        #expect(leftHand.format == .epub)
        #expect(leftHand.coverSHA != nil) // filled from calibre cover.jpg
        let m1 = try #require(try await library.metadata(of: leftHand.id))
        #expect(m1.authors == [Person(name: "Ursula K. Le Guin", sortName: "Le Guin, Ursula K.")])
        #expect(m1.series == "Hainish Cycle" && m1.seriesIndex == 4)
        #expect(m1.tags == ["Classics", "Science Fiction"])
        #expect(m1.description == "Genly Ai is sent to Gethen & learns its secrets.\nSecond paragraph.")
        #expect(m1.isbn == "9780441478125")
        #expect(m1.publisher == "Ace Books")
        #expect(m1.publishedDate == "1969-03-02")

        let turing = try #require(all.first { $0.title == "On Computable Numbers" })
        #expect(turing.format == .pdf)
        let m2 = try #require(try await library.metadata(of: turing.id))
        #expect(m2.authors == [Person(name: "Alan Turing", sortName: "Turing, Alan"),
                               Person(name: "Alonzo Church", sortName: "Church, Alonzo")])
        #expect(m2.publishedDate == nil)
        #expect(m2.series == nil && m2.seriesIndex == nil)
        #expect(m2.publisher == "London Mathematical Society")
        #expect(m2.tags == ["Computer Science", "Mathematics"])

        let dune = try #require(all.first { $0.title == "Dune" })
        #expect(dune.format == .epub) // EPUB preferred over PDF when both exist
        let m3 = try #require(try await library.metadata(of: dune.id))
        #expect(m3.series == "Dune Chronicles" && m3.seriesIndex == 1.5)
        #expect(m3.isbn == "9780441013593")
        #expect(m3.tags == ["Sci-Fi"])
    }

    // MARK: 10. Annotations

    @Test func annotationsOrderTypeAndTombstone() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let a = dir.appending(path: "a.epub")
        try Fixtures.zip(Fixtures.epub3(), to: a)
        guard case .imported(let bookId) = await library.importFiles([a])[0] else { Issue.record("import"); return }

        let idSpine1 = try await library.addHighlight(
            bookId: bookId, locator: Annotation.Location(spine: 1, start: "0/1/0:0", end: "0/1/0:10").json,
            text: "Chapter two", color: "blue", note: nil)
        let idPath10 = try await library.addHighlight(
            bookId: bookId, locator: Annotation.Location(spine: 0, start: "0/10/0:2", end: "0/10/0:8").json,
            text: "Tenth child", color: "green", note: "Has a note")
        let idOff12 = try await library.addHighlight(
            bookId: bookId, locator: Annotation.Location(spine: 0, start: "0/2/0:12", end: "0/2/0:20").json,
            text: "Offset twelve", color: "yellow", note: nil)
        let idOff5a = try await library.addHighlight(
            bookId: bookId, locator: Annotation.Location(spine: 0, start: "0/2/0:5", end: "0/2/0:11").json,
            text: "Offset five A", color: "pink", note: "   ")
        let idOff5b = try await library.addHighlight(
            bookId: bookId, locator: Annotation.Location(spine: 0, start: "0/2/0:5", end: "0/2/0:9").json,
            text: "Offset five B", color: "purple", note: nil)

        let list = try await library.annotations(of: bookId)
        #expect(list.map(\.id) == [idOff5a, idOff5b, idOff12, idPath10, idSpine1])
        #expect(list[0].type == "highlight" && list[0].note == nil)
        #expect(list[3].type == "note" && list[3].note == "Has a note")
        #expect(list[3].location == Annotation.Location(spine: 0, start: "0/10/0:2", end: "0/10/0:8"))

        func meta(_ id: String) async throws -> (type: String, note: String?, color: String?, hlc: String, dirty: Bool, deleted: Bool) {
            try await library.pool.read { db in
                let row = try #require(try Row.fetchOne(db, sql: "SELECT type, note, color, hlc, dirty, deleted FROM annotation WHERE id = ?", arguments: [id]))
                return (row["type"], row["note"], row["color"], row["hlc"], row["dirty"], row["deleted"])
            }
        }

        // Update: empty → non-empty note switches type to "note", stamps HLC, marks dirty.
        try await library.pool.write { try $0.execute(sql: "UPDATE annotation SET dirty = 0 WHERE id = ?", arguments: [idOff12]) }
        var before = try await meta(idOff12).hlc
        try await library.updateAnnotation(idOff12, note: "Remember this", color: "purple")
        let afterNote = try await meta(idOff12)
        #expect(afterNote.type == "note" && afterNote.note == "Remember this" && afterNote.color == "purple")
        #expect(afterNote.dirty && !afterNote.deleted && afterNote.hlc > before)

        // Update: clearing the note switches type back to "highlight".
        try await library.pool.write { try $0.execute(sql: "UPDATE annotation SET dirty = 0 WHERE id = ?", arguments: [idOff12]) }
        before = afterNote.hlc
        try await library.updateAnnotation(idOff12, note: "", color: "green")
        let afterClear = try await meta(idOff12)
        #expect(afterClear.type == "highlight" && afterClear.note == nil && afterClear.color == "green")
        #expect(afterClear.dirty && !afterClear.deleted && afterClear.hlc > before)

        // Delete: tombstone with dirty = 1 and newer HLC; omitted from annotations(of:).
        try await library.pool.write { try $0.execute(sql: "UPDATE annotation SET dirty = 0 WHERE id = ?", arguments: [idSpine1]) }
        let beforeDel = try await meta(idSpine1).hlc
        try await library.deleteAnnotation(idSpine1)
        let afterDel = try await meta(idSpine1)
        #expect(afterDel.deleted && afterDel.dirty && afterDel.hlc > beforeDel)
        #expect(!((try await library.annotations(of: bookId)).map(\.id).contains(idSpine1)))
    }

    @Test func bookmarkRoundTrip() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))
        let a = dir.appending(path: "a.epub")
        try Fixtures.zip(Fixtures.epub3(), to: a)
        guard case .imported(let bookId) = await library.importFiles([a])[0] else { Issue.record("import"); return }

        let id = try await library.addBookmark(bookId: bookId, locator: #"{"spineIndex":1,"progression":0.5}"#, text: "Start of page")
        let list = try await library.annotations(of: bookId)
        #expect(list.map(\.id) == [id] && list[0].type == "bookmark" && list[0].text == "Start of page")
        try await library.deleteAnnotation(id)
        #expect(try await library.annotations(of: bookId).isEmpty)
    }
}

// MARK: - Helpers

private func ms(_ d: Duration) -> Double {
    Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
}

private func fmt(_ v: Double) -> String { String(format: "%.2f", v) }

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private enum Synthetic {
    static let adjectives = ["Silent", "Burning", "Hidden", "Last", "Broken", "Golden", "Distant", "Crimson", "Forgotten",
                             "Endless", "Wandering", "Shattered", "Midnight", "Winter", "Iron", "Glass", "Hollow", "Bright",
                             "Drowned", "Velvet", "Savage", "Quiet", "Electric", "Ancient", "Northern"]
    static let nouns = ["Dragon", "Kingdom", "River", "Empire", "Garden", "Library", "Ocean", "Machine", "Witch", "Star",
                        "Mountain", "City", "Crown", "Shadow", "Storm", "Forest", "Harbor", "Mirror", "Orchard", "Engine",
                        "Cathedral", "Desert", "Lantern", "Labyrinth", "Comet", "Archive", "Dream", "Fortress", "Island", "Drama"]
    static let first = ["James", "Mary", "Ursula", "Haruki", "Chimamanda", "Gabriel", "Toni", "Neil", "Octavia", "Jorge",
                        "Virginia", "Fyodor", "Zadie", "Kazuo", "Isabel", "Leo", "Agatha", "Terry", "Margaret", "Italo",
                        "Elena", "Cormac", "Hilary", "Salman", "Doris", "Philip", "Ann", "Iain", "Jhumpa", "Orhan"]
    static let last = ["Smith", "Le Guin", "Murakami", "Adichie", "Márquez", "Morrison", "Gaiman", "Butler", "Borges", "Woolf",
                       "Dostoevsky", "Smith-Jones", "Ishiguro", "Allende", "Tolstoy", "Christie", "Pratchett", "Atwood",
                       "Calvino", "Ferrante", "McCarthy", "Mantel", "Rushdie", "Lessing", "Dick", "Leckie", "Banks",
                       "Lahiri", "Pamuk", "Okorafor", "Jemisin", "Chiang", "Liu", "Tchaikovsky", "Wells", "Herbert",
                       "Asimov", "Clarke", "Bradbury", "Vonnegut", "Pynchon", "DeLillo", "Franzen", "Eggers", "Tartt",
                       "Zafón", "Eco", "Kundera", "Saramago", "Mahfouz", "Achebe", "Ngũgĩ", "Soyinka", "Coetzee",
                       "Gordimer", "Naipaul", "Walcott", "Heaney", "Yeats", "Joyce", "Beckett", "Wilde", "Shaw", "Swift"]
    static let tags = ["Fantasy", "Science Fiction", "Mystery", "Thriller", "Romance", "Historical", "Literary Fiction",
                       "Horror", "Biography", "History", "Philosophy", "Poetry", "Classics", "Young Adult", "Humor",
                       "Travel", "Science", "Essays", "Short Stories", "Graphic Novel", "Memoir", "Adventure",
                       "Dystopian", "Crime", "Politics", "Economics", "Psychology", "Art", "Music", "Cooking",
                       "Nature", "Religion", "War", "Mythology", "Drama", "Children", "Sports", "Technology", "Business", "Health"]
    static let words = ["the", "journey", "of", "a", "young", "woman", "who", "discovers", "secret", "beneath", "city",
                        "family", "war", "love", "betrayal", "memory", "time", "power", "truth", "lies", "and", "an",
                        "unlikely", "friendship", "across", "generations", "in", "world", "on", "brink", "collapse"]

    static func book(_ i: Int, _ rng: inout SplitMix) -> BookMetadata {
        func pick<T>(_ a: [T]) -> T { a[Int(rng.next() % UInt64(a.count))] }
        var title: String = switch rng.next() % 4 {
        case 0: "The \(pick(adjectives)) \(pick(nouns))"
        case 1: "\(pick(nouns)) of the \(pick(adjectives)) \(pick(nouns))"
        case 2: "\(pick(adjectives)) \(pick(nouns))s"
        default: "A \(pick(nouns)) in \(pick(adjectives)) \(pick(nouns))"
        }
        if i % 3 == 0 { title += " \(i)" }
        // ~2,000 distinct authors, Zipf-ish: low indexes are prolific.
        let authorIndex = Int(Double(rng.next() % 1_000_000) / 1_000_000 * Double(rng.next() % 2000 + 1))
        let name = "\(first[authorIndex % first.count]) \(last[(authorIndex / first.count + authorIndex) % last.count])"
        let coauthor = rng.next() % 20 == 0 ? [Person(name: "\(pick(first)) \(pick(last))")] : []
        let tagCount = Int(rng.next() % 3) + 1
        var t: Set<String> = []
        while t.count < tagCount { t.insert(pick(tags)) }
        let inSeries = rng.next() % 5 == 0
        return BookMetadata(
            title: title,
            authors: [Person(name: name)] + coauthor,
            language: "en",
            publisher: "Publisher \(rng.next() % 50)",
            description: (0..<20).map { _ in pick(words) }.joined(separator: " "),
            tags: t.sorted(),
            series: inSeries ? "\(pick(nouns)) Saga \(rng.next() % 300)" : nil,
            seriesIndex: inSeries ? Double(rng.next() % 8 + 1) : nil)
    }
}
