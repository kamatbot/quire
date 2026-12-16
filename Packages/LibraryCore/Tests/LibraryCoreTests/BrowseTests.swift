// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Synchronization
import Testing
@testable import LibraryCore

@Suite(.serialized) struct BrowseTests {

    @Test func groupingsAndCounts() async throws {
        let library = try Library(root: Fixtures.tempDir())
        try library.seedSyntheticBooks(30)
        let (first, second) = try await library.pool.read { db in
            (try String.fetchOne(db, sql: "SELECT id FROM book ORDER BY addedAt DESC LIMIT 1")!,
             try String.fetchOne(db, sql: "SELECT id FROM book ORDER BY addedAt DESC LIMIT 1 OFFSET 1")!)
        }
        try await library.setReadingState(first, locator: "x", progress: 1)
        let shelf = try await library.createCollection(named: "Shelf")
        try await library.addBook(first, toCollection: shelf)
        try await library.addBook(second, toCollection: shelf)
        try await library.deleteBook(second)

        let (c, authors, series, tags) = try await library.pool.read { db in
            (try Library.sidebarCounts(db), try Library.authors(db), try Library.series(db), try Library.tags(db))
        }
        #expect(try await library.pool.read { try Library.summary($0, id: first)?.progress } == 1)
        #expect(try await library.pool.read { try Library.summary($0, id: second) } == nil)
        #expect(c.all == 29)
        #expect(c.finished == 1)
        // Status counts agree with the grid's own filters.
        for (status, n) in [(ReadingStatus.reading, c.reading), (.unread, c.unread), (.finished, c.finished)] {
            #expect(try await library.pool.read { try BookQuery(filter: .status(status)).count($0) } == n)
        }
        #expect(c.recentlyAdded == 29) // seeded one per hour back from now
        #expect(c.collections == [BookGroup(id: shelf, name: "Shelf", count: 1)]) // deleted book not counted
        #expect(c.authors == authors.count && authors.map(\.count).reduce(0, +) == 29)
        #expect(c.series == series.count && c.tags == tags.count)
        #expect(tags.map(\.count).reduce(0, +) == 29) // one tag per synthetic book
        // Counts agree with the grid query for each group.
        for a in authors.prefix(3) {
            let n = try await library.pool.read { try BookQuery(filter: .author(a.name)).count($0) }
            #expect(n == a.count)
        }
    }

    /// The sort ORDER BY drops `x IS NULL,` for descending (DESC already ends in NULLs): same rows in the same order as before,
    /// and the v4 indexes exist.
    @Test func nullSortOrderUnchangedAndIndexed() async throws {
        let library = try Library(root: Fixtures.tempDir())
        try library.seedSyntheticBooks(40)
        try await library.pool.write { db in
            try db.execute(sql: "UPDATE book SET publishedDate = CASE WHEN rowid % 3 = 0 THEN NULL ELSE '20' || (10 + rowid % 4) END")
            try db.execute(sql: "UPDATE book SET series = CASE WHEN rowid % 2 = 0 THEN NULL ELSE 's' || (rowid % 3) END")
            for id in try String.fetchAll(db, sql: "SELECT id FROM book WHERE rowid % 4 != 0") {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO readingState (bookId, locator, progress, updatedAt, finishedAt, hlc, dirty, deleted)
                    VALUES (?, 'x', (abs(random()) % 3) / 2.0, abs(random()) % 5, CASE WHEN random() % 2 = 0 THEN NULL ELSE abs(random()) % 5 END, 'h', 0, 0)
                    """, arguments: [id])
            }
        }
        let cases: [(BookQuery.Sort, String, Bool)] = [
            (.published, "b.publishedDate", true), (.recentlyRead, "rs.updatedAt", true), (.progress, "rs.progress", true),
            (.finished, "rs.finishedAt", true), (.series, "b.series", false),
        ]
        for (sort, key, naturalDesc) in cases {
            for reversed in [false, true] {
                let tie = reversed ? " DESC" : ""
                let then = sort == .series ? "b.seriesIndex\(tie), b.sortTitle\(tie), b.id\(tie)" : "b.sortTitle\(tie), b.id\(tie)"
                let old = "\(key) IS NULL, \(key)\(naturalDesc != reversed ? " DESC" : ""), \(then)"
                let q = BookQuery(sort: sort, reversed: reversed)
                let (want, got) = try await library.pool.read { db in
                    (try String.fetchAll(db, sql: "SELECT b.id FROM book b \(q.joins) WHERE \(q.conditions().0) ORDER BY \(old)", arguments: q.conditions().1),
                     try q.fetch(db, limit: 100).map(\.id))
                }
                #expect(want == got, "sort \(sort) reversed \(reversed)")
            }
        }
        let names = try await library.pool.read { try String.fetchSet($0, sql: "SELECT name FROM sqlite_master WHERE type = 'index'") }
        #expect(names.isSuperset(of: ["book_publishedDate", "book_hlc", "book_tombstone", "collectionBook_book"]))
    }

}

// Timing runs inside the serialized LibraryCoreTests suite so it never shares the CPU with bulk import.
extension LibraryCoreTests {
    @Test func finishedDateIsTheFirstFinishAndSurvivesRereading() async throws {
        let library = try Library(root: Fixtures.tempDir())
        try library.seedSyntheticBooks(1)
        let id = try await library.pool.read { try String.fetchOne($0, sql: "SELECT id FROM book")! }
        func row() async throws -> BookSummary { try await library.pool.read { try BookQuery().fetch($0)[0] } }

        try await library.setReadingState(id, locator: "a", progress: 0.5)
        #expect(try await row().finishedAt == nil)
        #expect(try await row().lastOpenedAt != nil)
        try await library.setReadingState(id, locator: "b", progress: 1)
        let finished = try #require(try await row().finishedAt)
        try await Task.sleep(for: .milliseconds(5))
        try await library.setReadingState(id, locator: "c", progress: 0.1) // re-reading
        try await library.setReadingState(id, locator: "d", progress: 1)   // and finishing again
        #expect(try await row().finishedAt == finished)
        #expect(try await row().lastOpenedAt! > finished)
    }

    @Test func pageTurnSavesDontWakeLibraryViews() async throws {
        let library = try Library(root: Fixtures.tempDir())
        try library.seedSyntheticBooks(20)
        let id = try await library.pool.read { try String.fetchOne($0, sql: "SELECT id FROM book LIMIT 1")! }
        try await library.setReadingState(id, locator: "p1", progress: 0.300)
        let fires = Mutex(0)
        let q = BookQuery()
        let watch = Task {
            for try await _ in library.observe({ db in
                (try Library.windowSnapshot(db, q, recentCap: false), try q.fetch(db, limit: 120), try q.seriesCards(db))
            }) { fires.withLock { $0 += 1 } }
        }
        defer { watch.cancel() }
        func settle() async throws -> Int { try await Task.sleep(for: .milliseconds(300)); return fires.withLock { $0 } }
        let start = try await settle() // the initial value

        let hlc = { try await library.pool.read { try String.fetchOne($0, sql: "SELECT hlc FROM readingState WHERE bookId = ?", arguments: [id])! } }
        let hlcBefore = try await hlc()
        for (n, p) in [0.302, 0.305, 0.309].enumerated() { try await library.setReadingState(id, locator: "p\(n + 2)", progress: p) }
        #expect(try await settle() == start) // same whole percent: library views stay asleep
        let (locator, progress, dirty) = try await library.pool.read { db -> (String, Double, Int) in
            let r = try Row.fetchOne(db, sql: "SELECT locator, progress, dirty FROM readingState WHERE bookId = ?", arguments: [id])!
            return (r[0], r[1], r[2])
        }
        #expect(locator == "p4") // the resume position is exact
        #expect(progress == 0.300)
        #expect(dirty == 1) // and it still syncs
        #expect(try await hlc() > hlcBefore)

        try await library.setReadingState(id, locator: "p5", progress: 0.31) // next whole percent
        #expect(try await settle() > start)
        let shown = try await library.pool.read { try Double.fetchOne($0, sql: "SELECT progress FROM readingState WHERE bookId = ?", arguments: [id])! }
        #expect(shown == 0.31)
    }

    @Test func everySortRunsBothWaysWithBlanksLast() async throws {
        let library = try Library(root: Fixtures.tempDir())
        try library.seedSyntheticBooks(6)
        let ids = try await library.pool.read { try String.fetchAll($0, sql: "SELECT id FROM book ORDER BY sortTitle") }
        try await library.setReadingState(ids[0], locator: "x", progress: 1)
        try await Task.sleep(for: .milliseconds(5))
        try await library.setReadingState(ids[3], locator: "x", progress: 1)
        func order(_ sort: BookQuery.Sort, reversed: Bool) async throws -> [String] {
            try await library.pool.read { try BookQuery(sort: sort, reversed: reversed).fetch($0).map(\.id) }
        }
        #expect(try await order(.title, reversed: false) == ids)
        #expect(try await order(.title, reversed: true) == ids.reversed())
        let finished = try await order(.finished, reversed: false)
        #expect(Array(finished.prefix(2)) == [ids[3], ids[0]]) // newest finish first, unfinished after
        let oldestFirst = try await order(.finished, reversed: true)
        #expect(Array(oldestFirst.prefix(2)) == [ids[0], ids[3]])
        #expect(Set(oldestFirst.suffix(4)) == Set(ids).subtracting([ids[0], ids[3]])) // still last
        for sort in [BookQuery.Sort.author, .dateAdded, .recentlyRead, .progress, .series, .published, .size, .format] {
            for reversed in [false, true] { #expect(try await order(sort, reversed: reversed).count == 6) }
        }
    }

    @Test func windowSnapshotIgnoresDirtyFlips() async throws {
        let library = try Library(root: Fixtures.tempDir())
        try library.seedSyntheticBooks(10)
        let id = try await library.pool.read { try String.fetchOne($0, sql: "SELECT id FROM book LIMIT 1")! }
        try await library.setReadingState(id, locator: "x", progress: 0.5)
        let q = BookQuery()
        let snap = { try await library.pool.read { try Library.windowSnapshot($0, q, recentCap: true) } }
        let before = try await snap()
        #expect(before.count == 10)
        #expect(before.count == (try await library.pool.read { try Library.recentlyAddedCount($0) }))
        try await library.pool.write { try $0.execute(sql: "UPDATE readingState SET dirty = 0") } // what a sync does
        #expect(try await snap() == before)
        try await library.setReadingState(id, locator: "y", progress: 0.6) // a page turn
        #expect(try await snap() != before)
    }

    @Test func browseQueriesAt20k() async throws {
        let library = try Library(root: Fixtures.tempDir())
        try library.seedSyntheticBooks(20_000)
        let shelf = try await library.createCollection(named: "Shelf")
        let ids = try await library.books(BookQuery(), limit: 500).map(\.id)
        for id in ids { try await library.addBook(id, toCollection: shelf) }

        func time(_ label: String, _ body: @escaping @Sendable (Database) throws -> Int) async throws {
            _ = try await library.pool.read(body) // warm
            var samples: [Double] = []
            var rows = 0
            for _ in 0..<7 {
                let t = ContinuousClock.now
                rows = try await library.pool.read(body)
                let d = ContinuousClock.now - t
                samples.append(Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000)
            }
            let median = samples.sorted()[samples.count / 2]
            print("⏱ \(label): \(rows), median \(String(format: "%.2f", median)) ms (limit 30 ms)")
            #expect(median < 30, "\(label) median \(median) ms")
        }
        try await time("sidebarCounts") { try Library.sidebarCounts($0).all }
        try await time("authors") { try Library.authors($0).count }
        try await time("series") { try Library.series($0).count }
        try await time("tags") { try Library.tags($0).count }
        try await time("collections") { try Library.collections($0).first?.count ?? 0 }
    }
}
