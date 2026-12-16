// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct ReturnVisitTests {
    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }()

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private func makeEPUBWithLength(title: String, wordCount: Int) -> [(String, Data)] {
        let words = Array(repeating: "story", count: wordCount).joined(separator: " ")
        let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="uid">urn:uuid:\(UUID().uuidString)</dc:identifier>
                <dc:title>\(title)</dc:title>
                <dc:creator>Test Author</dc:creator>
              </metadata>
              <manifest>
                <item id="ch1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="ch2" href="Text/ch2.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
            </package>
            """
        let half = max(10, wordCount / 2)
        let part1 = Array(repeating: "alpha", count: half).joined(separator: " ")
        let part2 = Array(repeating: "omega", count: max(10, wordCount - half)).joined(separator: " ")
        _ = words
        return [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Fixtures.container),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/Text/ch1.xhtml", Fixtures.xhtml("<p>\(part1)</p>")),
            ("OEBPS/Text/ch2.xhtml", Fixtures.xhtml("<p>\(part2)</p>")),
        ]
    }

    private func importEPUB(_ lib: Library, title: String, wordCount: Int = 2000) async throws -> String {
        let url = Fixtures.tempDir().appending(path: "\(UUID().uuidString).epub")
        try Fixtures.zip(makeEPUBWithLength(title: title, wordCount: wordCount), to: url)
        guard case .imported(let id) = await lib.importFiles([url]).first else {
            throw TestFailure(description: "import failed for \(title)")
        }
        return id
    }

    @Test func emptyLibraryDailySnapshot() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T10:00:00Z")
        let snap = try await lib.dailyPageSnapshot(dailyGoalSeconds: 1800, includeResurfacedLine: true, now: now, calendar: utc)

        #expect(snap.currentBook == nil)
        #expect(snap.estimatedRemainingMinutes == nil)
        #expect(snap.dailyGoalSeconds == 1800)
        #expect(snap.todaySeconds == 0)
        #expect(snap.currentStreak == 0)
        #expect(snap.resurfacedLine == nil)
        #expect(snap.neglectedBook == nil)
        #expect(try await lib.unfinishedRescueCandidates(now: now, calendar: utc).isEmpty)
    }

    @Test func readingSpeedConfidenceAndBuckets() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T12:00:00Z")
        let b1 = try await importEPUB(lib, title: "Short Book", wordCount: 4000)
        let b2 = try await importEPUB(lib, title: "Longer Book", wordCount: 20_000)

        try await lib.setReadingState(b1, locator: #"{"spineIndex":0,"progression":0.5}"#, progress: 0.5)
        try await lib.setReadingState(b2, locator: #"{"spineIndex":0,"progression":0.25}"#, progress: 0.25)

        // Insufficient evidence: 1 short 120s session.
        try await lib.recordReadingSeconds(120, on: now, bookId: b1, calendar: utc)
        let insufficient = try await lib.unfinishedRescueCandidates(bucket: .all, now: now, calendar: utc)
        #expect(insufficient.count == 2)
        #expect(insufficient.allSatisfy { $0.confidence == .insufficientEvidence && $0.remainingMinutes == nil })
        // Time-bounded buckets hide unestimated books.
        #expect(try await lib.unfinishedRescueCandidates(bucket: .fifteenMinutes, now: now, calendar: utc).isEmpty)

        // Add another session on b1 so total >= 300s across 2 sessions with a plausible WPM (~200-350 wpm).
        // b1 has ~2000+ words (including XHTML tags/7 bytes per word). Let's tune total seconds to land cleanly inside 60..600 wpm.
        let b1Manifest = try #require(try await lib.manifest(of: b1))
        let b1Bytes = b1Manifest.spine.reduce(Int64(0)) { $0 + $1.length }
        let b1WordsRead = (Double(b1Bytes) / ReadingSpeedEstimator.bytesPerWord) * 0.5
        // Target 200 wpm -> total seconds = (b1WordsRead / 200) * 60
        let targetTotalSec = max(300, Int((b1WordsRead / 200.0) * 60.0))
        let delta = max(180, targetTotalSec - 120)
        try await lib.recordReadingSeconds(delta, on: now, bookId: b1, calendar: utc)

        // Clear b2's session so only b1 determines pace; keep b2 older so it shows as neglected.
        try await lib.pool.write { db in
            let oldTS = date("2026-12-01T12:00:00Z").timeIntervalSince1970
            try db.execute(sql: "UPDATE readingState SET updatedAt = ? WHERE bookId = ?", arguments: [oldTS, b2])
        }

        let confident = try await lib.unfinishedRescueCandidates(bucket: .all, now: now, calendar: utc)
        #expect(confident.count == 2)
        #expect(confident.allSatisfy { $0.confidence == .confident && $0.remainingMinutes != nil })

        #expect(confident.first?.book.id == b1)
        let timed = try await lib.askLibrary(question: "What can I finish in 15 minutes?", now: now, calendar: utc)
        #expect(timed.citations.map { $0.bookId } == [b1])

        let quick = try await lib.unfinishedRescueCandidates(bucket: .fifteenMinutes, now: now, calendar: utc)
        #expect(quick.contains(where: { $0.book.id == b1 }))
        #expect(!quick.contains(where: { $0.book.id == b2 }))

        let daily = try await lib.dailyPageSnapshot(dailyGoalSeconds: 300, now: now, calendar: utc)
        #expect(daily.currentBook?.id == b1)
        #expect(daily.estimatedRemainingMinutes != nil)
        #expect(daily.neglectedBook?.book.id == b2)
        #expect(daily.neglectedBook?.daysSinceLastOpened == 15)
    }

    @Test func implausibleWPMFallsBackToInsufficientEvidence() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T12:00:00Z")
        // Huge book read to 90% in only 600s -> thousands of WPM (> 600) -> rejected!
        let huge = try await importEPUB(lib, title: "Implausible Pace", wordCount: 80_000)
        try await lib.setReadingState(huge, locator: #"{"spineIndex":1,"progression":0.8}"#, progress: 0.9)
        try await lib.recordReadingSeconds(600, on: now, bookId: huge, calendar: utc)

        let candidates = try await lib.unfinishedRescueCandidates(bucket: .all, now: now, calendar: utc)
        #expect(candidates.count == 1)
        #expect(candidates[0].confidence == .insufficientEvidence)
        #expect(candidates[0].remainingMinutes == nil)
    }

    @Test func cbzMultiPageRemainingPagesAndEstimate() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T12:00:00Z")
        let img = Fixtures.png(width: 200, height: 300)
        let cbzURL = Fixtures.tempDir().appending(path: "comic.cbz")
        let pages: [(String, Data)] = (1...20).map { (String(format: "page-%02d.png", $0), img) }
        try Fixtures.zip(pages, to: cbzURL)
        guard case .imported(let cbzId) = await lib.importFiles([cbzURL]).first else {
            Issue.record("CBZ import failed"); return
        }

        try await lib.setReadingState(cbzId, locator: #"{"spineIndex":9,"progression":0}"#, progress: 0.5)
        // Before enough sessions -> remainingPages is populated, remainingMinutes is nil.
        let before = try await lib.unfinishedRescueCandidates(now: now, calendar: utc)
        #expect(before.count == 1)
        #expect(before[0].remainingPages == 10)
        #expect(before[0].remainingMinutes == nil)
        #expect(before[0].confidence == .insufficientEvidence)

        // Reading prose or logging time without a book cannot establish a comic-page rate.
        try await lib.recordReadingSeconds(600, on: now, calendar: utc)
        let unrelated = try await lib.unfinishedRescueCandidates(now: now, calendar: utc)
        #expect(unrelated.first?.remainingMinutes == nil)
        let textOnly = ReadingPaceProfile(wordsPerMinute: 180, confidence: .confident)
        let estimate = ReadingSpeedEstimator.estimateRemaining(
            format: .cbz, progress: 0.5, spineBytes: 0, pageCount: 20, pace: textOnly
        )
        #expect(estimate.pages == 10 && estimate.minutes == nil)

        // 600s session -> 10 pages in 10 min = 1.0 ppm (in plausible range) -> remainingMinutes = 10!
        try await lib.recordReadingSeconds(600, on: now, bookId: cbzId, calendar: utc)
        let after = try await lib.unfinishedRescueCandidates(now: now, calendar: utc)
        #expect(after[0].confidence == .confident)
        #expect(after[0].remainingPages == 10)
        #expect(after[0].remainingMinutes == 10)
    }

    @Test func dismissRestoreAndBrokenBookExclusion() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T12:00:00Z")
        let b1 = try await importEPUB(lib, title: "Keep Me")
        let b2 = try await importEPUB(lib, title: "Dismiss Me")
        let b3 = try await importEPUB(lib, title: "Missing File")

        try await lib.setReadingState(b1, locator: #"{"spineIndex":0,"progression":0.3}"#, progress: 0.3)
        try await lib.setReadingState(b2, locator: #"{"spineIndex":0,"progression":0.4}"#, progress: 0.4)
        try await lib.setReadingState(b3, locator: #"{"spineIndex":0,"progression":0.5}"#, progress: 0.5)

        // Remove b3's file on disk to simulate missing/broken local copy.
        let b3URL = try #require(try await lib.fileURL(of: b3))
        try FileManager.default.removeItem(at: b3URL)

        try await lib.pool.write { db in
            try db.execute(sql: "UPDATE readingState SET updatedAt = updatedAt + 10 WHERE bookId = ?", arguments: [b3])
        }
        let daily = try await lib.dailyPageSnapshot(now: now, calendar: utc)
        #expect(daily.currentBook?.id == b3)
        #expect(daily.estimatedRemainingMinutes == nil)

        // Mark sync clean before dismiss/restore to verify zero sync side effects.
        try await lib.pool.write { db in
            try db.execute(sql: "UPDATE book SET dirty = 0; UPDATE readingState SET dirty = 0")
        }

        let initial = try await lib.unfinishedRescueCandidates(now: now, calendar: utc)
        #expect(Set(initial.map(\.book.id)) == [b1, b2])

        // Snooze b2 until 1 day in the future.
        let tomorrow = date("2026-12-17T12:00:00Z")
        try await lib.dismissRescueSuggestion(bookId: b2, reason: "later", until: tomorrow, now: now)
        let whileSnoozed = try await lib.unfinishedRescueCandidates(now: now, calendar: utc)
        #expect(whileSnoozed.map(\.book.id) == [b1])

        // Expired snooze reappears.
        let dayAfter = date("2026-12-18T12:00:00Z")
        let afterExpiry = try await lib.unfinishedRescueCandidates(now: dayAfter, calendar: utc)
        #expect(Set(afterExpiry.map(\.book.id)) == [b1, b2])

        // Permanent dismiss hides indefinitely until restored.
        try await lib.dismissRescueSuggestion(bookId: b2, reason: "not-now", until: nil, now: now)
        #expect(try await lib.unfinishedRescueCandidates(now: dayAfter, calendar: utc).map(\.book.id) == [b1])

        try await lib.restoreRescueSuggestion(bookId: b2)
        #expect(Set(try await lib.unfinishedRescueCandidates(now: dayAfter, calendar: utc).map(\.book.id)) == [b1, b2])

        // Verify readingState and sync dirty flags were never altered.
        let (dirtyCount, b2Loc, b2Prog) = try await lib.pool.read { db in
            (
                try Int.fetchOne(db, sql: "SELECT (SELECT count(*) FROM book WHERE dirty = 1) + (SELECT count(*) FROM readingState WHERE dirty = 1)") ?? -1,
                try String.fetchOne(db, sql: "SELECT locator FROM readingState WHERE bookId = ?", arguments: [b2]),
                try Double.fetchOne(db, sql: "SELECT progress FROM readingState WHERE bookId = ?", arguments: [b2])
            )
        }
        #expect(dirtyCount == 0)
        #expect(b2Loc == #"{"spineIndex":0,"progression":0.4}"#)
        #expect(b2Prog == 0.4)
    }

    @Test func resurfacingOptOutAndJournalMarkdownPreview() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T12:00:00Z")
        let b1 = try await importEPUB(lib, title: "Book *One* [Special]")
        try await lib.updateMetadata(b1, BookMetadata(title: "Book *One* [Special]", authors: [Person(name: "Ada_Lovelace")]))

        _ = try await lib.addHighlight(
            bookId: b1,
            locator: #"{"spine":0,"start":"0:0","end":"0:10"}"#,
            text: "# Heading *quoted* [link](https://bad.test) <script>",
            note: "---\nPrivate *secret* thought"
        )

        // Daily resurfaced line includes quoteText, NEVER private note.
        let snap1 = try await lib.dailyPageSnapshot(includeResurfacedLine: true, now: now, calendar: utc)
        #expect(snap1.resurfacedLine?.quoteText == "# Heading *quoted* [link](https://bad.test) <script>")

        // Opt-out suppresses daily resurfaced line without marking sync dirty.
        try await lib.pool.write { db in
            try db.execute(sql: "UPDATE book SET dirty = 0; UPDATE annotation SET dirty = 0")
        }
        try await lib.setJournalResurfacingEnabled(false, bookId: b1, now: now)
        let disabled = try await lib.journalResurfacingDisabledBookIds()
        #expect(disabled == [b1])

        let snap2 = try await lib.dailyPageSnapshot(includeResurfacedLine: true, now: now, calendar: utc)
        #expect(snap2.resurfacedLine == nil)

        // Journal grouping still shows the entry with resurfacingEnabled == false.
        let groups = try await lib.journalGroups(calendar: utc)
        #expect(groups.count == 1)
        #expect(groups[0].resurfacingEnabled == false)
        #expect(groups[0].dateGroups.count == 1)
        #expect(groups[0].entryCount == 1)

        let previewNoNotes = lib.previewJournalMarkdownExport(groups, title: "My Journal", includeNotes: false, includeLocators: false)
        #expect(previewNoNotes.bookCount == 1)
        #expect(previewNoNotes.entryCount == 1)
        #expect(previewNoNotes.includedFields == ["title", "authors", "date", "quote"])
        #expect(!previewNoNotes.markdown.contains("Private"))
        #expect(previewNoNotes.markdown.contains(##"\# Heading \*quoted\* \[link\]\(https://bad.test\) \<script\>"##))
        #expect(previewNoNotes.markdown.contains(##"## Book \*One\* \[Special\]"##))

        let previewAll = lib.previewJournalMarkdownExport(groups, title: "My Journal", includeNotes: true, includeLocators: true)
        #expect(previewAll.includedFields == ["title", "authors", "date", "quote", "note", "locator"])
        #expect(previewAll.markdown.contains(##"- **Note:** \---"##))
        #expect(previewAll.markdown.contains(##"Private \*secret\* thought"##))
        #expect(previewAll.markdown.contains("Location:"))

        // Neither resurfacing toggle nor export preview modified sync dirty flags.
        let dirty = try await lib.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT (SELECT count(*) FROM book WHERE dirty = 1) + (SELECT count(*) FROM annotation WHERE dirty = 1)")
        }
        #expect(dirty == 0)
    }
}
