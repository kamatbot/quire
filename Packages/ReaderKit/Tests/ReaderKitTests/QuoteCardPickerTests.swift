// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Testing
@testable import ReaderKit

@MainActor @Suite(.serialized)
struct QuoteCardPickerTests {
    @Test func pageChoicesLeavePositionAndSelectionAlone() async throws {
        let body = "<p>The <em>open</em> <strong>sea</strong>. Another line.</p>" +
            "<p style=\"display:none\">Hidden text.</p><p style=\"visibility:hidden\">Invisible.</p>" +
            Fx.paragraphs(1, 30) + "<p>The very last page.</p>"
        let model = try await Harness(Fx.epub([("chapter.xhtml", Fx.xhtml(body))])).open()
        let position = model.position
        let page = await js(model, "return Reader.quoteText()")
        #expect(page.hasPrefix("The open sea. Another line."))
        #expect(!page.contains("Hidden text") && !page.contains("Invisible"))
        #expect(!page.contains("The very last page"))
        #expect(CardPassage.lines(in: page).prefix(2) == ["The open sea.", "Another line."])
        #expect(model.position == position)
        #expect(await js(model, "return String(getSelection().isCollapsed)") == "true")
        await model.next()
        let second = await js(model, "return Reader.quoteText()")
        #expect(!second.contains("The open sea"))
        #expect(second.contains(model.position.text.prefix(24)))
    }

    @Test func controlsTipOnlyAfterManualRevealAndOnceAcrossBooks() async throws {
        let h = try await Harness(Fx.novel())
        let model = try await h.open()
        model.chromeVisible = true
        #expect(!model.offerQuoteCard)
        model.chromeVisible = false
        model.toggleControlsFromPage()
        #expect(model.offerQuoteCard)
        model.markQuoteCardsSeen()
        model.toggleControlsFromPage()
        #expect(!model.offerQuoteCard)
        let reopened = try await h.open()
        reopened.toggleControlsFromPage()
        #expect(!reopened.offerQuoteCard)
    }

    @Test func privateNotesNeverBecomeCardChoices() throws {
        var row = LibraryAnnotation(id: "a", bookId: "b", type: "highlight", locator: "{}",
                                    note: "Private", bookTitle: "Book", bookAuthors: "Author")
        #expect(CardPassage(highlight: row) == nil)
        row.text = "  A favorite line.  "
        #expect(CardPassage(highlight: row)?.text == "A favorite line.")
        row.type = "note"
        #expect(CardPassage(highlight: row) == nil)
        row.type = "highlight"
        row.text = String(repeating: "📚", count: 300)
        let text = try #require(CardPassage(highlight: row)?.text)
        #expect(text == String(repeating: "📚", count: 279) + "…")
    }
}
