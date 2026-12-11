// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

/// A series page's footer: gaps in its numbering and the volume to read next.
public struct SeriesStatus: Sendable, Hashable {
    /// Whole-number indexes from 1 to the highest owned that no book has.
    public var missing: [Int] = []
    public var next: BookSummary?
    public init() {}
}

extension BookQuery {
    /// Ids of the next volume of each series in `seriesIn` (an SQL subquery or `?`), volumes ordered like the series page:
    /// the in-progress volume with the lowest index; else the first unfinished volume after the highest finished one;
    /// else the first volume (which may itself be finished).
    static func nextVolumeIDs(seriesIn: String) -> String {
        """
        WITH vol AS (
          SELECT b.id, b.series, coalesce(rs.progress, 0) AS p,
                 row_number() OVER (PARTITION BY b.series ORDER BY b.seriesIndex, b.sortTitle, b.id) AS n
          FROM book b LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
          WHERE b.deleted = 0 AND b.series IN (\(seriesIn))
        ), s AS (
          SELECT series, min(CASE WHEN p > 0 AND p < 1 THEN n END) AS reading, max(CASE WHEN p > 0 THEN n END) AS last
          FROM vol GROUP BY series
        ), nxt AS (
          SELECT v.series, min(v.n) AS n FROM vol v JOIN s ON s.series = v.series WHERE v.n > s.last AND v.p < 1 GROUP BY v.series
        )
        SELECT v.id FROM vol v JOIN s ON s.series = v.series LEFT JOIN nxt ON nxt.series = v.series
        WHERE v.n = coalesce(s.reading, nxt.n, 1)
        """
    }

    /// Series with at least one volume finished or in progress.
    static let startedSeries = """
        SELECT b2.series FROM readingState r2 JOIN book b2 ON b2.id = r2.bookId
        WHERE r2.deleted = 0 AND r2.progress > 0 AND b2.deleted = 0 AND b2.series IS NOT NULL
        """
}

/// One series in a scope: its first volumes (series order, for the cover stack) and aggregate reading progress.
public struct SeriesCard: Sendable, Hashable, Identifiable {
    public var name: String
    public var covers: [BookSummary]
    public var count: Int
    /// Mean progress over the series' volumes in scope (unread = 0), 0…1.
    public var progress: Double
    public var id: String { name }
    public var author: String { covers.first?.authors ?? "" }
}

extension BookQuery {
    /// One card per series among the books this query matches; books without a series are left out.
    public func seriesCards(_ db: Database) throws -> [SeriesCard] {
        let (whereSQL, args) = conditions()
        // Rank on narrow columns with one window (cnt and sp use the same ordering over the whole partition, so SQLite
        // sorts once), then read the wide columns for the few ranked rows only.
        let rows = try Row.fetchAll(db, sql: """
            WITH r AS (
              SELECT b.id, b.series,
                     row_number() OVER w AS n,
                     count(*) OVER (w ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS cnt,
                     avg(coalesce(rs.progress, 0)) OVER (w ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS sp
              FROM book b \(joins)
              WHERE \(whereSQL) AND b.series IS NOT NULL
              WINDOW w AS (PARTITION BY b.series ORDER BY b.seriesIndex, b.sortTitle, b.id)
            )
            SELECT \(BookSummary.columns), r.cnt, r.sp
            FROM r JOIN book b ON b.id = r.id LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
            WHERE r.n <= 3 ORDER BY r.series COLLATE NOCASE, r.n
            """, arguments: args)
        var cards: [SeriesCard] = []
        for row in rows {
            let book = try BookSummary(row: row)
            if cards.last?.name == book.series {
                cards[cards.count - 1].covers.append(book)
            } else {
                cards.append(SeriesCard(name: book.series ?? "", covers: [book], count: row[13], progress: row[14]))
            }
        }
        return cards
    }
}

extension Library {
    public static func seriesStatus(_ db: Database, series: String) throws -> SeriesStatus {
        let indexes = try Double.fetchAll(db, sql: "SELECT seriesIndex FROM book WHERE deleted = 0 AND series = ? AND seriesIndex IS NOT NULL",
                                          arguments: [series])
        let owned = Set(indexes.filter { $0 == $0.rounded() }.map(Int.init))
        let top = min(Int(indexes.max() ?? 0), 1000) // a year used as an index must not list a thousand gaps
        var status = SeriesStatus()
        status.missing = top < 1 ? [] : (1...top).filter { !owned.contains($0) }
        status.next = try BookSummary.fetchOne(db, sql: """
            SELECT \(BookSummary.columns)
            FROM book b LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
            WHERE b.deleted = 0 AND b.id IN (\(BookQuery.nextVolumeIDs(seriesIn: "?")))
            """, arguments: [series])
        return status
    }

    /// Live series name → book count.
    static func seriesCounts(_ db: Database) throws -> [String: Int] {
        try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: """
            SELECT series, count(*) FROM book WHERE deleted = 0 AND series IS NOT NULL GROUP BY series
            """).map { ($0[0] as String, $0[1] as Int) })
    }

    /// Import: series parsed from the title when the file has none, and the library's spelling of a known series.
    /// `names` (key → name, see `SeriesParser.canonicalNames`) learns the series of each imported book.
    static func withSeries(_ m: BookMetadata, names: inout [String: String]) -> BookMetadata {
        var m = m
        if m.series == nil, let hit = SeriesParser.parse(m.title, known: names) {
            (m.title, m.series, m.seriesIndex) = (hit.title, hit.series, hit.index)
        }
        if let s = m.series {
            let k = SeriesParser.key(s)
            m.series = names[k] ?? s
            names[k] = m.series
        }
        return m
    }

    /// One-time pass over books imported before series parsing existed: fills series parsed from titles and merges
    /// spellings of one series into the most used one. Writes go through `touchBook`, so they reindex and sync.
    // ponytail: runs once inside Library.init (app launch, main thread) over every book; fine for 20k titles, move it to
    // a background task if a much larger library ever makes first launch after the update noticeably slow.
    func backfillSeries() throws {
        guard try pool.read({ try String.fetchOne($0, sql: "SELECT value FROM meta WHERE key = 'seriesBackfill'") }) == nil else { return }
        try pool.write { db in
            guard try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'seriesBackfill'") == nil else { return }
            let rows = try Row.fetchAll(db, sql: "SELECT id, title, series, seriesIndex FROM book WHERE deleted = 0")
            let known = SeriesParser.canonicalNames(try Self.seriesCounts(db))
            typealias Fields = (title: String, series: String?, index: Double?)
            let old: [Fields] = rows.map { ($0["title"], $0["series"], $0["seriesIndex"]) }
            let planned = old.map { o -> Fields in
                guard o.series == nil, let hit = SeriesParser.parse(o.title, known: known) else { return o }
                return (hit.title, hit.series, hit.index)
            }
            let names = SeriesParser.canonicalNames(planned.reduce(into: [:]) { c, p in if let s = p.series { c[s, default: 0] += 1 } })
            for (i, var p) in planned.enumerated() {
                p.series = p.series.map { names[SeriesParser.key($0)] ?? $0 }
                guard p.title != old[i].title || p.series != old[i].series || p.index != old[i].index else { continue }
                let id: String = rows[i]["id"]
                try db.execute(sql: "UPDATE book SET title = ?, sortTitle = ?, series = ?, seriesIndex = ? WHERE id = ?",
                               arguments: [p.title, Self.sortKey(p.title), p.series, p.index, id])
                try self.touchBook(db, id)
            }
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('seriesBackfill', '1')")
        }
    }
}
