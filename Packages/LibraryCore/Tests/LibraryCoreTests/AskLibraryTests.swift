// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct AskLibraryTests {
    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }()

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private func makeThreeChapterEPUB(
        title: String,
        ch0: String,
        ch1: String,
        ch2: String
    ) -> [(String, Data)] {
        let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="uid">urn:uuid:\(UUID().uuidString)</dc:identifier>
                <dc:title>\(title)</dc:title>
                <dc:creator>Test Author</dc:creator>
              </metadata>
              <manifest>
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="c0" href="Text/c0.xhtml" media-type="application/xhtml+xml"/>
                <item id="c1" href="Text/c1.xhtml" media-type="application/xhtml+xml"/>
                <item id="c2" href="Text/c2.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="c0"/><itemref idref="c1"/><itemref idref="c2"/></spine>
            </package>
            """
        let nav = Fixtures.xhtml("""
            <nav xmlns:epub="http://www.idpf.org/2007/ops" epub:type="toc"><ol>
              <li><a href="Text/c0.xhtml">Arrival</a></li>
              <li><a href="Text/c1.xhtml">The Middle</a></li>
              <li><a href="Text/c2.xhtml">The Twist</a></li>
            </ol></nav>
            """)
        return [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Fixtures.container),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/nav.xhtml", nav),
            ("OEBPS/Text/c0.xhtml", Fixtures.xhtml("<p>\(ch0)</p>")),
            ("OEBPS/Text/c1.xhtml", Fixtures.xhtml("<p>\(ch1)</p>")),
            ("OEBPS/Text/c2.xhtml", Fixtures.xhtml("<p>\(ch2)</p>")),
        ]
    }

    private func importCustomEPUB(_ lib: Library, title: String, ch0: String, ch1: String, ch2: String) async throws -> String {
        let url = Fixtures.tempDir().appending(path: "\(UUID().uuidString).epub")
        try Fixtures.zip(makeThreeChapterEPUB(title: title, ch0: ch0, ch1: ch1, ch2: ch2), to: url)
        guard case .imported(let id) = await lib.importFiles([url]).first else {
            throw TestFailure(description: "import failed")
        }
        return id
    }

    @Test func strictSpoilerBoundariesAndSeparateNotes() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T12:00:00Z")

        let readBook = try await importCustomEPUB(
            lib,
            title: "Winter World",
            ch0: "Genly Ai arrived in Erhenrang with a quiet warning about the winter sky. Later in the palace garden he met Estraven.",
            ch1: "SpoilerTwo: Estraven secretly crossed the ice shelf during the exile.",
            ch2: "SpoilerThree: The hidden spaceship Zephyr landed at the final chapter."
        )
        let unreadBook = try await importCustomEPUB(
            lib,
            title: "Unread Mystery",
            ch0: "Detective Marlowe never opened this unread book yet.",
            ch1: "UnreadSecretOne",
            ch2: "UnreadSecretTwo"
        )

        // Read through chapter 0 only (progression 0.5 -> first half contains Genly Ai and Erhenrang,
        // NOT chapter 1's SpoilerTwo or chapter 2's Zephyr!).
        try await lib.setReadingState(readBook, locator: #"{"spineIndex":0,"progression":0.55}"#, progress: 0.2)

        // Add a personal note kept separate from book passages.
        _ = try await lib.addHighlight(
            bookId: readBook,
            locator: #"{"spine":0,"start":"0:0","end":"0:10"}"#,
            text: "quiet warning about the winter sky",
            note: "Personal reminder: Estraven seems cautious here."
        )

        // 1. Read-so-far term + separate note both found.
        let found = try await lib.askLibrary(question: "Who is Genly Ai in Erhenrang?", now: now, calendar: utc)
        let hasPassage = found.citations.contains { $0.sourceKind == .bookPassage && $0.bookId == readBook && $0.chapterTitle == "Arrival" }
        #expect(found.found == true)
        #expect(hasPassage)

        let estraven = try await lib.askLibrary(question: "Remind me about Estraven", now: now, calendar: utc)
        let hasPersonalNote = estraven.citations.contains { $0.sourceKind == .personalNote }
        let leakedSpoiler = estraven.citations.contains { $0.excerpt.contains("SpoilerTwo") }
        #expect(estraven.found == true)
        #expect(hasPersonalNote)
        // SpoilerTwo from unread chapter 1 MUST NOT appear!
        #expect(!estraven.body.contains("SpoilerTwo"))
        #expect(!leakedSpoiler)

        // 2. Term appearing ONLY in unread chapter 1 or 2 -> "I couldn’t find that".
        let spoiler1 = try await lib.askLibrary(question: "What about SpoilerTwo?", now: now, calendar: utc)
        #expect(spoiler1.found == false)
        #expect(spoiler1.headline == "I couldn’t find that")
        #expect(spoiler1.body == "I couldn’t find that in what you’ve read so far or in your notes.")
        #expect(spoiler1.citations.isEmpty)

        let spoiler2 = try await lib.askLibrary(question: "Where did Zephyr land?", now: now, calendar: utc)
        #expect(spoiler2.found == false)
        #expect(spoiler2.citations.isEmpty)

        // 3. Unread book NEVER leaks even its chapter 0!
        _ = unreadBook
        let unreadHit = try await lib.askLibrary(question: "Who is Marlowe?", now: now, calendar: utc)
        #expect(unreadHit.found == false)
        #expect(unreadHit.citations.isEmpty)

        for invalid in [#"{"spineIndex":99,"progression":1}"#, #"{"spineIndex":2,"progression":2}"#, "broken"] {
            try await lib.setReadingState(readBook, locator: invalid, progress: 0.7)
            let result = try await lib.askLibrary(question: "SpoilerTwo", now: now, calendar: utc)
            #expect(result.citations.isEmpty)
        }
    }

    @Test func structuredPresetsAndCrossBookCompare() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T12:00:00Z")

        let b1 = try await importCustomEPUB(
            lib,
            title: "Book Alpha",
            ch0: "Lanterns glowed along the harbor pier.",
            ch1: "Unseen Harbor Secret",
            ch2: "Ending Alpha"
        )
        let b2 = try await importCustomEPUB(
            lib,
            title: "Book Beta",
            ch0: "Lanterns flickered inside the mountain observatory.",
            ch1: "Unseen Mountain Secret",
            ch2: "Ending Beta"
        )
        let b3 = try await importCustomEPUB(
            lib,
            title: "Book Gamma",
            ch0: "Lanterns in a third book that should stay out of compare.",
            ch1: "Gamma Secret",
            ch2: "Ending Gamma"
        )

        try await lib.setReadingState(b1, locator: #"{"spineIndex":0,"progression":1.0}"#, progress: 0.35)
        try await lib.setReadingState(b2, locator: #"{"spineIndex":0,"progression":1.0}"#, progress: 0.35)
        try await lib.setReadingState(b3, locator: #"{"spineIndex":0,"progression":1.0}"#, progress: 0.35)

        // Add a note ~1 year ago for b1.
        let oneYearAgo = utc.date(byAdding: .year, value: -1, to: now)!.timeIntervalSince1970
        let oldNoteId = try await lib.addHighlight(bookId: b1, locator: #"{"spine":0,"start":"0:0","end":"0:8"}"#, text: "harbor pier", note: "Loved the quiet opening")
        try await lib.pool.write { db in
            try db.execute(sql: "UPDATE annotation SET createdAt = ? WHERE id = ?", arguments: [oneYearAgo, oldNoteId])
        }

        let yearAgoAnswer = try await lib.runStructuredAsk(.noteFromYearAgo, now: now, calendar: utc)
        let hasYearAgoNote = yearAgoAnswer.citations.contains { $0.sourceKind == .personalNote && $0.bookId == b1 }
        #expect(yearAgoAnswer.found == true)
        #expect(hasYearAgoNote)

        let shortAnswer = try await lib.runStructuredAsk(.shortUnfinished, now: now, calendar: utc)
        #expect(shortAnswer.found == true)
        #expect(shortAnswer.metadataOnly == true)

        let timeAnswer = try await lib.runStructuredAsk(.estimatedReadingTime, bookIds: [b1], now: now, calendar: utc)
        #expect(timeAnswer.found == true)
        #expect(timeAnswer.metadataOnly == true)
        #expect(timeAnswer.body.contains("Not enough reading session data"))

        let whatsNext = try await lib.runStructuredAsk(.whatsNext, now: now, calendar: utc)
        #expect(whatsNext.found == true)
        #expect(whatsNext.metadataOnly == true)

        // Compare two books strictly scopes to [b1, b2] and never leaks b3 or unread chapter 1.
        let compare = try await lib.runStructuredAsk(.compareTwoBooks, bookIds: [b1, b2], queryText: "Compare lanterns", now: now, calendar: utc)
        #expect(compare.found == true)
        #expect(Set(compare.citations.map(\.bookId)) == [b1, b2])
        #expect(!compare.body.contains("Book Gamma"))
        #expect(!compare.body.contains("Unseen Harbor Secret"))
        #expect(!compare.body.contains("Unseen Mountain Secret"))
    }
}
