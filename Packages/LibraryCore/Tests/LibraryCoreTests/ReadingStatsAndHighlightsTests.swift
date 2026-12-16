// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Synchronization
import Testing
@testable import LibraryCore

@Suite struct ReadingStatsAndHighlightsTests {
    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }()

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private func importBook(_ lib: Library, title: String, author: String, tags: [String]) async throws -> String {
        let url = Fixtures.tempDir().appending(path: "\(title).epub")
        let epub = Fixtures.epub3(title: title)
        try Fixtures.zip(epub, to: url)
        guard case .imported(let id) = await lib.importFiles([url]).first else {
            throw TestFailure(description: "import failed for \(title)")
        }
        try await lib.updateMetadata(id, BookMetadata(title: title, authors: [Person(name: author)], tags: tags))
        return id
    }

    @Test func streaksChartsAndBookRankings() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-10T12:00:00Z")

        // Older 4-day streak (Nov 10..13)
        for day in ["2026-11-10", "2026-11-11", "2026-11-12", "2026-11-13"] {
            try await lib.recordReadingSeconds(1800, on: date("\(day)T10:00:00Z"), calendar: utc)
        }
        // Recent 2-day streak (Dec 8..9) + partial today (Dec 10)
        try await lib.recordReadingSeconds(2000, on: date("2026-12-08T09:00:00Z"), calendar: utc)
        try await lib.recordReadingSeconds(1800, on: date("2026-12-09T09:00:00Z"), calendar: utc)
        try await lib.recordReadingSeconds(300, on: now, calendar: utc)

        let beforeGoal = try await lib.readingStats(goalMinutes: 30, now: now, calendar: utc)
        #expect(beforeGoal.todaySeconds == 300)
        #expect(beforeGoal.currentStreak == 2)
        #expect(beforeGoal.longestStreak == 4)
        #expect(beforeGoal.last7Days.count == 7)
        #expect(beforeGoal.last30Days.count == 30)
        #expect(beforeGoal.monthlyHours.count == 12)
        #expect(beforeGoal.last7Days.last?.day == "2026-12-10")
        #expect(beforeGoal.last7Days.last?.seconds == 300)
        #expect(beforeGoal.monthlyHours.last?.month == "2026-12")
        #expect(beforeGoal.monthlyHours.last?.seconds == 4100)

        // Complete today's goal -> currentStreak advances to 3, longest stays 4.
        try await lib.recordReadingSeconds(1500, on: now, calendar: utc)
        let afterGoal = try await lib.readingStats(goalMinutes: 30, now: now, calendar: utc)
        #expect(afterGoal.currentStreak == 3)
        #expect(afterGoal.longestStreak == 4)

        // Books finished, reading, and top authors/tags.
        let b1 = try await importBook(lib, title: "Dune", author: "Frank Herbert", tags: ["Sci-Fi", "Classic"])
        let b2 = try await importBook(lib, title: "Dune Messiah", author: "Frank Herbert", tags: ["Sci-Fi"])
        let b3 = try await importBook(lib, title: "Foundation", author: "Isaac Asimov", tags: ["Classic"])

        try await lib.setReadingState(b1, locator: "end", progress: 1.0)
        try await lib.setReadingState(b2, locator: "ch1", progress: 0.4)
        try await lib.setReadingState(b3, locator: "end", progress: 1.0)
        // Push b3's finishedAt into 2025 to verify booksFinishedThisYear vs booksFinishedTotal.
        let lastYear = date("2025-06-01T12:00:00Z").timeIntervalSince1970
        try await lib.pool.write { db in
            try db.execute(sql: "UPDATE readingState SET finishedAt = ? WHERE bookId = ?", arguments: [lastYear, b3])
        }

        let summary = try await lib.readingStats(goalMinutes: 30, now: now, calendar: utc)
        #expect(summary.booksFinishedTotal == 2)
        #expect(summary.booksFinishedThisYear == 1)
        #expect(summary.booksReadingCount == 1)
        #expect(summary.topAuthors.first == StatRank(name: "Frank Herbert", count: 2))
        #expect(summary.topTags.count == 2)
        try await lib.deleteBook(b1)
        let updated = try await lib.readingStats(goalMinutes: 30, now: now, calendar: utc)
        #expect(updated.topAuthors == [StatRank(name: "Frank Herbert", count: 1), StatRank(name: "Isaac Asimov", count: 1)])
        #expect(updated.topTags == [StatRank(name: "Classic", count: 1), StatRank(name: "Sci-Fi", count: 1)])
    }

    @Test func legacyMigrationIsIdempotent() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let legacy = [
            "2026-12-01": 1200,
            "2026-12-02": 1800,
            "bad-key": 999,
            "2026-12-03": 0,
        ]
        try await lib.migrateLegacyReadingDays(legacy)
        try await lib.migrateLegacyReadingDays(legacy) // second call must be a no-op

        let stats = try await lib.readingStats(goalMinutes: 30, now: date("2026-12-03T12:00:00Z"), calendar: utc)
        #expect(stats.totalSeconds == 3000)
        let rowCount = try await lib.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM readingDay") }
        #expect(rowCount == 2)
    }

    @Test func globalAnnotationsSearchFilterAndAllFourExports() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let duneId = try await importBook(lib, title: "Dune", author: "Frank Herbert", tags: ["Sci-Fi", "Desert"])
        let foundId = try await importBook(lib, title: "Foundation", author: "Isaac Asimov", tags: ["Galactic"])

        let loc1 = Annotation.Location(spine: 0, start: "0/0:0", end: "0/0:12").json
        let loc2 = Annotation.Location(spine: 0, start: "0/1:0", end: "0/1:20").json
        let loc3 = Annotation.Location(spine: 1, start: "0/0:0", end: "0/0:18").json

        let h1 = try await lib.addHighlight(bookId: duneId, locator: loc1, text: "Fear is the mind-killer.", color: "yellow", note: nil)
        let h2 = try await lib.addHighlight(bookId: duneId, locator: loc2, text: "The spice must flow, \"he said\"", color: "blue", note: "Key theme\nSecond line")
        let h3 = try await lib.addHighlight(bookId: foundId, locator: loc3, text: "Violence is the last refuge of the incompetent.", color: "green", note: nil)
        let bm = try await lib.addBookmark(bookId: duneId, locator: #"{"spine":0,"offset":0}"#, text: "Bookmark")

        // Enforce deterministic descending creation order for assertions.
        try await lib.pool.write { db in
            try db.execute(sql: "UPDATE annotation SET createdAt = 1700000050 WHERE id = ?", arguments: [bm])
            try db.execute(sql: "UPDATE annotation SET createdAt = 1700000100 WHERE id = ?", arguments: [h1])
            try db.execute(sql: "UPDATE annotation SET createdAt = 1700000200 WHERE id = ?", arguments: [h2])
            try db.execute(sql: "UPDATE annotation SET createdAt = 1700000300 WHERE id = ?", arguments: [h3])
        }

        let all = try await lib.allAnnotations()
        #expect(all.count == 4)
        #expect(all[0].bookTitle == "Foundation")

        #expect(try await lib.allAnnotations(search: "mind-killer").map(\.id) == [h1])
        #expect(try await lib.allAnnotations(search: "Asimov").map(\.id) == [h3])
        #expect(try await lib.allAnnotations(bookId: duneId, type: .note).map(\.id) == [h2])
        #expect(try await lib.allAnnotations(color: "blue").map(\.id) == [h2])
        #expect(try await lib.allAnnotations(type: .highlight).count == 2)
        #expect(try await lib.allAnnotations(type: .bookmark).count == 1)

        // Markdown export (bookmarks excluded, grouped by book).
        let exportItems = all.filter { $0.type == "highlight" || $0.type == "note" }
        let md = try HighlightExporter.exportString(exportItems, format: .markdown)
        #expect(md.contains("# Foundation"))
        #expect(md.contains("# Dune"))
        #expect(md.contains("> Fear is the mind-killer."))
        #expect(md.contains("- Key theme\n  Second line"))
        #expect(!md.contains("Bookmark"))

        // Obsidian export (YAML frontmatter + wikilink heading + callouts).
        let tags = try await lib.bookTags(for: Set(exportItems.map(\.bookId)))
        let fixedNow = date("2026-12-11T10:00:00Z")
        let obs = try HighlightExporter.exportString(exportItems, format: .obsidian, tagsByBookId: tags, now: fixedNow)
        #expect(obs.hasPrefix("---\n"))
        #expect(obs.contains("title: \"Reading Highlights\""))
        #expect(obs.contains("exported: 2026-12-11T10:00:00Z"))
        #expect(obs.contains("  - \"Sci-Fi\""))
        #expect(obs.contains("## [[Dune]]"))
        #expect(obs.contains("> [!quote]\n> Fear is the mind-killer."))
        #expect(obs.contains("> [!note]\n> Key theme\n> Second line"))

        // JSON export (ISO-8601).
        let jsonData = try HighlightExporter.export(exportItems, format: .json)
        let jsonText = String(decoding: jsonData, as: UTF8.self)
        #expect(jsonText.contains("2023-11-14T"))
        let decoded = try JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]]
        #expect(decoded?.count == 3)
        #expect(decoded?.first?["bookTitle"] as? String == "Foundation")

        // CSV export (RFC 4180).
        let csv = try HighlightExporter.exportString(exportItems, format: .csv)
        #expect(csv.hasPrefix("book_title,authors,type,color,text,note,created_at\r\n"))
        #expect(csv.contains("\"The spice must flow, \"\"he said\"\"\""))
        #expect(csv.contains("\"Key theme\nSecond line\""))
        #expect(!csv.contains("Bookmark"))
        let formula = try await lib.addHighlight(bookId: foundId, locator: loc1, text: "=HYPERLINK(\"x\")", color: "yellow", note: nil)
        let risky = try HighlightExporter.exportString(try await lib.allAnnotations(search: "HYPERLINK"), format: .csv)
        #expect(risky.contains("\"'=HYPERLINK(\"\"x\"\")\""), "a leading = must not reach a spreadsheet as a formula")
        try await lib.deleteAnnotation(formula)

        // Tombstoned highlight disappears from global query.
        try await lib.deleteAnnotation(h1)
        #expect(try await lib.allAnnotations(type: .highlight).map(\.id) == [h3])
    }
}
