// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct FormatMigrationTests {
    /// A library created before v7 (format CHECK admits only epub/pdf) keeps its rows, cascades, indexes and FTS rowids.
    @Test func v7WidensTheFormatCheckKeepingData() throws {
        let queue = try DatabaseQueue()
        try Library.migrator.migrate(queue, upTo: "v6-review")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO book (id, title, sortTitle, format, fileSHA, fileSize, addedAt, hlc) VALUES ('b1', 'T', 't', 'epub', 'aa', 1, 0, 'h');
                INSERT INTO readingState (bookId, locator, progress, updatedAt, hlc) VALUES ('b1', 'l', 0.5, 0, 'h');
                INSERT INTO bookSearch (rowid, title) SELECT rowid, title FROM book;
                """)
            #expect(throws: (any Error).self) { try db.execute(sql: "UPDATE book SET format = 'cbz'") }
        }
        try Library.migrator.migrate(queue)
        try queue.write { db in
            try db.execute(sql: "UPDATE book SET format = 'cbz'")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM readingState") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM bookSearch WHERE bookSearch MATCH 't' AND rowid = (SELECT rowid FROM book)") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type = 'index' AND tbl_name = 'book'") ?? 0 >= 12)
        }
    }
}

@Suite struct CBZTests {
    static func make(_ entries: [(String, Data)], name: String = "Saga 01.cbz") throws -> URL {
        let url = Fixtures.tempDir().appending(path: name)
        try Fixtures.zip(entries, to: url)
        return url
    }

    static let comicInfo = Data("""
        <?xml version="1.0"?><ComicInfo><Title>Chapter One</Title><Series>Saga</Series><Number>1</Number>
        <Writer>Brian K. Vaughan, Fiona Staples</Writer><Summary>Lovers on the run.</Summary><Publisher>Image</Publisher>
        <Year>2012</Year><LanguageISO>en</LanguageISO><Genre>Sci-Fi</Genre><Tags>Space, Family</Tags></ComicInfo>
        """.utf8)

    @Test func naturalOrderAndIgnoredEntries() throws {
        let pages = (0..<3).map { Fixtures.png(seed: $0) }
        let url = try Self.make([
            ("__MACOSX/pages/1.jpg", Data("junk".utf8)), ("pages/.hidden.png", Data("junk".utf8)),
            ("pages/10.png", pages[2]), ("pages/2.png", pages[1]), ("pages/1.png", pages[0]), ("pages/notes.txt", Data("x".utf8)),
        ])
        let cbz = try CBZ(url: url)
        #expect(cbz.manifest.spine.map(\.href) == ["pages/0001.html", "pages/0002.html", "pages/0003.html"])
        #expect(cbz.manifest.coverHref == "pages/1.png")
        #expect(cbz.manifest.toc.isEmpty)
        #expect(try cbz.coverData() == pages[0])
        #expect(cbz.metadata.title == "Saga 01")
        #expect(try cbz.data(forHref: "pages/10.png") == pages[2])
        let html = String(decoding: try cbz.data(forHref: "pages/0003.html"), as: UTF8.self)
        #expect(html.contains("../pages/10.png") && html.contains("object-fit:contain"))
        #expect(throws: EPUBError.self) { try cbz.data(forHref: "__MACOSX/pages/1.jpg") }
    }

    @Test func comicInfoMetadata() throws {
        let cbz = try CBZ(url: Self.make([("ComicInfo.xml", Self.comicInfo), ("a.png", Fixtures.png())]))
        let m = cbz.metadata
        #expect(m.title == "Chapter One" && m.series == "Saga" && m.seriesIndex == 1)
        #expect(m.authors.map(\.name) == ["Brian K. Vaughan", "Fiona Staples"])
        #expect(m.description == "Lovers on the run." && m.publisher == "Image" && m.publishedDate == "2012" && m.language == "en")
        #expect(m.tags == ["Sci-Fi", "Space", "Family"])
    }

    @Test func importsAsCBZ() async throws {
        let url = try Self.make([("2.png", Fixtures.png(seed: 2)), ("1.png", Fixtures.png(seed: 1)), ("10.png", Fixtures.png(seed: 3))])
        let library = try Library(root: Fixtures.tempDir().appending(path: "Lib"))
        let r = await library.importFiles([url])
        guard case .imported(let id) = r.first else { Issue.record("import failed: \(r)"); return }
        let book = try #require(try await library.books(.init()).first { $0.id == id })
        #expect(book.format == .cbz)
        #expect(book.coverSHA != nil)
        #expect(try await library.manifest(of: id)?.spine.count == 3)
        #expect(try await library.fileURL(of: id)?.pathExtension == "cbz")
        #expect(try await library.chapterTexts(of: id) == ["", "", ""])
    }

    @Test func rejectsZipWithoutImagesOrContainer() async throws {
        let url = try Self.make([("readme.txt", Data("hi".utf8))], name: "x.zip")
        #expect(throws: (any Error).self) { try CBZ(url: url) }
        let library = try Library(root: Fixtures.tempDir().appending(path: "Lib"))
        guard case .failed = await library.importFiles([url])[0] else { Issue.record("imported"); return }
    }

    @Test func mobiHeaderRoutesToMOBIPath() async throws {
        var head = Data(count: 80)
        head.replaceSubrange(60..<68, with: Data("BOOKMOBI".utf8))
        let url = Fixtures.tempDir().appending(path: "b.mobi")
        try head.write(to: url)
        #expect(MOBIBook.isMOBI(head))
        #expect(try Library.sniff(url) == .mobi)
        let library = try Library(root: Fixtures.tempDir().appending(path: "Lib"))
        guard case .failed = await library.importFiles([url])[0] else { Issue.record("imported a fake MOBI"); return }
    }
}
