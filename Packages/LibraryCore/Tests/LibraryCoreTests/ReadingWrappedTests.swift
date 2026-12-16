// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct ReadingWrappedTests {
    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }()

    private let pacific: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }()

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private func importBook(_ lib: Library, title: String, author: String, isbn: String? = nil) async throws -> String {
        let url = Fixtures.tempDir().appending(path: "\(UUID().uuidString).epub")
        try Fixtures.zip(Fixtures.epub3(title: title), to: url)
        guard case .imported(let id) = await lib.importFiles([url]).first else {
            throw TestFailure(description: "import failed")
        }
        try await lib.updateMetadata(id, BookMetadata(title: title, authors: [Person(name: author)], isbn: isbn))
        return id
    }

    @Test func wrappedPeriodBoundsAndLabels() {
        let febLeap = WrappedPeriod.month(year: 2024, month: 2)
        #expect(febLeap.startDay == "2024-02-01")
        #expect(febLeap.endDay == "2024-02-29")
        #expect(febLeap.label == "February 2024")

        let dec = WrappedPeriod.month(year: 2026, month: 12)
        #expect(dec.startDay == "2026-12-01")
        #expect(dec.endDay == "2026-12-31")
        #expect(dec.label == "December 2026")

        let year = WrappedPeriod.year(year: 2026)
        #expect(year.startDay == "2026-01-01")
        #expect(year.endDay == "2026-12-31")
        #expect(year.label == "2026")
    }

    @Test func emptyMonthAndSparseHistoryFallback() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let empty = try await lib.readingWrapped(for: .month(year: 2026, month: 11), calendar: utc)
        #expect(empty.hasAnyActivity == false)
        #expect(empty.activeReadingSeconds == 0)
        #expect(empty.activeListeningSeconds == 0)
        #expect(empty.activeDays == 0)
        #expect(empty.finishedCount == 0)
        #expect(empty.personality.slug == "reader-in-progress")
        #expect(empty.personality.hasSufficientEvidence == false)

        // Sparse activity (2 sessions, 1 finished book) stays neutral fallback.
        try await lib.recordReadingSeconds(300, on: date("2026-11-02T23:00:00Z"), calendar: utc)
        try await lib.recordReadingSeconds(300, on: date("2026-11-03T23:00:00Z"), calendar: utc)
        let b1 = try await importBook(lib, title: "Sparse Book", author: "A. Author")
        try await lib.setReadingState(b1, locator: "end", progress: 1.0)
        try await lib.pool.write { db in
            try db.execute(
                sql: "UPDATE readingState SET finishedAt = ? WHERE bookId = ?",
                arguments: [date("2026-11-03T23:30:00Z").timeIntervalSince1970, b1]
            )
        }

        let sparse = try await lib.readingWrapped(for: .month(year: 2026, month: 11), calendar: utc)
        #expect(sparse.hasAnyActivity == true)
        #expect(sparse.activeReadingSeconds == 600)
        #expect(sparse.activeDays == 2)
        #expect(sparse.finishedCount == 1)
        #expect(sparse.personality.slug == "reader-in-progress")
        #expect(sparse.personality.hasSufficientEvidence == false)
    }

    @Test func gregorianRecapIncludesLocalCalendarSessions() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        var calendar = Calendar(identifier: .buddhist)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Bangkok"))
        let start = date("2025-12-31T16:59:30Z")
        try await lib.recordReadingSeconds(90, on: start, calendar: calendar)
        let january = try await lib.readingWrapped(for: .month(year: 2026, month: 1), calendar: calendar)
        #expect(january.activeReadingSeconds == 60)
        #expect(january.activeDays == 1)
        #expect(january.readingSessionCount == 1)
    }

    @Test func readingVsListeningSeparationAndYearBoundary() async throws {
        let lib = try Library(root: Fixtures.tempDir())

        // 2026-01-01T02:00:00Z is Dec 31, 2025 18:00 in America/Los_Angeles!
        let boundary = date("2026-01-01T02:00:00Z")
        try await lib.recordReadingSeconds(900, on: boundary, bookId: "b-read", isListening: false, calendar: pacific)
        try await lib.recordReadingSeconds(1200, on: date("2026-01-05T10:00:00Z"), bookId: "b-listen", isListening: true, calendar: pacific)

        // Only listening in 2026 (in Pacific): reading must remain 0!
        let jan2026Pacific = try await lib.readingWrapped(for: .month(year: 2026, month: 1), calendar: pacific)
        #expect(jan2026Pacific.activeReadingSeconds == 0)
        #expect(jan2026Pacific.activeDays == 0)
        #expect(jan2026Pacific.activeListeningSeconds == 1200)
        #expect(jan2026Pacific.listeningSessionCount == 1)
        #expect(jan2026Pacific.readingSessionCount == 0)

        // Boundary reading session belongs to Dec 2025 in Pacific.
        let dec2025Pacific = try await lib.readingWrapped(for: .month(year: 2025, month: 12), calendar: pacific)
        #expect(dec2025Pacific.activeReadingSeconds == 900)
        #expect(dec2025Pacific.activeDays == 1)
        #expect(dec2025Pacific.activeListeningSeconds == 0)
    }

    @Test func deduplicatesFinishedBooksAcrossLocalAndHistory() async throws {
        let lib = try Library(root: Fixtures.tempDir())

        // Local finished book 1 (with ISBN) finished in May 2026.
        let b1 = try await importBook(lib, title: "Dune", author: "Frank Herbert", isbn: "9780441172719")
        try await lib.setReadingState(b1, locator: "end", progress: 1.0)
        try await lib.pool.write { db in
            try db.execute(
                sql: "UPDATE readingState SET finishedAt = ? WHERE bookId = ?",
                arguments: [date("2026-05-15T12:00:00Z").timeIntervalSince1970, b1]
            )
        }

        // History CSV has:
        // - Dune (same ISBN -> matches local b1, must count once!)
        // - Piranesi (history-only finished in 2026-05, precision = month -> included in May 2026 & Year 2026)
        // - Year-only finished book (2026, precision = year -> included in Year 2026, NOT in May 2026)
        let csv = """
        Book Id,Title,Author,ISBN13,My Rating,Date Read,Exclusive Shelf,Read Count
        1,Dune,Frank Herbert,="9780441172719",5,2026/05/15,read,1
        2,Piranesi,Susanna Clarke,,4,2026/05,read,1
        3,Year Only Book,Some Author,,5,2026,read,1
        """
        let url = Fixtures.tempDir().appending(path: "history.csv")
        try Data(csv.utf8).write(to: url)
        let preview = try await lib.previewReadingHistoryCSV(at: url)
        let report = try await lib.commitReadingHistoryImport(preview)
        #expect(report.addedCount == 3)
        #expect(report.linkedCount == 1)

        let may2026 = try await lib.readingWrapped(for: .month(year: 2026, month: 5), calendar: utc)
        #expect(may2026.finishedCount == 2) // Dune (merged) + Piranesi
        #expect(Set(may2026.finishedBooks.map(\.title)) == ["Dune", "Piranesi"])
        let duneEntry = try #require(may2026.finishedBooks.first { $0.title == "Dune" })
        #expect(duneEntry.source == .both)
        #expect(duneEntry.rating == 5.0)

        let year2026 = try await lib.readingWrapped(for: .year(year: 2026), calendar: utc)
        #expect(year2026.finishedCount == 3)
        #expect(year2026.personality.slug == "deep-finisher")
        #expect(year2026.personality.hasSufficientEvidence == true)
    }

    @Test func personalityRulesAllArchetypes() async throws {
        // Late-night reader: >= 5 sessions, >= 60% in lateNight (22..4)
        let late = ReaderPersonality.evaluate(
            readingSessionCount: 5,
            lateNightSessionCount: 3,
            morningSessionCount: 1,
            activeDays: 3,
            daysWithAtLeastTenMinutes: 2,
            finishedCount: 1
        )
        #expect(late.slug == "late-night-reader")
        #expect(late.hasSufficientEvidence == true)
        #expect(!late.reasons.isEmpty)

        // Morning reader: >= 5 sessions, >= 60% in morning (5..11)
        let morning = ReaderPersonality.evaluate(
            readingSessionCount: 5,
            lateNightSessionCount: 0,
            morningSessionCount: 3,
            activeDays: 3,
            daysWithAtLeastTenMinutes: 2,
            finishedCount: 0
        )
        #expect(morning.slug == "morning-reader")
        #expect(morning.hasSufficientEvidence == true)

        // Steady reader: >= 7 active days OR >= 5 days >= 10 min
        let steady = ReaderPersonality.evaluate(
            readingSessionCount: 5,
            lateNightSessionCount: 2,
            morningSessionCount: 2,
            activeDays: 5,
            daysWithAtLeastTenMinutes: 5,
            finishedCount: 1
        )
        #expect(steady.slug == "steady-reader")
        #expect(steady.hasSufficientEvidence == true)

        // Deep finisher: >= 3 finished books
        let finisher = ReaderPersonality.evaluate(
            readingSessionCount: 2,
            lateNightSessionCount: 2,
            morningSessionCount: 0,
            activeDays: 2,
            daysWithAtLeastTenMinutes: 2,
            finishedCount: 3
        )
        #expect(finisher.slug == "deep-finisher")
        #expect(finisher.hasSufficientEvidence == true)

        // Test live DB session bucketing (`lateNight` at 23:00 and `morning` at 08:00).
        let lib = try Library(root: Fixtures.tempDir())
        for day in 1...4 {
            try await lib.recordReadingSeconds(600, on: date("2026-08-0\(day)T23:30:00Z"), calendar: utc)
        }
        try await lib.recordReadingSeconds(600, on: date("2026-08-05T14:00:00Z"), calendar: utc)
        let report = try await lib.readingWrapped(for: .month(year: 2026, month: 8), calendar: utc)
        #expect(report.personality.slug == "late-night-reader")
        #expect(report.readingSessionCount == 5)
    }

    @Test func readingSessionPrunesOldestRowsPastTenThousand() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        // Seed 10,002 rows directly for speed, then verify recordReadingSeconds prunes to <= 10,000 keeping newest.
        try await lib.pool.write { db in
            for i in 0..<10_002 {
                let day = i < 5 ? "2020-01-01" : "2026-06-01"
                try db.run("""
                    INSERT INTO readingSession (id, bookId, activeSeconds, localDate, timeBucket, isListening)
                    VALUES (?, NULL, 60, ?, 'evening', 0)
                    """, ["seed-\(i)", day])
            }
        }
        try await lib.recordReadingSeconds(120, on: date("2026-12-01T19:00:00Z"), calendar: utc)
        let count = try await lib.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM readingSession") }
        #expect(count == 10_000)
        let oldRemaining = try await lib.pool.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM readingSession WHERE localDate = '2020-01-01'")
        }
        #expect(oldRemaining == 2) // 10,003 - 10,000 = 3 oldest rows deleted (leaving 2 of 5 from 2020-01-01)
    }

    @Test func shelfRoastGeneratorIsDeterministicBoundedAndLocal() {
        let two = [
            ShelfWork(title: "Dune", author: "Frank Herbert"),
            ShelfWork(title: "Piranesi", author: "Susanna Clarke"),
        ]
        #expect(ShelfRoastGenerator.roast(for: two) == nil)

        let seven = (1...7).map { ShelfWork(title: "Book \($0)", author: "Author \($0)") }
        #expect(ShelfRoastGenerator.roast(for: seven) == nil)

        let four = [
            ShelfWork(title: "Dune", author: "Frank Herbert"),
            ShelfWork(title: "Piranesi", author: "Susanna Clarke"),
            ShelfWork(title: "Good Omens", author: "Terry Pratchett"),
            ShelfWork(title: "Middlemarch", author: "George Eliot"),
        ]
        let r0a = ShelfRoastGenerator.roast(for: four, variant: 0)
        let r0b = ShelfRoastGenerator.roast(for: four, variant: 0)
        let r1 = ShelfRoastGenerator.roast(for: four, variant: 1)
        #expect(r0a != nil)
        #expect(r0a == r0b)
        #expect(r0a != r1)
        #expect(r0a?.booksReferenced == ["Dune", "Piranesi", "Good Omens", "Middlemarch"])
    }
}

extension ReadingWrappedTests {
    @Test func splitAtLocalNewYearAndKeepListeningOutOfSyncedGoals() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let start = date("2026-01-01T07:59:00Z")
        try await lib.recordReadingSeconds(180, on: start, bookId: "reading", calendar: pacific)
        try await lib.recordReadingSeconds(240, on: start, bookId: "audio", isListening: true, calendar: pacific)
        let dec = try await lib.readingWrapped(for: .year(year: 2025), calendar: pacific)
        let jan = try await lib.readingWrapped(for: .month(year: 2026, month: 1), calendar: pacific)
        #expect(dec.activeReadingSeconds == 60 && dec.activeListeningSeconds == 60)
        #expect(jan.activeReadingSeconds == 120 && jan.activeListeningSeconds == 180)
        let goals = try await lib.pool.read { try Library.dayTotals($0) }
        #expect(goals == ["2025-12-31": 60, "2026-01-01": 120])
    }
}
