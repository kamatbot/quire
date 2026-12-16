// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import PDFKit
import Testing
@testable import ReaderKit

@Suite
struct HoldYourPlaceTests {

    // MARK: - 1. Cursor clamping & same-spine text truncation

    @Test func previewCursorClampsBySourceOrderNotPercentAlone() {
        let token = ReturnToken(
            bookId: "b1",
            spineIndex: 2,
            progression: 0.42,
            anchor: "0/3:120",
            progress: 0.50,
            chapterTitle: "Chapter 3",
            chapterCount: 5
        )
        // Same spine, later progression -> clamped to 0.42
        let laterSameSpine = PreviewCursor(spineIndex: 2, progression: 0.90).clamped(to: token)
        #expect(laterSameSpine == PreviewCursor(spineIndex: 2, progression: 0.42))

        // Later spine -> clamped to boundary
        let laterSpine = PreviewCursor(spineIndex: 4, progression: 0.10).clamped(to: token)
        #expect(laterSpine == token.boundary)

        // Earlier spine with high progression -> preserved
        let earlierSpine = PreviewCursor(spineIndex: 1, progression: 0.95).clamped(to: token)
        #expect(earlierSpine == PreviewCursor(spineIndex: 1, progression: 0.95))

        // Negative spine or NaN progression -> safely normalized
        let weird = PreviewCursor(spineIndex: -3, progression: .nan).clamped(to: token)
        #expect(weird == PreviewCursor(spineIndex: 0, progression: 0))
    }

    @Test func sameSpineEarlierCursorStrictlyTruncatesTextWithZeroTextAfterCursor() {
        let chapters = [
            "Chapter one opens at the salt marsh.",
            "Mara checked the tide gauge before noon. AFTER_CURSOR_SECRET_TOKEN the tower collapsed at dusk.",
            "Chapter three should never appear."
        ]
        let cut = Double(chapters[1].range(of: "AFTER_CURSOR_SECRET_TOKEN")!.lowerBound.utf16Offset(in: chapters[1]))
            / Double(chapters[1].count)
        let cursor = PreviewCursor(spineIndex: 1, progression: cut)

        let read = LookBackFilter.readUpToCursor(chapters: chapters, cursor: cursor)
        #expect(read.count == 2)
        #expect(read[0] == chapters[0])
        #expect(read[1].contains("Mara checked the tide gauge"))
        #expect(!read.joined(separator: "\n").contains("AFTER_CURSOR_SECRET_TOKEN"))
        #expect(!read.joined(separator: "\n").contains("Chapter three"))

        // Partial-chapter summary on the cursor's own spine (spine 1) MUST be rejected; only spine < 1 is allowed.
        let unsafeSameSpineStory = LookBackFilter.buildStory(
            read: read,
            cursor: cursor,
            chapterLabel: "Chapter 2",
            highlightSnippet: nil,
            priorChapterSummary: (spine: 1, chapterLabel: "Chapter 2", summary: "LEAKED_CHAPTER_2_ENDING")
        )
        #expect(unsafeSameSpineStory.priorChapterSummary == nil)
        #expect(!unsafeSameSpineStory.excerpt.contains("AFTER_CURSOR_SECRET_TOKEN"))
        #expect(!unsafeSameSpineStory.peekPassage.contains("AFTER_CURSOR_SECRET_TOKEN"))

        let safeEarlierStory = LookBackFilter.buildStory(
            read: read,
            cursor: cursor,
            chapterLabel: "Chapter 2",
            highlightSnippet: nil,
            priorChapterSummary: (spine: 0, chapterLabel: "Chapter 1", summary: "Mara arrived at the marsh.")
        )
        #expect(safeEarlierStory.priorChapterSummary?.chapterLabel == "Chapter 1")
        #expect(safeEarlierStory.priorChapterSummary?.summary == "Mara arrived at the marsh.")
    }

    // MARK: - 2. MomentStop generation, prioritization & clustering

    @Test func momentStopBuilderPrioritizesHighlightsAndBoundaryAndClustersCloseStops() {
        let token = ReturnToken(
            bookId: "b1",
            spineIndex: 6,
            progression: 0.42,
            anchor: "0/5:100",
            progress: 0.642,
            chapterTitle: "Chapter 7",
            chapterCount: 10
        )
        let lengths = Array(repeating: Int64(1000), count: 10)
        let tocRows: [TOCRow] = (0..<10).map {
            TOCRow(id: $0, title: "Chapter \($0 + 1)", depth: 0, spineIndex: $0, fragment: nil)
        }
        func bookmark(_ id: String, spine: Int, progression: Double, anchor: String?) -> Annotation {
            Annotation(id: id, bookId: "b1", type: "bookmark",
                       locator: Locator(spineIndex: spine, progression: progression, anchor: anchor).json,
                       text: "Mark \(id)", createdAt: 100)
        }
        let annotations: [Annotation] = [
            bookmark("early", spine: 2, progression: 0.5, anchor: "0/1:10"),
            bookmark("same-spine-before", spine: 6, progression: 0.1, anchor: "0/2:0"),
            // After the held anchor in the held chapter, and in a later chapter -> MUST be excluded
            bookmark("same-spine-after", spine: 6, progression: 0.9, anchor: "0/9:0"),
            bookmark("future-spine", spine: 8, progression: 0.1, anchor: "0/1:0"),
            // Highlights have no position inside the chapter, so they are never stops.
            Annotation(id: "hl", bookId: "b1", type: "highlight",
                       locator: Annotation.Location(spine: 2, start: "0/1:10", end: "0/1:40").json,
                       text: "The brass lens held a ring of salt.", createdAt: 100)
        ]

        let stops = MomentStopBuilder.build(
            token: token,
            lengths: lengths,
            tocRows: tocRows,
            annotations: annotations,
            maxStops: 6
        )

        #expect(stops.count <= 6)
        #expect(stops.count >= 4)
        #expect(stops.last?.kind == .boundary)
        #expect(stops.last?.label == "Held at 64%")
        #expect(stops.allSatisfy { $0.cursor <= token.boundary })
        // Monotonically increasing
        #expect(zip(stops, stops.dropFirst()).allSatisfy { $0.cursor <= $1.cursor })
        #expect(stops.contains(where: { $0.id == "ann-early" }))
        #expect(!stops.contains(where: { $0.id == "ann-same-spine-after" }))
        #expect(!stops.contains(where: { $0.id == "ann-future-spine" }))
        #expect(!stops.contains(where: { $0.id == "ann-hl" }))
    }

    // MARK: - 3. People & Places lens filtering

    @Test func cacheAtOrAfterTheCursorChapterIsNeverUsed() {
        let chapters = [
            "Mara reached Salt Harbor in the fog. Old Teo kept the Beacon.",
            "Old Teo warned Mara about Sunken Pier. AFTER_CUTOFF Mara betrayed them at Obsidian Spire."
        ]
        let cut = Double(chapters[1].range(of: "AFTER_CUTOFF")!.lowerBound.utf16Offset(in: chapters[1]))
            / Double(chapters[1].count)
        let cursor = PreviewCursor(spineIndex: 1, progression: cut)
        let read = LookBackFilter.readUpToCursor(chapters: chapters, cursor: cursor)
        let cards = [XRayCard(name: "Mara", role: "Traitor", summary: "SPOILER: betrays everyone.")]
        let places = [MapPlace(name: "Salt Harbor", kind: "city", summary: "SPOILER harbor.", near: "Obsidian Spire", direction: "north")]

        // Cache for the cursor's own chapter (and later): ignored, text fallback only.
        for spine in [1, 2] {
            #expect(LookBackFilter.filterPlaces(read: read, cachedPlaces: (spine, places), cursor: cursor).isEmpty)
            let people = LookBackFilter.filterPeople(read: read, cachedCards: (spine, cards), cursor: cursor,
                                                     portraits: ["Mara": URL(filePath: "/p.png")], excludedPlaceNames: [])
            #expect(people.allSatisfy { !$0.isFromCache && $0.portraitURL == nil && !$0.summary.contains("SPOILER") })
        }

        // Cache from an earlier chapter: used, and a `near` that isn't read yet is stripped.
        let earlyPlaces = LookBackFilter.filterPlaces(read: read, cachedPlaces: (0, places), cursor: cursor)
        #expect(earlyPlaces.map(\.place.name) == ["Salt Harbor"])
        #expect(earlyPlaces[0].place.near.isEmpty)
        let early = LookBackFilter.filterPeople(read: read, cachedCards: (0, cards), cursor: cursor, portraits: [:], excludedPlaceNames: [])
        #expect(early.first(where: { $0.name == "Mara" })?.isFromCache == true)
    }

    @Test func computeSnapshotReadsOnlyCachesStrictlyBeforeTheCursorChapter() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let companion = Companion(bookId: "b", cacheRoot: root)
        try FileManager.default.createDirectory(at: companion.cacheDir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        // Seeded at the cursor's chapter (1) and after it: both hold spoilers.
        for spine in [1, 2] {
            try enc.encode([XRayCard(name: "Mara", role: "SPOILER", summary: "SPOILER")]).write(to: companion.cacheDir.appending(path: "xray-\(spine).json"))
            try enc.encode([MapPlace(name: "Salt Harbor", kind: "city", summary: "SPOILER", near: "", direction: "")]).write(to: companion.cacheDir.appending(path: "map-\(spine).json"))
        }
        let chapters = ["Mara reached Salt Harbor. Mara waved. Mara left.", "Mara returned to Salt Harbor. Mara slept."]
        let stop = MomentStop(id: "s", cursor: PreviewCursor(spineIndex: 1, progression: 1), overallProgress: 1, label: "L", shortLabel: "L", detail: nil, kind: .boundary, highlightText: nil)
        let snap = try await LookBackModel.computeSnapshot(
            bookId: "b", requestID: 1, stop: stop, cursor: stop.cursor,
            chapters: chapters, tocRows: [], companion: companion
        )
        #expect(snap.places.isEmpty)
        #expect(snap.people.allSatisfy { !$0.isFromCache && $0.role != "SPOILER" })
    }

    @Test func peopleFallbackExtractsRecurringCapitalizedNamesWhenCacheUnavailable() {
        let chapters = [
            "Master Vaelen met Kael at dawn. Kael handed Master Vaelen the ledger. Later Kael and Master Vaelen left."
        ]
        let cursor = PreviewCursor(spineIndex: 0, progression: 1.0)
        let people = LookBackFilter.filterPeople(
            read: chapters,
            cachedCards: nil,
            cursor: cursor,
            portraits: [:],
            excludedPlaceNames: []
        )
        let names = Set(people.map(\.name))
        #expect(names.contains("Kael"))
        #expect(names.contains("Master Vaelen"))
    }

    // MARK: - 4. Out-of-order async request cancellation discards stale results

    @MainActor @Test func outOfOrderAsyncRequestDiscardsStaleResults() async {
        let token = ReturnToken(
            bookId: "book-a",
            spineIndex: 3,
            progression: 0.5,
            anchor: nil,
            progress: 0.5,
            chapterTitle: "Chapter 4",
            chapterCount: 5
        )
        let stops = [
            MomentStop(id: "s1", cursor: PreviewCursor(spineIndex: 0, progression: 0.2), overallProgress: 0.1, label: "Stop 1", shortLabel: "Stop 1", detail: nil, kind: .chapter, highlightText: nil),
            MomentStop(id: "s2", cursor: PreviewCursor(spineIndex: 1, progression: 0.5), overallProgress: 0.3, label: "Stop 2", shortLabel: "Stop 2", detail: nil, kind: .chapter, highlightText: nil),
            MomentStop(id: "boundary", cursor: token.boundary, overallProgress: 0.5, label: "Held at 50%", shortLabel: "Held at 50%", detail: nil, kind: .boundary, highlightText: nil)
        ]

        actor Gate {
            private var continuations: [String: CheckedContinuation<Void, Never>] = [:]
            private var arrived: Set<String> = []

            func wait(for id: String) async {
                if arrived.remove(id) != nil { return }
                await withCheckedContinuation { cont in
                    continuations[id] = cont
                }
            }

            func release(_ id: String) {
                if let cont = continuations.removeValue(forKey: id) {
                    cont.resume()
                } else {
                    arrived.insert(id)
                }
            }
        }

        let gate = Gate()
        let model = LookBackModel(token: token, bookTitle: "Test", stops: stops) { bookId, reqID, stop, cursor in
            await gate.wait(for: stop.id)
            return LookBackSnapshot(
                bookId: bookId,
                requestID: reqID,
                cursor: cursor,
                stopLabel: stop.shortLabel,
                story: StorySnapshot(chapterLabel: stop.label, excerpt: "Excerpt for \(stop.id)", peekPassage: "Peek for \(stop.id)", priorChapterSummary: nil, isAvailable: true),
                people: [],
                places: []
            )
        }

        // Initial selection is s2 (reqID = 1). Switch to s1 (reqID = 2).
        model.selectStop(id: "s1")
        // Complete s1 (reqID = 2) first.
        await gate.release("s1")
        for _ in 0..<80 where model.snapshot == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.snapshot?.stopLabel == "Stop 1")
        #expect(model.snapshot?.requestID == 2)

        // Now allow the stale s2 (reqID = 1) request to finish out of order; it MUST be discarded.
        await gate.release("s2")
        for _ in 0..<10 {
            await Task.yield()
        }

        #expect(model.selectedStopID == "s1")
        #expect(model.snapshot?.stopLabel == "Stop 1")
        #expect(model.snapshot?.story.excerpt == "Excerpt for s1")
        #expect(model.snapshot?.requestID == 2)
    }

    // MARK: - 5. PDF look-back bounds never mutate PDFReaderModel.pageIndex

    @MainActor @Test func pdfLookBackBoundsNeverMutateModelPageIndex() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "QuirePDFLookBack-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let library = try Library(root: dir.appending(path: "lib"))

        let doc = PDFDocument()
        for idx in 0..<5 {
            let page = PDFPage()
            doc.insert(page, at: idx)
        }

        let heldLocator = Locator(spineIndex: 3, progression: 0).json
        let model = PDFReaderModel(library: library, bookId: "pdf-1", document: doc, title: "Manual", saved: heldLocator)
        #expect(model.pageIndex == 3)

        var state = PDFLookBackState(heldPageIndex: model.pageIndex, pageCount: model.pageCount)
        #expect(state.safePageIndices == 0..<3)
        #expect(state.selectedPageIndex == 2)

        // Attempting to jump past heldPageIndex is strictly clamped to 0..<3
        state.selectPage(4)
        #expect(state.selectedPageIndex == 2)
        state.selectPage(-10)
        #expect(state.selectedPageIndex == 0)
        state.stepNext()
        #expect(state.selectedPageIndex == 1)
        state.stepPrevious()
        #expect(state.selectedPageIndex == 0)

        // Model pageIndex remains untouched
        #expect(model.pageIndex == 3)

        // First page boundary produces empty safe range
        let firstPageState = PDFLookBackState(heldPageIndex: 0, pageCount: 5)
        #expect(firstPageState.safePageIndices.isEmpty)
        #expect(firstPageState.selectedPageIndex == nil)
    }

    // MARK: - 6. Zero writes to readingState, annotation, or readingDay during look-back + peek + dismiss

    @MainActor @Test func lookBackPeekAndDismissWriteZeroReadingStateAnnotationsOrReadingDay() async throws {
        let h = try await Harness(Fx.novel())
        try await h.library.setReadingState(
            h.bookId,
            locator: Locator(spineIndex: 1, progression: 0.45, anchor: "0/2:10").json,
            progress: 0.5
        )
        let initialLocatorString = try await h.library.readingLocator(of: h.bookId)
        let initialAnnotations = try await h.library.annotations(of: h.bookId)

        let model = try await h.open()
        #expect(model.isReady)
        let beforeReaderLocator = model.locator

        let token = try #require(model.captureReturnToken())
        let lookBack = LookBackModel(reader: model, token: token)

        // Wait for initial snapshot load
        for _ in 0..<40 where lookBack.snapshot == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(lookBack.snapshot != nil)

        // Scrub through stops, switch lenses, peek at a page, return, and dismiss
        if let first = lookBack.stops.first {
            lookBack.selectStop(id: first.id)
        }
        for _ in 0..<40 where lookBack.isLoading {
            try await Task.sleep(for: .milliseconds(25))
        }
        lookBack.selectedLens = .people
        lookBack.selectedLens = .story
        lookBack.isPeeking = true
        lookBack.isPeeking = false
        lookBack.cancel()

        // Flush any pending reader saver to ensure nothing was scheduled by look-back
        await model.flush()

        let afterLocatorString = try await h.library.readingLocator(of: h.bookId)
        let afterAnnotations = try await h.library.annotations(of: h.bookId)

        var todaySeconds = -1
        for try await stats in h.library.observeReadingStats(goalMinutes: 30) {
            todaySeconds = stats.todaySeconds
            break
        }

        #expect(model.locator == beforeReaderLocator)
        #expect(afterLocatorString == initialLocatorString)
        #expect(afterAnnotations == initialAnnotations)
        #expect(todaySeconds == 0)
    }
}
