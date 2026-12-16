// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Testing
@testable import ReaderKit

@MainActor
struct ShareCardTests {
    @Test func quoteShareCardExcludesNoteByDefault() {
        let defaultCard = QuoteShareCard(
            quote: "We accept the love we think we deserve.",
            bookTitle: "The Perks of Being a Wallflower",
            authors: "Stephen Chbosky"
        )
        #expect(defaultCard.note == nil)

        let defaultPNG = ShareCardRenderer.renderPNG(defaultCard)
        #expect(defaultPNG != nil)

        let presentationWithoutNote = QuoteShareSupport.quoteCardPresentation(
            quote: "We accept the love we think we deserve.",
            bookTitle: "The Perks of Being a Wallflower",
            authors: "Stephen Chbosky",
            coverData: nil
        )
        #expect(presentationWithoutNote != nil)
        #expect(presentationWithoutNote?.pngData == defaultPNG)

        let presentationWithNote = QuoteShareSupport.quoteWithNoteImagePresentation(
            quote: "We accept the love we think we deserve.",
            bookTitle: "The Perks of Being a Wallflower",
            authors: "Stephen Chbosky",
            note: "PRIVATE_NOTE_NEVER_PUBLIC",
            coverData: nil
        )
        #expect(presentationWithNote != nil)
        #expect(presentationWithNote?.pngData != defaultPNG)
    }
}
