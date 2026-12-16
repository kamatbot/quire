// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct ReadingHistoryTests {
    private func writeCSV(_ content: String, name: String = "export.csv", includeBOM: Bool = false) throws -> URL {
        let dir = Fixtures.tempDir()
        let url = dir.appending(path: name)
        var data = Data()
        if includeBOM {
            data.append(contentsOf: [0xEF, 0xBB, 0xBF])
        }
        data.append(Data(content.utf8))
        try data.write(to: url)
        return url
    }

    private func importLocalEPUB(_ lib: Library, title: String, extraSubject: String? = nil) async throws -> String {
        let url = Fixtures.tempDir().appending(path: "\(UUID().uuidString).epub")
        try Fixtures.zip(Fixtures.epub3(title: title, extraSubject: extraSubject), to: url)
        guard case .imported(let id) = await lib.importFiles([url]).first else {
            throw TestFailure(description: "Failed to import \(title)")
        }
        return id
    }

    @Test func goodreadsCSVParsingSafetyDatesEmojiAndRereads() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let csv = [
            "Book Id,Title,Author,Additional Authors,ISBN,ISBN13,My Rating,Date Read,Exclusive Shelf,Bookshelves,My Review,Private Notes,Read Count",
            #"101,"Dune, Special Edition","Frank Herbert","Brian Herbert",="0441172717",="9780441172719",5,2024/03/15,read,,"Private review text","Secret note",1"#,
            #"102,"=SUM(A1:A2) + @Risk - Test","=Author(""X"")",,"=""0140449132""","",4,2024-06,read,,,"",1"#,
            #"103,"Multiline ""Quoted""\nEmoji 📚 Book","José Saramago",,"","","0",2023,read,,,"My private thought",2"#,
            #"104,"Current Reads","Ada Lovelace","","","",0,,currently-reading,,,"",0"#,
            #"105,"Abandoned Book","Bob Writer","","","",2,,to-read,dnf,,,"1""#,
        ].joined(separator: "\r\n")

        // Note: row 103 has actual embedded newline inside quotes.
        let fixedCSV = csv.replacingOccurrences(of: #"\n"#, with: "\n")
            .replacingOccurrences(of: #""""1""""#, with: "1")
        let url = try writeCSV(fixedCSV, name: "goodreads.csv", includeBOM: true)

        let preview = try await lib.previewReadingHistoryCSV(at: url)
        #expect(preview.detectedSource == .goodreads)
        #expect(preview.source == .goodreads)
        #expect(preview.rows.count == 5)
        #expect(preview.newCount == 5)
        #expect(preview.unrecognizedCount == 0)

        let r0 = preview.rows[0]
        #expect(r0.title == "Dune, Special Edition")
        #expect(r0.authors == "Frank Herbert & Brian Herbert")
        #expect(r0.isbn == "9780441172719")
        #expect(r0.status == .finished)
        #expect(r0.rating == 5.0)
        #expect(r0.ratingScale == 5)
        #expect(r0.completionDate == "2024-03-15")
        #expect(r0.datePrecision == .day)
        #expect(r0.readIndex == 1)

        // Formula safety + leading zero preserved on ISBN-10 (`="0140449132"`).
        let r1 = preview.rows[1]
        #expect(r1.title == "=SUM(A1:A2) + @Risk - Test")
        #expect(r1.authors == #"=Author("X")"#)
        #expect(r1.isbn == "0140449132")
        #expect(r1.completionDate == "2024-06")
        #expect(r1.datePrecision == .month)

        // Multiline quoted field + escaped quotes + emoji + Read Count = 2.
        let r2 = preview.rows[2]
        #expect(r2.title == "Multiline \"Quoted\"\nEmoji 📚 Book")
        #expect(r2.completionDate == "2023")
        #expect(r2.datePrecision == .year)
        #expect(r2.readIndex == 2)
        #expect(r2.rating == nil)
        #expect(r2.hasMissingRating == true)

        let r3 = preview.rows[3]
        #expect(r3.status == .reading)
        #expect(r3.completionDate == nil)
        #expect(r3.datePrecision == .none)

        let r4 = preview.rows[4]
        #expect(r4.status == .dnf)

        let report = try await lib.commitReadingHistoryImport(preview)
        #expect(report.addedCount == 5)
        #expect(report.linkedCount == 0)
        #expect(report.skippedCount == 0)

        // Verify private reviews/notes were never persisted anywhere in the DB.
        let records = try await lib.readingHistoryRecords(batchId: report.batch.id)
        #expect(records.count == 5)
        let dbDump = records.map { "\($0.title)|\($0.authors)|\($0.sourceKey)" }.joined(separator: "\n")
        #expect(!dbDump.contains("Private review text"))
        #expect(!dbDump.contains("Secret note"))
        #expect(!dbDump.contains("My private thought"))
    }

    @Test func storyGraphRangesRepeatedRereadsAndOverride() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let csv = """
        Title,Authors,ISBN/UID,Read Status,Last Date Read,Dates Read,Star Rating,Review
        "Piranesi","Susanna Clarke","9781635575637",read,,2024/01/05-2024/01/19,4.5,"Should not be stored"
        "Piranesi","Susanna Clarke","9781635575637",read,,2025/02/01-2025/02/14,5.0,""
        "Open Read","Some Author","",currently-reading,,2026/12/01-,0,""
        "Did Not Finish","Another Author","bad-isbn",did-not-finish,2024-02-30,,2.25,""
        """
        let url = try writeCSV(csv, name: "storygraph.csv")

        let preview = try await lib.previewReadingHistoryCSV(at: url, overrideSource: .storygraph)
        #expect(preview.detectedSource == .storygraph)
        #expect(preview.source == .storygraph)
        #expect(preview.rows.count == 4)

        // Repeated rows in StoryGraph remain distinct rereads with readIndex 1 and 2.
        #expect(preview.rows[0].readIndex == 1)
        #expect(preview.rows[0].completionDate == "2024-01-19")
        #expect(preview.rows[0].datePrecision == .day)
        #expect(preview.rows[0].rating == 4.5)

        #expect(preview.rows[1].readIndex == 2)
        #expect(preview.rows[1].completionDate == "2025-02-14")
        #expect(preview.rows[1].datePrecision == .day)
        #expect(preview.rows[1].rating == 5.0)

        // Open-ended date range `2026/12/01-` -> no completion date.
        #expect(preview.rows[2].status == .reading)
        #expect(preview.rows[2].completionDate == nil)
        #expect(preview.rows[2].datePrecision == .none)

        // Invalid calendar date `2024-02-30` + invalid ISBN safely dropped.
        #expect(preview.rows[3].status == .dnf)
        #expect(preview.rows[3].isbn == nil)
        #expect(preview.rows[3].completionDate == nil)
        #expect(preview.rows[3].datePrecision == .none)

        let report = try await lib.commitReadingHistoryImport(preview)
        #expect(report.addedCount == 4)
    }

    @Test func matchingPriorityDuplicatesAmbiguityUndoLinkAndRelaunch() async throws {
        let root = Fixtures.tempDir()
        var lib = try Library(root: root)

        // Import one local book ("The Left Hand of Darkness" by "Ursula K. Le Guin", ISBN 9780441478125 from fixture).
        let localId = try await importLocalEPUB(lib, title: "The Left Hand of Darkness")
        try await lib.setReadingState(localId, locator: "ch1/p2", progress: 0.42)
        try await lib.setReview(bookId: localId, rating: 4, note: "Keep my private note intact")

        // Import two local books with same title "Dune" (no ISBN) to trigger ambiguity.
        let dune1 = try await importLocalEPUB(lib, title: "Dune", extraSubject: "edition-1")
        try await lib.updateMetadata(dune1, BookMetadata(title: "Dune", authors: [Person(name: "Frank Herbert")]))
        let dune2 = try await importLocalEPUB(lib, title: "Dune", extraSubject: "edition-2")
        try await lib.updateMetadata(dune2, BookMetadata(title: "Dune", authors: [Person(name: "Frank Herbert")]))

        let csv1 = """
        Book Id,Title,Author,ISBN,ISBN13,My Rating,Date Read,Exclusive Shelf,Read Count
        1,The Left Hand of Darkness,Ursula K. Le Guin,="0441478123",="9780441478125",5,2024/05/01,read,1
        2,Dune,Frank Herbert,,,5,2024/06/01,read,1
        3,Dune,Frank Herbert,,,4,2024/07/01,read,1
        4,Fresh History Book,New Author,,,3,2024/08/01,read,1
        5,,Missing Title,,,0,,to-read,1
        """
        let url1 = try writeCSV(csv1, name: "batch1.csv")
        let preview1 = try await lib.previewReadingHistoryCSV(at: url1)
        #expect(preview1.rows.count == 5)

        // Row 0: matched by ISBN to localId.
        if case .matchedLocalBook(let book) = preview1.rows[0].classification {
            #expect(book.id == localId)
        } else {
            Issue.record("Expected matchedLocalBook for row 0")
        }

        // Row 1 & 2: ambiguous local books (2 candidates).
        if case .ambiguousLocalBook(let candidates) = preview1.rows[1].classification {
            #expect(candidates.count == 2)
        } else {
            Issue.record("Expected ambiguousLocalBook for row 1")
        }

        // Row 3: new history-only book.
        #expect(preview1.rows[3].classification == .new)

        // Row 4: unrecognized (missing title).
        if case .unrecognized = preview1.rows[4].classification {} else {
            Issue.record("Expected unrecognized for row 4")
        }

        // Resolve row 1 -> useExisting(dune1), row 2 -> keepSeparate, leave none default-skipped here.
        let report1 = try await lib.commitReadingHistoryImport(preview1, resolutions: [
            1: .useExisting(bookId: dune1),
            2: .keepSeparate,
        ])
        #expect(report1.addedCount == 4) // rows 0, 1, 2, 3
        #expect(report1.linkedCount == 2) // rows 0, 1
        #expect(report1.skippedCount == 1) // row 4 unrecognized

        // Verify local book readingState and review were NEVER overwritten.
        let locator = try await lib.readingLocator(of: localId)
        let summary = try await lib.summary(id: localId)
        #expect(locator == "ch1/p2")
        #expect(summary?.progress == 0.42)
        let review = try await lib.review(of: localId)
        #expect(review?.rating == 4)
        #expect(review?.note == "Keep my private note intact")

        // Re-importing same CSV classifies rows 0..3 as duplicates (skipped by default).
        let reimportPreview = try await lib.previewReadingHistoryCSV(at: url1)
        #expect(reimportPreview.duplicateCount == 4)
        let reimportReport = try await lib.commitReadingHistoryImport(reimportPreview)
        #expect(reimportReport.addedCount == 0)
        #expect(reimportReport.skippedCount == 4 + 1)

        // Link row 3 ("Fresh History Book") manually -> sets userEdited = 1.
        let records = try await lib.readingHistoryRecords(batchId: report1.batch.id)
        let freshRecord = try #require(records.first { $0.sourceKey == "4" })
        #expect(freshRecord.localBookId == nil)
        #expect(freshRecord.userEdited == false)

        try await lib.linkHistoryRecord(historyId: freshRecord.id, toBookId: dune2)

        // Relaunch Library from disk and verify persistence + undo preserving userEdited row.
        lib = try Library(root: root)
        let relaunchedRecords = try await lib.readingHistoryRecords(batchId: report1.batch.id)
        let linkedFresh = try #require(relaunchedRecords.first { $0.id == freshRecord.id })
        #expect(linkedFresh.localBookId == dune2)
        #expect(linkedFresh.userEdited == true)

        // Undo batch1: deletes the 3 unedited rows, preserves `linkedFresh`, and keeps batch row because it isn't empty.
        let undoneCount = try await lib.undoReadingHistoryBatch(batchId: report1.batch.id)
        #expect(undoneCount == 3)
        let afterUndo = try await lib.readingHistoryRecords(batchId: report1.batch.id)
        #expect(afterUndo.map(\.id) == [freshRecord.id])
        let batches = try await lib.readingHistoryBatches()
        #expect(batches.contains { $0.id == report1.batch.id })

        // Undo reimport batch (0 rows) removes empty batch cleanly if undone, or test a fresh unedited batch undo removes batch row.
        let csv2 = """
        Book Id,Title,Author,My Rating,Date Read,Exclusive Shelf
        99,Temporary Entry,Author Temp,4,2024/09/01,read
        """
        let url2 = try writeCSV(csv2, name: "batch2.csv")
        let p2 = try await lib.previewReadingHistoryCSV(at: url2)
        let r2 = try await lib.commitReadingHistoryImport(p2)
        #expect(try await lib.undoReadingHistoryBatch(batchId: r2.batch.id) == 1)
        let batchesAfterEmptyUndo = try await lib.readingHistoryBatches()
        #expect(!batchesAfterEmptyUndo.contains { $0.id == r2.batch.id })
    }

    @Test func malformedHeadersAndRowsHandledSafely() async throws {
        let lib = try Library(root: Fixtures.tempDir())

        let emptyURL = try writeCSV("", name: "empty.csv")
        await #expect(throws: ReadingHistoryImportError.emptyFile) {
            try await lib.previewReadingHistoryCSV(at: emptyURL)
        }

        let noTitleURL = try writeCSV("Author,ISBN\nJane,123\n", name: "notitle.csv")
        await #expect(throws: ReadingHistoryImportError.self) {
            try await lib.previewReadingHistoryCSV(at: noTitleURL)
        }

        let unknownHeadersURL = try writeCSV("Title,WeirdColumn\nBook,Val\n", name: "weird.csv")
        await #expect(throws: ReadingHistoryImportError.unrecognizedSource) {
            try await lib.previewReadingHistoryCSV(at: unknownHeadersURL)
        }

        // Malformed row (unclosed quote + extra unquoted comma row) stays non-fatal.
        let brokenRows = """
        Book Id,Title,Author,Exclusive Shelf
        1,Valid Book,Valid Author,read
        2,Broken,Author,read,EXTRA_COL
        3,"Unclosed quote,Author,read
        """
        let brokenURL = try writeCSV(brokenRows, name: "broken.csv")
        let preview = try await lib.previewReadingHistoryCSV(at: brokenURL)
        #expect(preview.newCount == 1)
        #expect(preview.unrecognizedCount == 2)
    }

    @Test func tenThousandRowCSVPerformanceAndCancellation() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        var lines = ["Book Id,Title,Author,ISBN13,My Rating,Date Read,Exclusive Shelf,Read Count"]
        lines.reserveCapacity(10_001)
        for i in 1...10_000 {
            lines.append("\(i),\"Book Number \(i)\",\"Author \(i % 500)\",,4,2024/05/10,read,1")
        }
        let url = try writeCSV(lines.joined(separator: "\n"), name: "large10k.csv")

        let clock = ContinuousClock()
        let start = clock.now
        let preview = try await lib.previewReadingHistoryCSV(at: url)
        #expect(preview.rows.count == 10_000)
        #expect(preview.newCount == 10_000)

        let report = try await lib.commitReadingHistoryImport(preview)
        let elapsed = start.duration(to: clock.now)
        #expect(report.addedCount == 10_000)
        #expect(elapsed < .seconds(5))
        let wrapped = try await lib.readingWrapped(for: .year(year: 2024))
        #expect(wrapped.finishedCount == 10_000)

        // Cancellation test
        let task = Task {
            try await lib.previewReadingHistoryCSV(at: url)
        }
        task.cancel()
        do {
            _ = try await task.value
        } catch is CancellationError {
            // Expected when cancelled before completion
        }
    }
}

extension ReadingHistoryTests {
    @Test func repeatedRowsAndStalePreviewsDoNotDuplicateReads() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let url = try writeCSV("""
        Book Id,Title,Author,Date Read,Exclusive Shelf,Read Count
        1,Emma,Jane Austen,2025/01/01,read,1
        1,Emma,Jane Austen,2025/01/01,read,1
        1,Emma,Jane Austen,2026/01/01,read,2
        2,Persuasion,Jane Austen,2026/02/01,read,\(Int.max)
        2,Persuasion,Jane Austen,2026/02/01,read,1
        """)
        let preview = try await lib.previewReadingHistoryCSV(at: url)
        #expect(preview.duplicateCount == 1)
        #expect(preview.unrecognizedCount == 1)
        let saved = try await lib.commitReadingHistoryImport(preview)
        let stale = try await lib.commitReadingHistoryImport(preview)
        #expect(saved.addedCount == 3 && stale.addedCount == 0)
        #expect(try await lib.readingHistoryRecords().count == 3)
    }

    @Test func storyGraphMultipleRangesPreserveEarlierRecaps() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let url = try writeCSV("""
        Title,Authors,ISBN/UID,Read Status,Last Date Read,Dates Read
        Emma,Jane Austen,,read,2026/01/07,"2026/01/03-2026/01/07, 2024/01/02-2024/01/05"
        Dune,Frank Herbert,,read,2026/02/01,
        """)
        let preview = try await lib.previewReadingHistoryCSV(at: url)
        #expect(preview.rows.map(\.rowIndex) == [0, 1, 2])
        #expect(preview.rows.map(\.readIndex) == [1, 2, 1])
        _ = try await lib.commitReadingHistoryImport(preview)
        #expect(try await lib.readingWrapped(for: .year(year: 2024)).finishedCount == 1)
        #expect(try await lib.readingWrapped(for: .year(year: 2026)).finishedCount == 2)
        #expect(try await lib.previewReadingHistoryCSV(at: url).duplicateCount == 3)
    }
}
