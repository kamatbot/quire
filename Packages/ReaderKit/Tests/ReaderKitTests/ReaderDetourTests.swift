// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Testing
@testable import ReaderKit

@Suite
@MainActor
struct ReaderDetourTests {

    // MARK: - 1. ReaderNavigationBridge Queue / Consume Semantics

    @Test func navigationBridgeQueuesConsumesAndIsolatesByBook() {
        let bridge = ReaderNavigationBridge()
        let r1 = ReaderJumpRequest(bookId: "book-1", locatorJSON: #"{"spineIndex":1,"progression":0.25}"#, searchFallback: "lighthouse", isDetour: true)
        let r2 = ReaderJumpRequest(bookId: "book-2", locatorJSON: #"{"spineIndex":0,"progression":0.5}"#, searchFallback: nil, isDetour: false)
        let r1Updated = ReaderJumpRequest(bookId: "book-1", locatorJSON: #"{"spineIndex":2,"progression":0.75}"#, searchFallback: "harbor", isDetour: true)

        bridge.queue(r1)
        bridge.queue(r2)
        #expect(bridge.revision == 2)

        // Latest request for the same book replaces the previous queued request.
        bridge.queue(r1Updated)
        #expect(bridge.revision == 3)

        #expect(bridge.consume(for: "book-1") == r1Updated)
        // Consume removes the entry so a second consume returns nil.
        #expect(bridge.consume(for: "book-1") == nil)
        // Other books remain unaffected.
        #expect(bridge.consume(for: "book-2") == r2)
        #expect(bridge.consume(for: "book-2") == nil)
    }

    @Test func navigationBridgeSharedReceivesDetourNotification() {
        ReaderNavigationBridge.shared.clear()
        defer { ReaderNavigationBridge.shared.clear() }

        NotificationCenter.default.post(
            name: ReaderNavigationBridge.requestNotificationName,
            object: nil,
            userInfo: [
                "bookId": "notif-book",
                "locator": #"{"spineIndex":1,"progression":0.4}"#,
                "searchFallback": "salt marsh",
            ]
        )

        let consumed = ReaderNavigationBridge.shared.consume(for: "notif-book")
        #expect(consumed == ReaderJumpRequest(
            bookId: "notif-book",
            locatorJSON: #"{"spineIndex":1,"progression":0.4}"#,
            searchFallback: "salt marsh",
            isDetour: true
        ))
    }

    // MARK: - 2. ReversibleDetourState Capture, Chained Detours, Restore & Commit

    @Test func reversibleDetourStatePreservesOriginalAnchorAcrossChainedDetours() {
        let original = Locator(spineIndex: 3, progression: 0.42, anchor: "0/4:18")
        let token = ReturnToken(
            bookId: "b1",
            spineIndex: 3,
            progression: 0.42,
            anchor: "0/4:18",
            progress: 0.55,
            chapterTitle: "Chapter 4",
            chapterCount: 8
        )
        let intermediate = Locator(spineIndex: 1, progression: 0.1, anchor: "0/1:0")

        var state = ReversibleDetourState()
        #expect(!state.isActive)
        #expect(!state.shouldSuppressProgressWrites)

        state.beginDetour(returnLocator: original, returnToken: token, source: .companion, label: "Book Passage")
        #expect(state.isActive)
        #expect(state.shouldSuppressProgressWrites)
        #expect(state.returnLocator == original)
        #expect(state.returnToken == token)

        // Entering a second detour (e.g. tapping a highlight while already detouring) must keep the original anchor.
        state.beginDetour(returnLocator: intermediate, returnToken: nil, source: .annotation, label: "Highlight")
        #expect(state.isActive)
        #expect(state.shouldSuppressProgressWrites)
        #expect(state.returnLocator == original)
        #expect(state.returnToken == token)
        #expect(state.source == .annotation)

        let restored = state.restoreSavedPlace()
        #expect(restored == original)
        #expect(!state.isActive)
        #expect(!state.shouldSuppressProgressWrites)
        #expect(state.returnLocator == nil)
    }

    @Test func reversibleDetourStateCommitExitsWithoutReturning() {
        let original = Locator(spineIndex: 0, progression: 0.2, anchor: nil)
        var state = ReversibleDetourState()
        state.beginDetour(returnLocator: original, source: .externalJump, label: "Saved Place")
        #expect(state.shouldSuppressProgressWrites)

        state.commitDetourAsNewPlace()
        #expect(!state.isActive)
        #expect(!state.shouldSuppressProgressWrites)
        #expect(state.returnLocator == nil)
    }

    // MARK: - 3. Broken Locator Detection & Search Fallback Query Extraction

    @Test func brokenLocatorDetectionRejectsMalformedAndOutOfBoundsLocators() {
        #expect(ReversibleDetourState.resolveLocator("", spineCount: 3) == nil)
        #expect(ReversibleDetourState.resolveLocator("not-json", spineCount: 3) == nil)
        #expect(ReversibleDetourState.resolveLocator("{}", spineCount: 3) == nil)
        #expect(ReversibleDetourState.resolveLocator(#"{"spineIndex":-1,"progression":0.5}"#, spineCount: 3) == nil)
        #expect(ReversibleDetourState.resolveLocator(#"{"spineIndex":3,"progression":0.5}"#, spineCount: 3) == nil)
        #expect(ReversibleDetourState.resolveLocator(#"{"spine":5,"start":"0/1:0","end":"0/1:5"}"#, spineCount: 3) == nil)

        // Valid Locator, AskLibrary chapter locator, and Annotation.Location resolve accurately.
        #expect(ReversibleDetourState.resolveLocator(#"{"spineIndex":2,"progression":0.6,"anchor":"0/2:10"}"#, spineCount: 3)
                == Locator(spineIndex: 2, progression: 0.6, anchor: "0/2:10"))
        #expect(ReversibleDetourState.resolveLocator(#"{"spineIndex":1}"#, spineCount: 3)
                == Locator(spineIndex: 1, progression: 0, anchor: nil))
        #expect(ReversibleDetourState.resolveLocator(#"{"spine":1,"start":"0/3:4","end":"0/3:20"}"#, spineCount: 3)
                == Locator(spineIndex: 1, progression: 0, anchor: "0/3:4"))
    }

    @Test func brokenLocatorRequestExtractsTrimmedSearchFallbackKeywords() {
        let request = ReaderJumpRequest(
            bookId: "b1",
            locatorJSON: #"{"spineIndex":99,"progression":0.5}"#,
            searchFallback: #"  …“she watched the lighthouse beam sweep across the dark harbor before dawn”…  "#,
            isDetour: true
        )
        let resolved = ReversibleDetourState.resolveRequest(request, spineCount: 3)
        guard case .brokenLocator(let query) = resolved else {
            Issue.record("Expected brokenLocator fallback")
            return
        }
        #expect(query == "she watched the lighthouse beam sweep")
        #expect(!query.contains("…"))
        #expect(!query.contains("“"))

        // Short queries stay intact and match BookSearch directly.
        let shortQuery = ReversibleDetourState.extractSearchFallbackQuery(from: "  iron lantern  ")
        #expect(shortQuery == "iron lantern")
        let hits = BookSearch.search(query, in: ["Earlier text. She watched the lighthouse beam sweep across the dark harbor before dawn."])
        #expect(hits.count == 1)
    }

    // MARK: - 4. Quote-Only Share Redaction of Private Notes

    @Test func quoteShareRedactsPrivateNoteByDefault() {
        let secretNote = "PRIVATE_DO_NOT_SHARE_MY_THERAPY_THOUGHT"
        let quote = "The harbor bell rang twice before midnight."

        let textShare = QuoteShareSupport.quoteOnlyShareText(
            quote: quote,
            bookTitle: "Saltwater Almanac",
            authors: "M. Vance"
        )
        #expect(textShare.contains(quote))
        #expect(!textShare.contains(secretNote))

        let defaultCard = QuoteShareCard(
            quote: quote,
            bookTitle: "Saltwater Almanac",
            authors: "M. Vance"
        )
        #expect(defaultCard.note == nil)
    }

    // MARK: - 5. End-to-End ReaderKit Detour, Fallback, Annotation & Ask Book Flows

    @Test func bridgeDetourOnOpenPreservesSavedProgressAndRestoresCleanly() async throws {
        ReaderNavigationBridge.shared.clear()
        defer { ReaderNavigationBridge.shared.clear() }

        let h = try await Harness(Fx.novel())
        let saved = Locator(spineIndex: 1, progression: 0.4, anchor: nil)
        try await h.library.setReadingState(h.bookId, locator: saved.json, progress: 0.45)

        ReaderNavigationBridge.shared.queue(ReaderJumpRequest(
            bookId: h.bookId,
            locatorJSON: Locator(spineIndex: 0, progression: 0.1, anchor: nil).json,
            searchFallback: nil,
            isDetour: true
        ))

        let m = try await h.open()
        #expect(m.spineIndex == 0)
        #expect(m.detourState.isActive)
        #expect(m.detourState.returnLocator == saved)

        // Turning pages during the detour must NOT overwrite readingState.
        await m.next()
        await m.flush()
        #expect(Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 3) == saved)

        // Returning to saved place restores the original chapter and resumes normal saving.
        await m.returnFromDetour()
        #expect(!m.detourState.isActive)
        #expect(m.spineIndex == 1)
        await m.flush()
        #expect(Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 3) == saved)

        await m.next()
        await m.flush()
        #expect(Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 3) != saved)
    }

    @Test func bridgeBrokenLocatorOpensAtSavedPlaceAndTriggersSearchFallback() async throws {
        ReaderNavigationBridge.shared.clear()
        defer { ReaderNavigationBridge.shared.clear() }

        let ch1 = Fx.xhtml("<p>Opening harbor scene.</p>" + Fx.paragraphs(1, 10))
        let ch2 = Fx.xhtml("<p>The brass astrolabe gleamed in the lantern room.</p>" + Fx.paragraphs(2, 10))
        let h = try await Harness(Fx.epub([("ch1.xhtml", ch1), ("ch2.xhtml", ch2)]))
        let saved = Locator(spineIndex: 0, progression: 0.25, anchor: nil)
        try await h.library.setReadingState(h.bookId, locator: saved.json, progress: 0.25)

        ReaderNavigationBridge.shared.queue(ReaderJumpRequest(
            bookId: h.bookId,
            locatorJSON: "corrupted-locator-payload",
            searchFallback: "…“brass astrolabe gleamed in the lantern room”…",
            isDetour: true
        ))

        let m = try await h.open()
        #expect(m.spineIndex == 0)
        #expect(m.detourState.isActive)
        #expect(m.detourState.brokenLocatorFallback)
        #expect(m.pendingSearchFallbackQuery == "brass astrolabe gleamed in the lantern")
        #expect(m.brokenLocatorNotice == "Original location couldn’t be matched — searching nearby text")
        #expect(m.brokenLocatorSearchTrigger == 1)

        // Picking a search hit jumps while still preserving saved readingState.
        let hits = BookSearch.search(m.pendingSearchFallbackQuery ?? "", in: await m.chapterTexts())
        let firstHit = try #require(hits.first)
        await m.go(to: firstHit, query: m.pendingSearchFallbackQuery ?? "")
        #expect(m.spineIndex == 1)
        await m.flush()
        #expect(Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 2) == saved)

        await m.returnFromDetour()
        #expect(m.spineIndex == 0)
        #expect(!m.detourState.isActive)
    }

    @Test func annotationUpdateAndJumpDetourPreserveSavedProgress() async throws {
        let h = try await Harness(Fx.novel())
        let saved = Locator(spineIndex: 2, progression: 0.2, anchor: nil)
        try await h.library.setReadingState(h.bookId, locator: saved.json, progress: 0.8)

        let annId = try await h.library.addHighlight(
            bookId: h.bookId,
            locator: Annotation.Location(spine: 0, start: "0/0/1:0", end: "0/0/1:10").json,
            text: "Highlighted opening line",
            color: "yellow",
            note: "Initial note"
        )

        let m = try await h.open()
        #expect(await waitUntil { !m.annotations.isEmpty })
        #expect(m.spineIndex == 2)

        // Edit note via AnnotationEditorState -> saveAnnotation -> library.updateAnnotation.
        let initialColor = HighlightColor.yellow
        await m.saveAnnotation(AnnotationEditorState(
            id: annId,
            existingId: annId,
            selection: nil,
            text: "Highlighted opening line",
            color: .blue,
            note: "Updated private note",
            initialColor: initialColor,
            initialNote: "Initial note"
        ))
        let updated = try #require(m.annotations.first(where: { $0.id == annId }))
        #expect(updated.note == "Updated private note")
        #expect(updated.color == "blue")

        // Jumping to the annotation activates reversible detour and leaves readingLocator intact.
        await m.jump(to: updated)
        #expect(m.spineIndex == 0)
        #expect(m.detourState.isActive)
        await m.flush()
        #expect(Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 3) == saved)

        await m.returnFromDetour()
        #expect(m.spineIndex == 2)
        #expect(!m.detourState.isActive)
    }

    @Test func companionAskBookReturnsNoSpoilerCitationsAndPreviewsViaDetour() async throws {
        let ch1 = Fx.xhtml("<p>Mara met Tomas at the stone jetty before noon.</p>" + Fx.paragraphs(1, 8))
        let ch2 = Fx.xhtml("<p>Tomas hid the silver compass beneath the floorboards.</p>" + Fx.paragraphs(2, 8))
        let ch3 = Fx.xhtml("<p>SPOILER_CHAPTER_THREE Mara sailed away with the crown.</p>" + Fx.paragraphs(3, 8))
        let h = try await Harness(Fx.epub([("ch1.xhtml", ch1), ("ch2.xhtml", ch2), ("ch3.xhtml", ch3)]))

        // Saved progress is in chapter 2; chapter 3 is unread.
        let saved = Locator(spineIndex: 1, progression: 0.9, anchor: nil)
        try await h.library.setReadingState(h.bookId, locator: saved.json, progress: 0.65)
        _ = try await h.library.addHighlight(
            bookId: h.bookId,
            locator: Annotation.Location(spine: 0, start: "0/0:0", end: "0/0:10").json,
            text: "Mara met Tomas at the stone jetty",
            color: "yellow",
            note: "Check Tomas motive at the jetty"
        )

        let m = try await h.open()
        let companion = CompanionModel()
        companion.attach(m)
        companion.isPresented = true

        // Ask about read-so-far character/place -> returns Personal Note + Book Passage citations.
        await companion.askBook("Tomas jetty")
        let answer = try #require(companion.askBookAnswer)
        #expect(answer.found)
        #expect(answer.citations.contains(where: { $0.sourceKind == .personalNote }))
        #expect(answer.citations.contains(where: { $0.sourceKind == .bookPassage }))

        // Previewing a citation jumps via reversible detour and closes the companion cleanly.
        let passage = try #require(answer.citations.first(where: { $0.sourceKind == .personalNote }))
        await companion.previewCitation(passage)
        #expect(!companion.isPresented)
        #expect(m.detourState.isActive)
        #expect(m.spineIndex == 0)
        await m.flush()
        #expect(Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 3) == saved)

        // Unread chapter 3 content must NEVER appear.
        await companion.askBook("SPOILER_CHAPTER_THREE")
        let spoilerAnswer = try #require(companion.askBookAnswer)
        #expect(!spoilerAnswer.found)
        #expect(spoilerAnswer.citations.isEmpty)

        // Returning restores chapter 2.
        await companion.returnFromDetour()
        #expect(m.spineIndex == 1)
        #expect(!m.detourState.isActive)
    }
}
