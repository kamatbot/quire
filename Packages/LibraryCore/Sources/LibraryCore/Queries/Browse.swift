// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers

/// One row of a grouping list (an author, a series, a tag or a collection) with its live book count.
public struct BookGroup: Sendable, Hashable, Identifiable, FetchableRecord, Decodable {
    /// Collection id for collections; the name itself for authors, series and tags.
    public var id: String
    public var name: String
    public var count: Int
}

/// Everything the sidebar shows, fetched in one read so it can be observed as one value.
public struct SidebarCounts: Sendable, Hashable {
    public var all = 0, reading = 0, unread = 0, finished = 0, recentlyAdded = 0
    public var authors = 0, series = 0, tags = 0
    public var upNext = 0
    public var collections: [BookGroup] = []
    public init() {}
}

extension Library {
    /// "Recently Added" = added within this window.
    public static let recentlyAddedWindow: TimeInterval = 30 * 24 * 3600

    public static func sidebarCounts(_ db: Database, now: Date = Date()) throws -> SidebarCounts {
        var c = SidebarCounts()
        // Every count walks a partial index or the small readingState table; unread is the remainder
        // (progress is CHECKed to 0...1, so the three status predicates of BookQuery partition the library).
        c.all = try Int.fetchOne(db, sql: "SELECT count(*) FROM book WHERE deleted = 0")!
        c.recentlyAdded = try Int.fetchOne(db, sql: "SELECT count(*) FROM book WHERE deleted = 0 AND addedAt >= ?",
                                           arguments: [now.timeIntervalSince1970 - recentlyAddedWindow])!
        // Tombstoned books are a small set (book_tombstone), so `NOT IN` beats probing `book` for every state / edge.
        // (Foreign keys guarantee every readingState / bookAuthor / bookTag row has a book.)
        let status = try Row.fetchOne(db, sql: """
            SELECT total(progress > 0 AND progress < 1), total(progress >= 1)
            FROM readingState WHERE deleted = 0 AND bookId NOT IN (SELECT id FROM book WHERE deleted = 1)
            """)!
        c.reading = Int(status[0] as Double)
        c.finished = Int(status[1] as Double)
        c.unread = c.all - c.reading - c.finished
        // EXISTS stops at the first live book per author/tag instead of reading every edge.
        c.authors = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM author a WHERE EXISTS
              (SELECT 1 FROM bookAuthor ba WHERE ba.authorId = a.id AND ba.bookId NOT IN (SELECT id FROM book WHERE deleted = 1))
            """)!
        c.series = try Int.fetchOne(db, sql: "SELECT count(DISTINCT series) FROM book WHERE deleted = 0 AND series IS NOT NULL") ?? 0
        c.tags = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM tag t WHERE EXISTS
              (SELECT 1 FROM bookTag bt WHERE bt.tagId = t.id AND bt.bookId NOT IN (SELECT id FROM book WHERE deleted = 1))
            """)!
        c.collections = try collections(db)
        c.upNext = try BookQuery(filter: .upNext).count(db)
        return c
    }

    // Authors and tags walk their covering (id, bookId) index and drop tombstoned books with one small set
    // (a scan for deleted = 1), instead of probing `book` 20k times by text id: ~5 ms vs ~14 ms at 20k books.
    public static func authors(_ db: Database) throws -> [BookGroup] {
        try BookGroup.fetchAll(db, sql: """
            SELECT a.name AS id, a.name, count(*) AS count
            FROM bookAuthor ba JOIN author a ON a.id = ba.authorId
            WHERE ba.bookId NOT IN (SELECT id FROM book WHERE deleted = 1)
            GROUP BY ba.authorId ORDER BY a.sortName
            """)
    }

    public static func series(_ db: Database) throws -> [BookGroup] {
        try BookGroup.fetchAll(db, sql: """
            SELECT series AS id, series AS name, count(*) AS count
            FROM book WHERE deleted = 0 AND series IS NOT NULL GROUP BY series ORDER BY series
            """)
    }

    public static func tags(_ db: Database) throws -> [BookGroup] {
        try BookGroup.fetchAll(db, sql: """
            SELECT t.name AS id, t.name, count(*) AS count
            FROM bookTag bt JOIN tag t ON t.id = bt.tagId
            WHERE bt.bookId NOT IN (SELECT id FROM book WHERE deleted = 1)
            GROUP BY bt.tagId ORDER BY t.name
            """)
    }

    /// Authors or tags as cards, like `BookQuery.seriesCards`: up to three covers each (books with a cover first),
    /// book count and mean progress, in name order.
    public static func authorCards(_ db: Database) throws -> [SeriesCard] {
        try groupCards(db, edges: "bookAuthor", key: "authorId", groups: "author", sortName: "g.sortName")
    }

    public static func tagCards(_ db: Database) throws -> [SeriesCard] {
        try groupCards(db, edges: "bookTag", key: "tagId", groups: "tag", sortName: "g.name")
    }

    private static func groupCards(_ db: Database, edges: String, key: String, groups: String, sortName: String) throws -> [SeriesCard] {
        // Count on the narrow membership index. Only the first three live books per group need
        // full summaries. CROSS JOIN keeps the bounded cover lookup inside the group loop.
        let coverOrder = "b.coverSHA IS NULL, b.series, b.seriesIndex, b.sortTitle, b.id"
        let rows = try Row.fetchAll(db, sql: """
            WITH totals AS (
              SELECT e.\(key) AS gid, count(*) AS cnt, avg(coalesce(rs.progress, 0)) AS sp
              FROM \(edges) e LEFT JOIN readingState rs ON rs.bookId = e.bookId AND rs.deleted = 0
              WHERE e.bookId NOT IN (SELECT id FROM book WHERE deleted = 1)
              GROUP BY e.\(key)
            )
            SELECT \(BookSummary.columns), t.cnt, t.sp, t.gid, g.name
            FROM totals t JOIN \(groups) g ON g.id = t.gid
            CROSS JOIN book b ON b.id IN (
              SELECT b.id FROM \(edges) e JOIN book b ON b.id = e.bookId
              WHERE e.\(key) = t.gid AND b.deleted = 0 ORDER BY \(coverOrder) LIMIT 3
            )
            LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
            ORDER BY \(sortName) COLLATE NOCASE, t.gid, \(coverOrder)
            """)
        var cards: [SeriesCard] = []
        var last: DatabaseValue?
        for row in rows {
            let book = try BookSummary(row: row)
            let gid: DatabaseValue = row[15]
            if gid == last {
                cards[cards.count - 1].covers.append(book)
            } else {
                cards.append(SeriesCard(name: row[16], covers: [book], count: row[13], progress: row[14]))
                last = gid
            }
        }
        return cards
    }

    public static func collections(_ db: Database) throws -> [BookGroup] {
        // Edge counts per collection minus the edges of tombstoned books (a few, via the tombstone index),
        // instead of probing `book` once per edge.
        try BookGroup.fetchAll(db, sql: """
            WITH dead AS (
              SELECT cb.collectionId AS id, count(*) AS n
              FROM book b CROSS JOIN collectionBook cb ON cb.bookId = b.id WHERE b.deleted = 1 GROUP BY cb.collectionId
            )
            SELECT c.id, c.name,
                   (SELECT count(*) FROM collectionBook cb WHERE cb.collectionId = c.id) - coalesce(dead.n, 0) AS count
            FROM collection c LEFT JOIN dead ON dead.id = c.id
            WHERE c.deleted = 0 ORDER BY c.name
            """)
    }

    /// One book's grid row by id (for a details view to observe); nil once deleted.
    public static func summary(_ db: Database, id: String) throws -> BookSummary? {
        try BookSummary.fetchOne(db, sql: """
            SELECT \(BookSummary.columns)
            FROM book b LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
            WHERE b.id = ? AND b.deleted = 0
            """, arguments: [id])
    }

    /// Observation entry point for code that doesn't import GRDB: `for try await c in library.observeSidebar()`.
    public func observeSidebar() -> AsyncValueObservation<SidebarCounts> {
        observe { try Self.sidebarCounts($0) }
    }

    // MARK: - Synthetic data (performance work and tests only — never call from a real user flow)

    /// Inserts `n` fake books in one transaction: varied titles/authors/tags/series, ~1 in 3 with a generated cover,
    /// ~1 in 100 with reading progress. Call only on a dedicated demo or test library.
    public func seedSyntheticBooks(_ n: Int) throws {
        // A handful of distinct cover images, reused, so the grid exercises the real thumbnail path.
        let covers = (0..<24).compactMap { i in Self.syntheticCover(i).flatMap { try? writeThumbnails($0) } }
        let adjectives = ["Silent", "Burning", "Hidden", "Last", "Broken", "Golden", "Distant", "Crimson", "Forgotten",
                          "Endless", "Wandering", "Midnight", "Winter", "Iron", "Glass", "Hollow", "Velvet", "Northern"]
        let nouns = ["Dragon", "Kingdom", "River", "Empire", "Garden", "Library", "Ocean", "Machine", "Witch", "Star",
                     "Mountain", "City", "Crown", "Shadow", "Storm", "Forest", "Harbor", "Mirror", "Comet", "Archive"]
        let first = ["James", "Mary", "Ursula", "Haruki", "Toni", "Neil", "Octavia", "Jorge", "Virginia", "Zadie",
                     "Kazuo", "Isabel", "Leo", "Agatha", "Terry", "Margaret", "Italo", "Elena", "Hilary", "Iain"]
        let last = ["Smith", "Le Guin", "Murakami", "Morrison", "Gaiman", "Butler", "Borges", "Woolf", "Ishiguro",
                    "Allende", "Tolstoy", "Christie", "Pratchett", "Atwood", "Calvino", "Ferrante", "Mantel", "Banks",
                    "Lahiri", "Pamuk", "Jemisin", "Chiang", "Herbert", "Asimov", "Bradbury", "Eco", "Achebe", "Wells"]
        let tags = ["Fantasy", "Science Fiction", "Mystery", "Thriller", "Romance", "Historical", "Literary Fiction",
                    "Horror", "Biography", "History", "Philosophy", "Poetry", "Classics", "Essays", "Short Stories"]
        var rng = SystemRandomNumberGenerator()
        func pick<T>(_ a: [T]) -> T { a[Int.random(in: 0..<a.count, using: &rng)] }
        let now = Date().timeIntervalSince1970
        try pool.write { db in
            for i in 0..<n {
                let author = Person(name: "\(first[i % first.count]) \(last[(i / first.count) % last.count])")
                let series = i % 7 == 0 ? "The \(pick(nouns)) Cycle" : nil
                let m = BookMetadata(title: "The \(pick(adjectives)) \(pick(nouns)) \(i)", authors: [author],
                                     language: "en", publisher: "Demo Press", description: "Synthetic demo book \(i).",
                                     tags: [pick(tags)], series: series, seriesIndex: series == nil ? nil : Double(i % 9 + 1))
                let id = try Self.insertBook(db, metadata: m, format: i % 10 == 0 ? .pdf : .epub,
                                             fileSHA: String(format: "demo%060x", i), fileSize: 1_000_000,
                                             coverSHA: i % 3 == 0 && !covers.isEmpty ? covers[i % covers.count] : nil,
                                             manifest: nil, addedAt: Date(timeIntervalSince1970: now - Double(i) * 3600),
                                             hlc: clock.now())
                if i % 100 == 1 {
                    try db.execute(sql: """
                        INSERT INTO readingState (bookId, locator, progress, updatedAt, hlc) VALUES (?, '', ?, ?, ?)
                        """, arguments: [id, Double(i % 97) / 100 + 0.01, now - Double(i), clock.now()])
                }
            }
        }
    }

    private static func syntheticCover(_ seed: Int) -> Data? {
        let w = 400, h = 600
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let hue = Double(seed) / 24
        ctx.setFillColor(CGColor(red: 0.3 + 0.5 * hue, green: 0.35, blue: 0.8 - 0.5 * hue, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.6))
        ctx.fill(CGRect(x: 40, y: 380, width: 320, height: 40 + seed * 4))
        guard let image = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}
