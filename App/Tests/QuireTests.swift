// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import ImageIO
import LibraryCore
import SwiftUI
import Testing
import UniformTypeIdentifiers

@MainActor @Suite struct QuireTests {
    private func tempDir() -> URL {
        let url = URL.temporaryDirectory.appending(path: "QuireTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "timed out waiting for \(what)")
    }

    @Test func windowLoadsOnDemandEvictsAndFollowsChanges() async throws {
        let library = try Library(root: tempDir())
        try library.seedSyntheticBooks(2_000)
        let window = BookWindow(library: library, query: BookQuery())
        let run = Task { await window.run() }
        defer { run.cancel() }

        try await until("count") { window.count == 2_000 }
        #expect(window[1_500] == nil) // nothing fetched that no cell asked for
        window.prefetch(1_500)
        try await until("page") { window[1_500] != nil }
        let expected = try await library.books(BookQuery(), offset: 1_500, limit: 1).first
        #expect(window[1_500] == expected)

        // Scrolling through the whole library keeps only a bounded number of pages.
        for i in stride(from: 0, to: 2_000, by: BookWindow.pageSize) {
            window.prefetch(i)
            try await until("page \(i)") { window[i] != nil }
        }
        #expect(window.loadedPageCount <= BookWindow.maxPages)
        #expect(window[0] != nil) // The pinned offline summary remains accessible after scrolling.

        // A committed change refreshes the total and the loaded rows in place.
        let last = try #require(window[1_999])
        try await library.deleteBook(last.id)
        try await until("delete") { window.count == 1_999 }
        try await until("row refresh") { window[1_998] != nil && window[1_999] == nil }

        // Recently Added caps the total even though the query itself matches every book.
        let recent = BookWindow(library: library, query: BookQuery(sort: .dateAdded), recentOnly: true)
        let recentRun = Task { await recent.run() }
        defer { recentRun.cancel() }
        try await until("recent") { recent.hasLoaded }
        var sidebar = library.observeSidebar().makeAsyncIterator()
        let counts = try #require(try await sidebar.next())
        #expect(recent.count == counts.recentlyAdded && (700...721).contains(recent.count)) // seeded one per hour back from now
    }

    @Test func coverCacheDecodesCachesAndHonoursCancellation() async throws {
        let dir = tempDir()
        let url = dir.appending(path: "cover.png")
        let ctx = try #require(CGContext(data: nil, width: 40, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(dest))

        let cache = CoverCache(costLimit: 1 << 20)
        // A cell that scrolled away before its decode started: no work, nothing cached.
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await cache.image(for: url)
        }
        #expect(await cancelled.value == nil)
        #expect(cache.cached(url) == nil)

        let image = try #require(await cache.image(for: url))
        #expect(image.width == 40 && image.height == 60)
        #expect(cache.cached(url) === image)
        #expect(await cache.image(for: dir.appending(path: "missing.heic")) == nil)
    }

    @Test func gridCoverBatchReusesDecodedImages() async throws {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(root: root)
        try library.seedSyntheticBooks(1) // Generates a palette of distinct grid and detail JPEGs.
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        let urls = files.compactMap { $0 as? URL }.filter { $0.lastPathComponent.hasSuffix("-grid.jpg") }
        try #require(!urls.isEmpty)
        let cache = CoverCache(costLimit: 96 << 20)
        let decoded = await withTaskGroup(of: Bool.self) { group in
            for url in urls { group.addTask { await cache.image(for: url) != nil } }
            var count = 0
            for await ok in group where ok { count += 1 }
            return count
        }
        let cached = urls.compactMap { cache.cached($0) }
        #expect(decoded == urls.count && cached.count == decoded)
    }

    @Test func stageGlowStaysMoody() {
        // Neon magenta, near-black and grey all land inside the clamp bands, hue kept.
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        for (r, g, b) in [(1.0, 0.0, 1.0), (0.02, 0.02, 0.03), (0.5, 0.5, 0.5)] {
            let glow = Nocturne.stageGlow(Color(.sRGB, red: r, green: g, blue: b)).primary.resolve(in: dark)
            let (h, s, v) = Nocturne.hsb(Double(glow.red), Double(glow.green), Double(glow.blue))
            #expect((0.239...0.481).contains(s) && (0.259...0.421).contains(v), "\(r),\(g),\(b) → s \(s) b \(v)")
            if r == 1 { #expect(abs(h - 5.0 / 6) < 0.02) }
        }
        #expect(Nocturne.hsb(1, 0, 0) == (0, 1, 1))
    }

    @Test func readingFeaturedSelectionTracksObservedSummary() throws {
        func book(_ id: String, progress: Double) throws -> BookSummary {
            try JSONDecoder().decode(BookSummary.self, from: Data(
                #"{"id":"\#(id)","title":"T","authors":"A","format":"epub","progress":\#(progress),"addedAt":0,"fileSize":1}"#.utf8))
        }
        let a = try book("a", progress: 0.3), b = try book("b", progress: 0.4)

        var selection = ReadingFeatureSelection()
        selection.select(b)
        #expect(selection.selectedID == "b")

        // Repeated activation keeps it selected; stale callbacks for another book are ignored.
        selection.select(b)
        selection.sync(summary: a, for: "a")
        #expect(selection.selectedID == "b")

        // Progress updates in place.
        selection.sync(summary: try book("b", progress: 0.92), for: "b")
        #expect(selection.selectedBook?.progress == 0.92)

        // Finished or deleted falls back (selection cleared).
        selection.sync(summary: try book("b", progress: 1), for: "b")
        #expect(selection.selectedBook == nil)
        selection.select(b)
        selection.sync(summary: nil, for: "b")
        #expect(selection.selectedBook == nil)
    }

    @Test func copperRibbonPullArmingHysteresisAndCancellation() {
        // Below 7 pt minimumDistance: idle, zero travel, no tap suppression.
        var state = RibbonPullState()
        state.update(translation: CGSize(width: 0, height: 5))
        #expect(state.phase == .idle)
        #expect(state.visibleOffset == 0)
        #expect(state.stretch == 1)
        #expect(!state.isArmed)
        #expect(state.end() == RibbonPullEndResult(shouldOpen: false, suppressTap: false))

        // Downward dominant pull follows at 0.48x, resists past 35 pt visible travel, caps stretch at 1.4x.
        state.update(translation: CGSize(width: 4, height: 20))
        #expect(state.phase == .pulling)
        #expect(abs(state.visibleOffset - 9.6) < 0.001)
        #expect(!state.isArmed)

        // Arm at 36 pt, hold through 31 pt (6 pt hysteresis), disarm below 30 pt.
        state.update(translation: CGSize(width: 0, height: 36))
        #expect(state.isArmed)
        #expect(state.armTriggerCount == 1)

        state.update(translation: CGSize(width: 0, height: 31))
        #expect(state.isArmed)
        #expect(state.armTriggerCount == 1)

        state.update(translation: CGSize(width: 0, height: 29))
        #expect(!state.isArmed)

        // Re-arm and check resistance + stretch cap + single trigger with tap suppression.
        state.update(translation: CGSize(width: 0, height: 200))
        #expect(state.isArmed)
        #expect(state.armTriggerCount == 2)
        #expect(state.stretch == 1.4)
        let expectedOffset = 35 + (200 * 0.48 - 35) * RibbonPullState.resistanceFactor
        #expect(abs(state.visibleOffset - expectedOffset) < 0.001)
        #expect(state.end() == RibbonPullEndResult(shouldOpen: true, suppressTap: true))
        #expect(state.phase == .idle && !state.isArmed && state.visibleOffset == 0 && state.stretch == 1)

        // Release below arm threshold springs back without firing and suppresses trailing tap.
        state.update(translation: CGSize(width: 0, height: 25))
        #expect(!state.isArmed)
        #expect(state.end() == RibbonPullEndResult(shouldOpen: false, suppressTap: true))

        // Horizontal intent cancels pull (dy < abs(dx) * 1.35) even if followed by downward motion.
        state.update(translation: CGSize(width: 20, height: 10))
        #expect(state.phase == .cancelled)
        state.update(translation: CGSize(width: 20, height: 60))
        #expect(state.phase == .cancelled && !state.isArmed)
        #expect(state.end() == RibbonPullEndResult(shouldOpen: false, suppressTap: true))

        // Upward intent yields/cancels.
        state.update(translation: CGSize(width: 0, height: -12))
        #expect(state.phase == .cancelled)
        #expect(state.end() == RibbonPullEndResult(shouldOpen: false, suppressTap: true))

        // Mid-pull horizontal drift cancels an armed pull.
        state.update(translation: CGSize(width: 0, height: 40))
        #expect(state.isArmed)
        state.update(translation: CGSize(width: 35, height: 40))
        #expect(state.phase == .cancelled && !state.isArmed)
        #expect(state.end() == RibbonPullEndResult(shouldOpen: false, suppressTap: true))
    }

    @Test func chapterLabelResolverMatchesSavedSpineAndHandlesPDF() throws {
        let json = """
        {
          "spine": [
            {"href": "ch1.xhtml", "mediaType": "application/xhtml+xml", "length": 1000},
            {"href": "ch2.xhtml", "mediaType": "application/xhtml+xml", "length": 1200},
            {"href": "ch3.xhtml", "mediaType": "application/xhtml+xml", "length": 1400}
          ],
          "toc": [
            {"title": "Chapter 1: Tide", "href": "ch1.xhtml#start", "children": []},
            {"title": "Chapter 2: Harbor", "href": "ch2.xhtml", "children": []}
          ],
          "coverHref": null
        }
        """
        let manifest = try JSONDecoder().decode(BookManifest.self, from: Data(json.utf8))
        #expect(ChapterLabelResolver.chapterLabel(manifest: manifest, locatorJSON: #"{"spineIndex":0}"#, format: .epub) == "Chapter 1: Tide")
        #expect(ChapterLabelResolver.chapterLabel(manifest: manifest, locatorJSON: #"{"spineIndex":2}"#, format: .epub) == "Chapter 2: Harbor")
        #expect(ChapterLabelResolver.chapterLabel(manifest: nil, locatorJSON: #"{"spineIndex":3}"#, format: .pdf) == "Page 4")
        #expect(ChapterLabelResolver.chapterLabel(manifest: nil, locatorJSON: "not-json", format: .epub) == nil)
    }
}

extension QuireTests {
    @Test func importSummaryKeepsSuccessesAndIdentifiesSkippedFiles() {
        let files = ["duplicate", "unreadable", "new"].map { URL(filePath: "/tmp/" + $0) }
        var summary = ImportSummary()
        summary.append([.duplicate(bookId: "old"), .failed(reason: "Unreadable"), .imported(bookId: "new")], from: files)
        #expect(summary.firstID == "new")
        #expect(summary.existing == ["old"])
        #expect(summary.skipped == [.init(title: "unreadable", reason: "Unreadable")])
    }

    @Test func importerOpensOneAndSummarizesBatches() async throws {
        let source = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Resources/Quire-Readers-Guide.epub")
        let root = tempDir()
        let library = try Library(root: root.appending(path: "Library"))
        let importer = Importer()
        importer.run([source], into: library)
        try await until("single import") { !importer.running }
        let id = try #require(importer.openID)
        #expect(importer.report == nil)
        importer.openID = nil
        let bad = root.appending(path: "broken.epub")
        try Data([1, 2, 3]).write(to: bad)
        importer.run([bad, source], into: library)
        try await until("batch import") { !importer.running }
        #expect(importer.openID == nil)
        #expect(importer.report?.existing == [id])
        #expect(importer.report?.skipped.first?.title == "broken.epub")
        #expect(importer.report?.firstID == id)
    }

    @Test func coverCacheDecodesLegacyHEICThroughPureJPGURL() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacyHEIC = dir.appending(path: "legacy-grid.heic")
        let pureJPG = dir.appending(path: "legacy-grid.jpg")

        let ctx = try #require(CGContext(data: nil, width: 32, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try #require(CGImageDestinationCreateWithURL(legacyHEIC as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(dest))

        let cache = CoverCache(costLimit: 1 << 20)
        let image = try #require(await cache.image(for: pureJPG))
        #expect(image.width == 32 && image.height == 48)
        #expect(cache.cached(pureJPG) === image)
    }

    @Test func coverTintMathComputesCPUAverageRGB() throws {
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: srgb,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let color = try #require(CGColor(colorSpace: srgb, components: [0.8, 0.4, 0.2, 1.0]))
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try #require(ctx.makeImage())
        let rgb = try #require(CoverTintMath.averageRGB(of: image))
        #expect(abs(rgb.red - 0.8) < 0.02)
        #expect(abs(rgb.green - 0.4) < 0.02)
        #expect(abs(rgb.blue - 0.2) < 0.02)
    }

    @Test func deepLinkParsingHandlesRoutesGracefully() {
        #expect(QuireDeepLink.parse(URL(string: "quire://continue")!) == .continueReading)
        #expect(QuireDeepLink.parse(URL(string: "quire://open/book-123")!) == .openBook(id: "book-123"))
        #expect(QuireDeepLink.parse(URL(string: "quire://open/book%20with%20spaces")!) == .openBook(id: "book with spaces"))
        #expect(QuireDeepLink.parse(URL(string: "quire://open/")!) == .unsupported)
        #expect(QuireDeepLink.parse(URL(string: "https://example.com/book")!) == .unsupported)
    }

    @Test func rescueDisplayHelpersHideInsufficientTimeAndFormatPages() throws {
        let book = try JSONDecoder().decode(BookSummary.self, from: Data(
            #"{"id":"b1","title":"Comic","authors":"Artist","format":"cbz","progress":0.6,"addedAt":0,"fileSize":100}"#.utf8
        ))
        let uncertain = RescueBookCandidate(
            book: book,
            remainingMinutes: 20,
            remainingPages: 24,
            confidence: .insufficientEvidence,
            daysSinceLastOpened: 5,
            reasonLabel: "60% read"
        )
        #expect(RescueDisplayHelpers.formattedRemainingTime(for: uncertain) == nil)
        #expect(RescueDisplayHelpers.formattedRemainingPages(for: uncertain) == "24 pages left")
        #expect(!RescueDisplayHelpers.shortReadingPlan(for: uncertain).isEmpty)

        let confident = RescueBookCandidate(
            book: book,
            remainingMinutes: 75,
            remainingPages: 1,
            confidence: .confident,
            daysSinceLastOpened: 2,
            reasonLabel: "60% read"
        )
        #expect(RescueDisplayHelpers.formattedRemainingTime(for: confident) == "~1h 15m left")
        #expect(RescueDisplayHelpers.formattedRemainingPages(for: confident) == "1 page left")
        #expect(RescueDisplayHelpers.orderedBuckets == [.fifteenMinutes, .oneHour, .thisWeek, .all])
    }

    @Test func journalExportStateAndAskAndGardenHelpersRespectBoundaries() {
        let entry = JournalEntryItem(
            id: "e1",
            bookId: "b1",
            type: .note,
            locator: #"{"spine":0}"#,
            quoteText: "Quote [with] *markdown*",
            note: "Private note",
            color: "yellow",
            createdAt: 1000,
            localDate: "2026-12-16"
        )
        let group = JournalBookGroup(
            bookId: "b1",
            bookTitle: "Book #1",
            bookAuthors: "Author",
            resurfacingEnabled: false,
            dateGroups: [JournalDateGroup(id: "b1|2026-12-16", dateKey: "2026-12-16", entries: [entry])]
        )
        var exportState = JournalExportState()
        exportState.includeNotes = false
        let noNotesPreview = exportState.buildPreview(from: [group])
        #expect(noNotesPreview.bookCount == 1)
        #expect(noNotesPreview.entryCount == 1)
        #expect(!noNotesPreview.includedFields.contains("note"))
        #expect(!noNotesPreview.markdown.contains("Private note"))
        #expect(noNotesPreview.markdown.contains(#"Quote \[with\] \*markdown\*"#))

        let citations = [
            AskEvidenceCitation(bookId: "b1", bookTitle: "Book", authors: "A", excerpt: "Note", sourceKind: .personalNote),
            AskEvidenceCitation(bookId: "b1", bookTitle: "Book", authors: "A", excerpt: "Passage", sourceKind: .bookPassage),
            AskEvidenceCitation(bookId: "b1", bookTitle: "Book", authors: "A", excerpt: "Meta", sourceKind: .libraryMetadata),
        ]
        let grouped = AskLibraryHelpers.groupCitations(citations)
        #expect(grouped.personalNotes.count == 1)
        #expect(grouped.bookPassages.count == 1)
        #expect(grouped.libraryMetadata.count == 1)
        #expect(AskLibraryHelpers.displayHeadline(for: .notFound) == "I couldn’t find that.")

        let garden = GardenSnapshot(
            flowerCount: 3,
            treeCount: 2,
            cottageCount: 1,
            sceneCount: 1,
            landmarkCount: 0,
            totalActiveDays: 7,
            palette: .twilight,
            milestones: [
                GardenMilestone(id: "m1", kind: .finish, bookId: "b1", title: "Secret Book Title", genre: "Mystery", unlockedDay: "2026-12-16", createdAt: 1000)
            ],
            accessibleSummary: "Summary",
            privateShareSummary: "Quire Reading Garden (Twilight palette): 3 flowers, 2 trees, 1 cottage, 1 scene, 0 landmarks."
        )
        let shareContent = GardenShareContent(snapshot: garden)
        #expect(!shareContent.summaryLine.contains("Secret Book Title"))
        #expect(!shareContent.summaryLine.contains("Mystery"))
        #expect(!shareContent.summaryLine.contains("2026-12-16"))
    }

    @Test func readerDetourBridgeQueuesAndConsumesDetour() {
        ReaderDetourBridge.shared.queue(
            bookId: "book-42",
            locatorJSON: #"{"spineIndex":2}"#,
            searchFallback: "fallback quote",
            isDetour: true
        )
        let consumed = ReaderDetourBridge.shared.consume()
        #expect(consumed == ReaderDetourRequest(
            bookId: "book-42",
            locatorJSON: #"{"spineIndex":2}"#,
            searchFallback: "fallback quote",
            isDetour: true
        ))
        #expect(ReaderDetourBridge.shared.consume() == nil)
    }
}

extension QuireTests {
    @Test func wrappedExcerptKeepsWholeEmoji() {
        let exact = String(repeating: "📖", count: 140)
        #expect(WrappedQuoteSelection.excerpt(exact) == exact)
        let shortened = WrappedQuoteSelection.excerpt(exact + "another line")
        #expect(shortened == String(repeating: "📖", count: 139) + "…")
        #expect(WrappedQuoteSelection.excerpt("  abc👨‍👩‍👧‍👦xyz ", limit: 6) == "abc…")
    }

    @Test func wrappedRequiresAnExplicitHighlightAndFreshExportConsent() {
        let item = LibraryAnnotation(id: "one", bookId: "b", type: "highlight", locator: "p1",
                                     text: "Passage", note: "Private", bookTitle: "Book", bookAuthors: "Author")
        var selection = WrappedQuoteSelection()
        selection.enabled = true
        #expect(selection.passage(in: [item]) == nil)
        selection.selectedID = "one"
        #expect(selection.passage(in: [item])?.text == "Passage")
        selection.includeInImage = true
        selection.selectedID = "missing"
        #expect(selection.passage(in: [item]) == nil)
        #expect(!selection.includeInImage)
        selection.selectedID = "one"
        selection.includeInImage = true
        selection.enabled = false
        selection.enabled = true
        #expect(selection.passage(in: [item]) == nil)
        #expect(!selection.includeInImage)
    }
}
