// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CryptoKit
import Foundation
import GRDB
import Testing
@testable import LibraryCore

/// The faster queries return what the old SQL returned, on data with NULLs, ties, tombstones and books without reading state.
@Suite(.serialized) struct QueryEquivalenceTests {
    static func seeded(_ n: Int = 90) async throws -> Library {
        let library = try Library(root: Fixtures.tempDir())
        try library.seedSyntheticBooks(n)
        try await library.pool.write { db in
            try db.execute(sql: """
                UPDATE book SET series = CASE WHEN rowid % 3 = 0 THEN NULL ELSE 'S' || (rowid % 6) END,
                    seriesIndex = CASE WHEN rowid % 4 = 0 THEN NULL ELSE rowid % 5 END,
                    publishedDate = CASE WHEN rowid % 3 = 1 THEN NULL ELSE '20' || (10 + rowid % 4) END;
                UPDATE book SET series = 's0' WHERE rowid % 12 = 5; -- same series, other case
                """)
            for id in try String.fetchAll(db, sql: "SELECT id FROM book WHERE rowid % 3 != 0") {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO readingState (bookId, locator, progress, updatedAt, finishedAt, hlc, dirty, deleted)
                    VALUES (?, 'x', (abs(random()) % 3) / 2.0, abs(random()) % 5, CASE WHEN random() % 2 = 0 THEN NULL ELSE abs(random()) % 5 END, 'h', 0, abs(random()) % 9 = 0)
                    """, arguments: [id])
            }
            try db.execute(sql: "UPDATE book SET deleted = 1 WHERE rowid % 11 = 2")
            for c in ["c1", "c2", "c3"] {
                try db.execute(sql: "INSERT INTO collection (id, name, createdAt, hlc) VALUES (?, ?, 0, 'h')", arguments: [c, "Col " + c])
            }
            try db.execute(sql: "INSERT INTO collectionBook SELECT 'c' || (rowid % 3 + 1), id FROM book WHERE rowid % 2 = 0")
        }
        return library
    }

    @Test func pagesMatchTheOldOrderBy() async throws {
        let library = try await Self.seeded()
        let nullable: [BookQuery.Sort: (String, Bool)] = [
            .series: ("b.series", false), .recentlyRead: ("rs.updatedAt", true), .progress: ("rs.progress", true),
            .finished: ("rs.finishedAt", true), .published: ("b.publishedDate", true),
        ]
        let plain: [BookQuery.Sort: (String, Bool)] = [
            .title: ("b.sortTitle", false), .author: ("b.authorSort", false), .format: ("b.format", false),
            .dateAdded: ("b.addedAt", true), .size: ("b.fileSize", true),
        ]
        let author = try await library.pool.read { try String.fetchOne($0, sql: "SELECT name FROM author LIMIT 1")! }
        let filters: [BookQuery.Filter] = [.all, .status(.reading), .status(.finished), .status(.unread), .series("S1"), .author(author), .format(.epub)]
        for filter in filters {
            for (sort, (key, naturalDesc)) in nullable.merging(plain, uniquingKeysWith: { a, _ in a }) {
                for reversed in [false, true] {
                    let tie = reversed ? " DESC" : ""
                    let then = sort == .series ? "b.seriesIndex\(tie), b.sortTitle\(tie), b.id\(tie)"
                        : [.title, .dateAdded].contains(sort) ? "b.id\(tie)" : "b.sortTitle\(tie), b.id\(tie)"
                    let isNullable = nullable[sort] != nil
                    var old = (isNullable ? "\(key) IS NULL, " : "") + "\(key)\(naturalDesc != reversed ? " DESC" : ""), \(then)"
                    if case .series = filter, sort == .title, !reversed { old = "b.seriesIndex, b.sortTitle, b.id" } // series page order
                    let q = BookQuery(filter: filter, sort: sort, reversed: reversed), order = old
                    for (offset, limit) in [(0, 5), (3, 7), (20, 10), (45, 100), (200, 5)] {
                        let (want, got) = try await library.pool.read { db in
                            (try String.fetchAll(db, sql: """
                                SELECT b.id FROM book b \(q.joins) WHERE \(q.conditions().0) ORDER BY \(order) LIMIT ? OFFSET ?
                                """, arguments: q.conditions().1 + [limit, offset]),
                             try q.fetch(db, offset: offset, limit: limit).map(\.id))
                        }
                        #expect(want == got, "\(filter) \(sort) reversed \(reversed) @\(offset)")
                    }
                }
            }
        }
    }

    @Test func ascendingNullSortsAreServedByIndexes() async throws {
        let library = try await Self.seeded(200)
        try await library.pool.read { db in
            for (sort, reversed) in [(BookQuery.Sort.series, false), (.published, true), (.title, false), (.size, true)] {
                var sqls: [String] = []
                db.trace(options: .statement) { if case .statement(let s) = $0 { sqls.append(s.expandedSQL) } }
                _ = try BookQuery(sort: sort, reversed: reversed).fetch(db, offset: 100, limit: 20)
                db.trace(options: []) { _ in }
                for sql in sqls where sql.contains("ORDER BY") {
                    let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql).map { $0["detail"] as String }.joined(separator: " | ")
                    // the outer re-sort of the 20 page rows is the only sorter allowed
                    #expect(plan.components(separatedBy: "TEMP B-TREE").count <= 2, "\(sort) \(reversed): \(plan)")
                    #expect(!plan.contains("SCAN b USING INDEX book_fileSHA"), "\(plan)")
                }
            }
        }
    }

    @Test func sidebarAndCollectionCountsMatchTheOldSQL() async throws {
        let library = try await Self.seeded()
        try await library.pool.read { db in
            let c = try Library.sidebarCounts(db)
            let oldStatus = try Row.fetchOne(db, sql: """
                SELECT total(rs.progress > 0 AND rs.progress < 1), total(rs.progress >= 1)
                FROM readingState rs JOIN book b ON b.id = rs.bookId AND b.deleted = 0 WHERE rs.deleted = 0
                """)!
            #expect(c.reading == Int(oldStatus[0] as Double) && c.finished == Int(oldStatus[1] as Double))
            #expect(c.authors == (try Int.fetchOne(db, sql: """
                SELECT count(*) FROM author a WHERE EXISTS
                  (SELECT 1 FROM bookAuthor ba JOIN book b ON b.id = ba.bookId AND b.deleted = 0 WHERE ba.authorId = a.id)
                """)!))
            #expect(c.tags == (try Int.fetchOne(db, sql: """
                SELECT count(*) FROM tag t WHERE EXISTS
                  (SELECT 1 FROM bookTag bt JOIN book b ON b.id = bt.bookId AND b.deleted = 0 WHERE bt.tagId = t.id)
                """)!))
            let oldCollections = try BookGroup.fetchAll(db, sql: """
                SELECT c.id, c.name, count(b.id) AS count FROM collection c
                LEFT JOIN collectionBook cb ON cb.collectionId = c.id
                LEFT JOIN book b ON b.id = cb.bookId AND b.deleted = 0
                WHERE c.deleted = 0 GROUP BY c.id ORDER BY c.name
                """)
            #expect(c.collections == oldCollections && !oldCollections.isEmpty)
            #expect(c.collections.map(\.count).reduce(0, +) > 0)
        }
    }

    /// The previous nextVolumeIDs (correlated subquery) and the new one pick the same volumes, including unstarted series.
    @Test func nextVolumesMatchTheOldSQL() async throws {
        let library = try await Self.seeded(150)
        let old = """
            WITH vol AS (
              SELECT b.id, b.series, coalesce(rs.progress, 0) AS p,
                     row_number() OVER (PARTITION BY b.series ORDER BY b.seriesIndex, b.sortTitle, b.id) AS n
              FROM book b LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
              WHERE b.deleted = 0 AND b.series IN (SELECT DISTINCT series FROM book WHERE series IS NOT NULL)
            ), s AS (
              SELECT series, min(CASE WHEN p > 0 AND p < 1 THEN n END) AS reading, max(CASE WHEN p > 0 THEN n END) AS last
              FROM vol GROUP BY series
            )
            SELECT v.id FROM vol v JOIN s ON s.series = v.series
            WHERE v.n = coalesce(s.reading, (SELECT min(w.n) FROM vol w WHERE w.series = v.series AND w.n > s.last AND w.p < 1), 1)
            ORDER BY v.id
            """
        let new = "SELECT DISTINCT x.id FROM (" + BookQuery.nextVolumeIDs(seriesIn: "SELECT DISTINCT series FROM book WHERE series IS NOT NULL") + ") x ORDER BY x.id"
        try await library.pool.read { db in
            let want = try String.fetchAll(db, sql: old), got = try String.fetchAll(db, sql: new)
            #expect(want == got && !want.isEmpty)
        }
    }

    @Test func seriesCardsMatchTheOldSQL() async throws {
        let library = try await Self.seeded(150)
        for filter in [BookQuery.Filter.all, .status(.reading), .format(.epub)] {
            let q = BookQuery(filter: filter)
            try await library.pool.read { db in
                let (whereSQL, args) = q.conditions()
                let rows = try Row.fetchAll(db, sql: """
                    WITH r AS (
                      SELECT \(BookSummary.columns),
                             row_number() OVER (PARTITION BY b.series ORDER BY b.seriesIndex, b.sortTitle, b.id) AS n,
                             count(*) OVER (PARTITION BY b.series) AS cnt,
                             avg(coalesce(rs.progress, 0)) OVER (PARTITION BY b.series) AS sp
                      FROM book b \(q.joins) WHERE \(whereSQL) AND b.series IS NOT NULL
                    )
                    SELECT * FROM r WHERE n <= 3 ORDER BY series COLLATE NOCASE, n
                    """, arguments: args)
                var want: [SeriesCard] = []
                for row in rows {
                    let book = try BookSummary(row: row)
                    if want.last?.name == book.series { want[want.count - 1].covers.append(book) }
                    else { want.append(SeriesCard(name: book.series ?? "", covers: [book], count: row["cnt"], progress: row["sp"])) }
                }
                let got = try q.seriesCards(db)
                #expect(got.map(\.name) == want.map(\.name) && got.map(\.count) == want.map(\.count), "\(filter)")
                #expect(got.map(\.covers) == want.map(\.covers), "\(filter)")
                // The mean may differ in the last bits (summation order inside SQLite).
                #expect(zip(got, want).allSatisfy { abs($0.progress - $1.progress) < 1e-9 }, "\(filter)")
                #expect(!want.isEmpty)
            }
        }
    }

    @Test func groupCardsKeepTheFirstThreeLiveCoversAndAllProgress() async throws {
        let library = try await Self.seeded()
        try await library.pool.write { db in
            // Several shared authors, including two with the same sort key, and a deleted-only group.
            try db.execute(sql: """
                INSERT INTO author(name, sortName) VALUES ('A', 'Twin'), ('B', 'Twin'), ('Gone', 'Gone');
                INSERT INTO bookAuthor
                SELECT b.id, a.id, 1 FROM book b JOIN author a
                WHERE a.name = 'A' OR (a.name = 'B' AND b.rowid % 2 = 0) OR (a.name = 'Gone' AND b.deleted = 1)
                """)
        }
        try await library.pool.read { db in
            for (edges, key, groups, sort, cards) in [
                ("bookAuthor", "authorId", "author", "g.sortName", try Library.authorCards(db)),
                ("bookTag", "tagId", "tag", "g.name", try Library.tagCards(db))
            ] {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT \(BookSummary.columns), g.name
                    FROM \(edges) e JOIN \(groups) g ON g.id = e.\(key)
                    JOIN book b ON b.id = e.bookId
                    LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
                    WHERE b.deleted = 0
                    ORDER BY \(sort) COLLATE NOCASE, g.id, b.coverSHA IS NULL, b.series, b.seriesIndex, b.sortTitle, b.id
                    """)
                let grouped = Dictionary(grouping: rows) { $0[13] as String }
                #expect(cards.map(\.name) == rows.map { $0[13] as String }.reduce(into: [String]()) {
                    if $0.last != $1 { $0.append($1) }
                })
                for card in cards {
                    let books = try #require(grouped[card.name]).map(BookSummary.init(row:))
                    #expect(card.covers == Array(books.prefix(3)))
                    #expect(card.count == books.count)
                    let mean = books.reduce(0.0) { $0 + ($1.progress ?? 0) } / Double(books.count)
                    #expect(abs(card.progress - mean) < 1e-9)
                }
            }
        }
    }

    @Test func spotlightSummaryMatchesBoundedFetch() async throws {
        for size in [0, 24] {
            let library = try await Self.seeded(size)
            for limit in [0, 1, 10, 100] {
                let summary = try await library.recentBookSummary(limit: limit)
                let books = try await library.books(BookQuery(sort: .dateAdded), limit: limit)
                #expect(summary.count == books.count)
                #expect(summary.newest == (books.first?.addedAt ?? 0))
            }
        }
    }

    @Test func collectionMenuEmitsOnlyOnRealChanges() async throws {
        let library = try Library(root: Fixtures.tempDir())
        try library.seedSyntheticBooks(3)
        let ids = try await library.books(BookQuery()).map(\.id)
        let shelf = try await library.createCollection(named: "Shelf")
        var it = library.observeCollectionMenu().makeAsyncIterator()
        let first = try #require(try await it.next())
        #expect(first.items.map(\.name) == ["Shelf"] && !first.contains(ids[0], in: shelf))
        try await library.addBook(ids[0], toCollection: shelf) // membership only: no new value
        #expect(first.contains(ids[0], in: shelf) && !first.contains(ids[1], in: shelf)) // read live
        try await library.renameCollection(shelf, to: "Renamed")
        let second = try #require(try await it.next())
        #expect(second.items.map(\.name) == ["Renamed"]) // the next emission is the rename, not the add
        #expect(try await library.collectionIDs(containing: ids[0]) == [shelf])
        let plan = try await library.pool.read {
            try Row.fetchAll($0, sql: "EXPLAIN QUERY PLAN SELECT cb.collectionId FROM collectionBook cb JOIN collection c ON c.id = cb.collectionId WHERE cb.bookId = ? AND c.deleted = 0",
                             arguments: [ids[0]]).map { $0["detail"] as String }.joined()
        }
        #expect(plan.contains("collectionBook_book"))
    }

    @Test func insertBookIsOneRowWriteAndSyncedBooksArriveClean() async throws {
        let library = try Library(root: Fixtures.tempDir())
        let sha = SHA256.hash(data: Data("x".utf8)).hex
        try await library.pool.write { db in
            let m = BookMetadata(title: "The Title", authors: [Person(name: "Jane Doe"), Person(name: "Al Roe")], tags: ["t"])
            _ = try Library.insertBook(db, id: "a", metadata: m, format: .epub, fileSHA: sha, fileSize: 1, coverSHA: nil, manifest: nil,
                                       hlc: library.clock.now(), dirty: false, coverBlob: sha)
            let row = try Row.fetchOne(db, sql: "SELECT authors, authorSort, dirty, coverBlob FROM book WHERE id = 'a'")!
            #expect(row[0] as String == "Jane Doe & Al Roe" && row[1] as String == "doe, jane" && row[2] as Bool == false && row[3] as String == sha)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM bookAuthor WHERE bookId = 'a'") == 2)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM bookSearch WHERE bookSearch MATCH 'doe'") == 1)
        }
    }
}
