// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

/// Grid row. Deliberately narrow: no description, no manifest.
public struct BookSummary: Sendable, Hashable, Identifiable, FetchableRecord, Decodable {
    public var id: String
    public var title: String
    public var authors: String
    public var series: String?
    public var seriesIndex: Double?
    public var coverSHA: String?
    public var progress: Double?
    public var format: BookFormat
    public var addedAt: Double
    public var lastOpenedAt: Double?
    public var finishedAt: Double?
    public var publishedDate: String?
    public var fileSize: Int

    /// Every BookSummary query selects these, from `book b` left-joined to `readingState rs`, in this order
    /// (`init(row:)` reads them by position: ~3x faster than the Decodable path on a 120-row page).
    static let columns = """
        b.id, b.title, b.authors, b.series, b.seriesIndex, b.coverSHA, b.format, rs.progress,
        b.addedAt, rs.updatedAt AS lastOpenedAt, rs.finishedAt, b.publishedDate, b.fileSize
        """

    public init(row: Row) throws {
        id = row[0]; title = row[1]; authors = row[2]; series = row[3]; seriesIndex = row[4]; coverSHA = row[5]
        guard let f = BookFormat(rawValue: row[6]) else { throw DatabaseError(message: "unknown book format") }
        format = f
        progress = row[7]; addedAt = row[8]; lastOpenedAt = row[9]; finishedAt = row[10]; publishedDate = row[11]; fileSize = row[12]
    }
}

public enum ReadingStatus: String, Sendable, Codable, Hashable, CaseIterable { case unread, reading, finished }

/// A sorted, filtered, optionally searched view of the library.
///
/// Windows are LIMIT/OFFSET, not keyset: the grid needs random access (scrollbar jumps, `count` for the
/// scroll extent), and every sort walks a partial index so OFFSET 15,000 on 20k books stays a few ms
/// (see `testPerformanceAtScale` for measured numbers). Keyset only wins far past 100k rows.
public struct BookQuery: Sendable, Hashable {
    public enum Filter: Sendable, Hashable {
        case all
        case author(String)
        case tag(String)
        case series(String)
        case collection(id: String)
        case format(BookFormat)
        case status(ReadingStatus)
        case hasCover(Bool)
        /// The next unfinished volume of every series with a volume finished or in progress.
        case upNext
        case smartShelf(SmartShelfDefinition)
    }
    public enum Sort: Sendable, Hashable { case title, author, dateAdded, recentlyRead, progress, finished, series, published, size, format }

    public var filter: Filter
    public var sort: Sort
    /// Free text as typed; every word is matched as a prefix (`tol war` finds "War and Peace" by Tolstoy).
    public var search: String
    /// Mirror the sort's natural order (A→Z / newest first). Books without the value stay last either way.
    public var reversed: Bool
    /// More filters, all of which must hold with `filter` (the grid uses one; the MCP `search_books` tool combines several).
    /// Only author, tag, series, collection, format and status; others are ignored.
    public var also: [Filter]

    public init(filter: Filter = .all, sort: Sort = .title, search: String = "", reversed: Bool = false, also: [Filter] = []) {
        self.filter = filter; self.sort = sort; self.search = search; self.reversed = reversed; self.also = also
    }

    public func fetch(_ db: Database, offset: Int = 0, limit: Int = 200) throws -> [BookSummary] {
        var (whereSQL, args) = conditions()
        let spec = sortSpec
        // (A status filter already narrows to readingState's own index, where the planner ignores the order index: left alone.)
        if spec.key.hasPrefix("rs."), limit > 0, !isStatusFilter {
            // Sorting by a readingState value: the first offset + limit rows all lie at or beyond the value of row number
            // offset + limit, so find that value with an index walk and sort only the rows from there on (ties included,
            // so the order is exact).
            let desc = spec.descending != reversed
            if let bound = try Double.fetchOne(db, sql: """
                SELECT \(spec.key) FROM readingState rs CROSS JOIN book b ON b.id = rs.bookId\(filterJoins)
                WHERE rs.deleted = 0 AND \(whereSQL) AND \(spec.key) IS NOT NULL
                ORDER BY \(spec.key)\(desc ? " DESC" : "") LIMIT 1 OFFSET ?
                """, arguments: args + [offset + limit - 1]) {
                whereSQL += " AND \(spec.key) \(desc ? ">=" : "<=") ?"
                args += [bound]
            } else {
                // Fewer valued rows than offset + limit: all valued rows (a small set), then the blanks, which sort by the
                // tie-breakers alone (an index walk).
                let valued = try BookSummary.fetchAll(db, sql: """
                    SELECT \(BookSummary.columns) FROM readingState rs CROSS JOIN book b ON b.id = rs.bookId\(filterJoins)
                    WHERE rs.deleted = 0 AND \(whereSQL) AND \(spec.key) IS NOT NULL
                    ORDER BY \(orderBy) LIMIT ?
                    """, arguments: args + [offset + limit])
                var out = Array(valued.dropFirst(offset).prefix(limit))
                if out.count < limit {
                    out += try BookSummary.fetchAll(db, sql: """
                        SELECT \(BookSummary.columns) FROM book b \(joins)
                        WHERE \(whereSQL) AND \(spec.key) IS NULL ORDER BY \(tieBreak) LIMIT ? OFFSET ?
                        """, arguments: args + [limit - out.count, max(0, offset - valued.count)])
                }
                return out
            }
        }
        return try page(db, whereSQL, args, offset: offset, limit: limit)
    }

    private func page(_ db: Database, _ whereSQL: String, _ args: StatementArguments, offset: Int, limit: Int) throws -> [BookSummary] {
        if !readsStatus {
            // Deferred join: pick the page's ids from `book` (an index walk; OFFSET skips index entries, not rows), then
            // read readingState and the wide columns for those few rows only. Re-sorting the page is 120 rows.
            return try BookSummary.fetchAll(db, sql: """
                WITH page AS (SELECT b.id FROM book b \(filterJoins) WHERE \(whereSQL) ORDER BY \(orderBy) LIMIT ? OFFSET ?)
                SELECT \(BookSummary.columns)
                FROM page JOIN book b ON b.id = page.id LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
                ORDER BY \(orderBy)
                """, arguments: args + [limit, offset])
        }
        return try BookSummary.fetchAll(db, sql: """
            SELECT \(BookSummary.columns)
            FROM book b \(joins)
            WHERE \(whereSQL)
            ORDER BY \(orderBy)
            LIMIT ? OFFSET ?
            """, arguments: args + [limit, offset])
    }

    public func count(_ db: Database) throws -> Int {
        let (whereSQL, args) = conditions()
        // Only status filters read readingState, so every other count skips that join (and its table in the observed region).
        var needsStatus = false
        switch filter {
        case .status, .upNext: needsStatus = true
        case .smartShelf(let def): needsStatus = def.needsReadingState
        default: break
        }
        if hasExtraStatus { needsStatus = true }
        return try Int.fetchOne(db, sql: "SELECT count(*) FROM book b \(needsStatus ? joins : filterJoins) WHERE \(whereSQL)",
                                arguments: args) ?? 0
    }

    private var hasExtraStatus: Bool { also.contains { if case .status = $0 { true } else { false } } }

    private var isStatusFilter: Bool { if case .status = filter { true } else { false } }

    /// The filter or sort looks at readingState, so paging has to join it before ordering.
    private var readsStatus: Bool {
        if hasExtraStatus { return true }
        if case .smartShelf(let def) = filter, def.needsReadingState { return true }
        return switch (filter, sort) {
        case (.status, _), (.upNext, _), (_, .recentlyRead), (_, .progress), (_, .finished): true
        default: false
        }
    }

    var joins: String { "LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0" + filterJoins }

    private var filterJoins: String {
        var sql = ""
        switch filter {
        case .author: sql += " JOIN bookAuthor ba ON ba.bookId = b.id JOIN author a ON a.id = ba.authorId"
        case .tag: sql += " JOIN bookTag bt ON bt.bookId = b.id JOIN tag t ON t.id = bt.tagId"
        case .collection: sql += " JOIN collectionBook cb ON cb.bookId = b.id"
        case .smartShelf(let def) where def.needsReview:
            sql += " LEFT JOIN review rv ON rv.bookId = b.id AND rv.deleted = 0"
        default: break
        }
        return sql
    }

    func conditions() -> (String, StatementArguments) {
        var sql = ["b.deleted = 0"]
        var args: StatementArguments = []
        switch filter {
        case .all: break
        case .author(let name): sql.append("a.name = ?"); args += [name]
        case .tag(let name): sql.append("t.name = ?"); args += [name]
        case .series(let name): sql.append("b.series = ?"); args += [name]
        case .collection(let id): sql.append("cb.collectionId = ?"); args += [id]
        case .format(let f): sql.append("b.format = ?"); args += [f.rawValue]
        case .status(.unread): sql.append("(rs.progress IS NULL OR rs.progress = 0)")
        case .status(.reading): sql.append("rs.progress > 0 AND rs.progress < 1")
        case .status(.finished): sql.append("rs.progress >= 1")
        case .hasCover(let yes): sql.append(yes ? "b.coverSHA IS NOT NULL" : "b.coverSHA IS NULL")
        case .upNext:
            sql.append("b.id IN (\(Self.nextVolumeIDs(seriesIn: Self.startedSeries))) AND (rs.progress IS NULL OR rs.progress < 1)")
        case .smartShelf(let def):
            let (pred, predArgs) = def.sqlPredicate()
            sql.append(pred)
            args += predArgs
        }
        for extra in also {
            switch extra {
            case .author(let name):
                sql.append("EXISTS (SELECT 1 FROM bookAuthor xa JOIN author xn ON xn.id = xa.authorId WHERE xa.bookId = b.id AND xn.name = ?)")
                args += [name]
            case .tag(let name):
                sql.append("EXISTS (SELECT 1 FROM bookTag xt JOIN tag xn ON xn.id = xt.tagId WHERE xt.bookId = b.id AND xn.name = ?)")
                args += [name]
            case .series(let name): sql.append("b.series = ?"); args += [name]
            case .collection(let id):
                sql.append("EXISTS (SELECT 1 FROM collectionBook xc WHERE xc.bookId = b.id AND xc.collectionId = ?)")
                args += [id]
            case .format(let f): sql.append("b.format = ?"); args += [f.rawValue]
            case .status(.unread): sql.append("(rs.progress IS NULL OR rs.progress = 0)")
            case .status(.reading): sql.append("rs.progress > 0 AND rs.progress < 1")
            case .status(.finished): sql.append("rs.progress >= 1")
            case .hasCover(let yes): sql.append(yes ? "b.coverSHA IS NOT NULL" : "b.coverSHA IS NULL")
            case .all, .upNext, .smartShelf: break // a smart shelf is only ever the main filter
            }
        }
        if let pattern = Self.ftsPattern(search) {
            sql.append("b.rowid IN (SELECT rowid FROM bookSearch WHERE bookSearch MATCH ?)")
            args += [pattern]
        }
        return (sql.joined(separator: " AND "), args)
    }

    /// The sort's primary column, whether it can be NULL, and its natural direction.
    private var sortSpec: (key: String, nullable: Bool, descending: Bool) {
        switch sort {
        case .title: ("b.sortTitle", false, false)
        case .author: ("b.authorSort", false, false)
        case .series: ("b.series", true, false)
        case .format: ("b.format", false, false)
        case .dateAdded: ("b.addedAt", false, true)
        case .recentlyRead: ("rs.updatedAt", true, true)
        case .progress: ("rs.progress", true, true)
        case .finished: ("rs.finishedAt", true, true)
        case .published: ("b.publishedDate", true, true)
        case .size: ("b.fileSize", false, true)
        }
    }

    /// Reversed mirrors the tie-breakers too, so the sortTitle/addedAt indexes still serve it backwards.
    private var tieBreak: String {
        let tie = reversed ? " DESC" : ""
        return switch sort {
        case .title, .dateAdded: "b.id\(tie)"
        case .series: "b.seriesIndex\(tie), b.sortTitle\(tie), b.id\(tie)"
        default: "b.sortTitle\(tie), b.id\(tie)"
        }
    }

    private var orderBy: String {
        if case .series = filter, sort == .title, !reversed { return "b.seriesIndex, b.sortTitle, b.id" }
        let (key, nullable, descending) = sortSpec
        let then = tieBreak
        // DESC already puts NULLs last, so only ascending needs the prefix (and without it an index can serve the sort).
        let desc = descending != reversed
        return (nullable && !desc ? "\(key) IS NULL, " : "") + "\(key)\(desc ? " DESC" : ""), " + then
    }

    /// User text → FTS5 query: each word quoted (so operators/quotes can't inject syntax) and prefix-matched.
    static func ftsPattern(_ text: String) -> String? {
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard !words.isEmpty else { return nil }
        return words.map { "\"\($0)\"*" }.joined(separator: " ")
    }
}

/// What a BookWindow shows depends on this and nothing else, so equal snapshots mean "nothing to re-fetch"
/// (a sync flipping `dirty` changes none of it).
public struct WindowSnapshot: Sendable, Hashable {
    public var count: Int
    /// Sum of progress / updatedAt over live readingState rows: moves when any shown progress or recency order moves.
    public var progress: Double, readAt: Double
    /// Newest book hlc: every edit, import, delete and pulled change brings a newer one.
    // ponytail: assumes hlcs are wall-clock ordered, so a pulled edit stamped older than the newest local one is missed
    // until the next change; a `book.rev` counter column would be exact.
    public var bookHLC: String?
}

extension Library {
    /// "Recently Added" total: books added within `recentlyAddedWindow` (same cutoff as `sidebarCounts`).
    public static func recentlyAddedCount(_ db: Database, now: Date = Date()) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM book WHERE deleted = 0 AND addedAt >= ?",
                         arguments: [now.timeIntervalSince1970 - recentlyAddedWindow]) ?? 0
    }

    public static func windowSnapshot(_ db: Database, _ query: BookQuery, recentCap: Bool) throws -> WindowSnapshot {
        let n = try query.count(db)
        let rs = try Row.fetchOne(db, sql: "SELECT total(progress), total(updatedAt) FROM readingState WHERE deleted = 0")!
        return WindowSnapshot(count: recentCap ? min(n, try recentlyAddedCount(db)) : n,
                              progress: rs[0], readAt: rs[1],
                              bookHLC: try String.fetchOne(db, sql: "SELECT max(hlc) FROM book"))
    }

    /// Summary of the newest books for Spotlight's unchanged-library check. Read only the
    /// addedAt index, bounded by the same limit as the full fetch.
    public func recentBookSummary(limit: Int) async throws -> (count: Int, newest: Double) {
        try await pool.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT count(*), coalesce(max(addedAt), 0) FROM (
                    SELECT addedAt FROM book WHERE deleted = 0 ORDER BY addedAt DESC, id LIMIT ?
                )
                """, arguments: [limit])!
            return (row[0], row[1])
        }
    }

    public func books(_ query: BookQuery, offset: Int = 0, limit: Int = 200) async throws -> [BookSummary] {
        try await pool.read { db in try query.fetch(db, offset: offset, limit: limit) }
    }

    /// Observe any read; emits on every committed change to the tables it touched.
    /// `for try await rows in library.observe({ try query.fetch($0, limit: 200) }) { … }`
    /// The fetch must read the same tables every time (no table read only on some branch): a constant region lets the
    /// pool re-fetch on a reader instead of holding the writer (a progress save took ~60 ms with 8 observers at 10k books).
    public func observe<T: Sendable>(_ fetch: @escaping @Sendable (Database) throws -> T) -> AsyncValueObservation<T> {
        ValueObservation.trackingConstantRegion(fetch).values(in: pool)
    }

    public func metadata(of bookId: String) async throws -> BookMetadata? {
        try await pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM book WHERE id = ? AND deleted = 0", arguments: [bookId]) else {
                return nil
            }
            let authors = try Row.fetchAll(db, sql: """
                SELECT a.name, a.sortName FROM bookAuthor ba JOIN author a ON a.id = ba.authorId
                WHERE ba.bookId = ? ORDER BY ba.position
                """, arguments: [bookId]).map { Person(name: $0[0], sortName: $0[1]) }
            let tags = try String.fetchAll(db, sql: """
                SELECT t.name FROM bookTag bt JOIN tag t ON t.id = bt.tagId WHERE bt.bookId = ? ORDER BY t.name
                """, arguments: [bookId])
            return BookMetadata(title: row["title"], authors: authors, language: row["language"], publisher: row["publisher"],
                                publishedDate: row["publishedDate"], description: row["description"], isbn: row["isbn"],
                                tags: tags, series: row["series"], seriesIndex: row["seriesIndex"])
        }
    }

    public func manifest(of bookId: String) async throws -> BookManifest? {
        let read = { [pool] in
            try await pool.read { db in
                try String.fetchOne(db, sql: "SELECT json FROM bookManifest WHERE bookId = ?", arguments: [bookId])
            }
        }
        var json = try await read()
        // A synced book whose file arrived without one (e.g. an older build stored it): build it from the file now.
        if json == nil, let row = try await pool.read({ db in
            try Row.fetchOne(db, sql: "SELECT fileSHA, format FROM book WHERE id = ? AND deleted = 0", arguments: [bookId])
                .map { ($0["fileSHA"] as String, $0["format"] as String) }
        }), let format = BookFormat(rawValue: row.1), format != .pdf,
           FileManager.default.fileExists(atPath: bookFileURL(sha: row.0, format: format).path) {
            try writeManifest(sha: row.0, format: format)
            json = try await read()
        }
        return try json.map { try JSONDecoder().decode(BookManifest.self, from: Data($0.utf8)) }
    }

    /// Location of the stored original file.
    public func fileURL(of bookId: String) async throws -> URL? {
        let row = try await pool.read { db in
            try Row.fetchOne(db, sql: "SELECT fileSHA, format FROM book WHERE id = ? AND deleted = 0", arguments: [bookId])
                .map { ($0["fileSHA"] as String, $0["format"] as String) }
        }
        guard let row, let format = BookFormat(rawValue: row.1) else { return nil }
        return bookFileURL(sha: row.0, format: format)
    }

    // MARK: - Mutations. Each stamps a fresh HLC and marks the synced record dirty.

    public func updateMetadata(_ bookId: String, _ m: BookMetadata) async throws {
        try await pool.write { db in try self.writeMetadata(db, bookId, m) }
    }

    /// Writes thumbnails for `imageData` and assigns the cover to `bookId`, marking it dirty for sync. Returns nil if the book doesn't exist.
    public func setCover(_ imageData: Data, for bookId: String) async throws -> String? {
        guard !imageData.isEmpty, imageData.count <= MetadataLookup.maxCoverBytes else { throw ImportError.unsupportedFormat }
        let exists = try await pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM book WHERE id = ? AND deleted = 0)", arguments: [bookId]) ?? false
        }
        guard exists else { return nil }
        let sha = try writeThumbnails(imageData)
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE book SET coverSHA = ?, hlc = ?, dirty = 1,
                    coverBlob = CASE WHEN ?1 IS NOT coverSHA THEN NULL ELSE coverBlob END
                WHERE id = ?3 AND deleted = 0
                """, arguments: [sha, self.clock.now(), bookId])
        }
        return sha
    }

    func writeMetadata(_ db: Database, _ bookId: String, _ m: BookMetadata, coverSHA: String? = nil) throws {
        try db.execute(sql: """
            UPDATE book SET title = ?, sortTitle = ?, series = ?, seriesIndex = ?, language = ?, publisher = ?,
                publishedDate = ?, description = ?, isbn = ?, coverSHA = coalesce(?10, coverSHA), hlc = ?11, dirty = 1,
                -- a different cover invalidates the hash of its -detail thumbnail; the next push recomputes it
                coverBlob = CASE WHEN ?10 IS NOT NULL AND ?10 IS NOT coverSHA THEN NULL ELSE coverBlob END
            WHERE id = ?12 AND deleted = 0
            """, arguments: [m.title, Self.sortKey(m.title), m.series, m.seriesIndex, m.language, m.publisher,
                             m.publishedDate, m.description, m.isbn, coverSHA, clock.now(), bookId])
        guard db.changesCount > 0 else { return }
        try Self.setAuthors(db, bookId: bookId, m.authors, updateSortName: true)
        try db.execute(sql: "DELETE FROM bookTag WHERE bookId = ?", arguments: [bookId])
        for tag in m.tags { try Self.addTag(db, bookId: bookId, tag) }
        try Self.reindex(db, bookId: bookId)
    }

    /// The saved reading position (opaque to LibraryCore; the reader defines its format), nil when never opened.
    public func readingLocator(of bookId: String) async throws -> String? {
        try await pool.read { db in
            try String.fetchOne(db, sql: "SELECT locator FROM readingState WHERE bookId = ? AND deleted = 0", arguments: [bookId])
        }
    }

    /// A page turn that only moves the position rewrites `locator` (and the sync columns) alone. Library views read
    /// `progress`, `updatedAt` and `finishedAt`, and GRDB observes by column, so they don't re-run on every page:
    /// those columns change when the whole percent changes, the book finishes, or the last such write is 5+ minutes old
    /// (keeps "recently read" current at the start of a session). Before this, a page turn re-ran every library query.
    public func setReadingState(_ bookId: String, locator: String, progress: Double) async throws {
        let progress = min(max(progress, 0), 1), now = Date().timeIntervalSince1970
        try await pool.write { db in
            if let old = try Row.fetchOne(db, sql: "SELECT progress, updatedAt FROM readingState WHERE bookId = ? AND deleted = 0",
                                          arguments: [bookId]),
               progress < 1, (progress * 100).rounded(.down) == ((old[0] as Double) * 100).rounded(.down),
               now - (old[1] as Double) < 300 {
                try db.execute(sql: "UPDATE readingState SET locator = ?, hlc = ?, dirty = 1 WHERE bookId = ?",
                               arguments: [locator, self.clock.now(), bookId])
                return
            }
            try db.execute(sql: """
                INSERT INTO readingState (bookId, locator, progress, updatedAt, finishedAt, hlc, dirty, deleted)
                VALUES (?1, ?2, ?3, ?4, CASE WHEN ?3 >= 1 THEN ?4 END, ?5, 1, 0)
                ON CONFLICT(bookId) DO UPDATE SET locator = excluded.locator, progress = excluded.progress,
                    updatedAt = excluded.updatedAt, hlc = excluded.hlc, dirty = 1, deleted = 0,
                    finishedAt = COALESCE(readingState.finishedAt, excluded.finishedAt) -- first finish sticks through re-reads
                """, arguments: [bookId, locator, progress, now, self.clock.now()])
        }
    }

    public func addTag(_ name: String, to bookId: String) async throws {
        try await pool.write { db in
            try Self.addTag(db, bookId: bookId, name)
            try self.touchBook(db, bookId)
        }
    }

    public func removeTag(_ name: String, from bookId: String) async throws {
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM bookTag WHERE bookId = ? AND tagId = (SELECT id FROM tag WHERE name = ?)",
                           arguments: [bookId, name])
            try self.touchBook(db, bookId)
        }
    }

    @discardableResult
    public func createCollection(named name: String) async throws -> String {
        let id = UUID().uuidString
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO collection (id, name, createdAt, hlc, dirty) VALUES (?, ?, ?, ?, 1)",
                           arguments: [id, name, Date().timeIntervalSince1970, self.clock.now()])
        }
        return id
    }

    /// Membership is part of the collection record for sync, so the collection is stamped.
    public func addBook(_ bookId: String, toCollection collectionId: String) async throws {
        try await pool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO collectionBook (collectionId, bookId) VALUES (?, ?)",
                           arguments: [collectionId, bookId])
            try db.execute(sql: "UPDATE collection SET hlc = ?, dirty = 1 WHERE id = ?", arguments: [self.clock.now(), collectionId])
        }
    }

    /// Tombstones the book (row stays for sync) and removes its file. Covers stay: they may be shared by other books.
    // ponytail: orphaned cover thumbnails are never collected; add a sweep when disk use matters.
    public func deleteBook(_ bookId: String) async throws {
        let file = try await fileURL(of: bookId)
        try await pool.write { db in
            try db.execute(sql: "UPDATE book SET deleted = 1, dirty = 1, hlc = ? WHERE id = ?", arguments: [self.clock.now(), bookId])
            try Self.reindex(db, bookId: bookId)
        }
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    func touchBook(_ db: Database, _ bookId: String) throws {
        try db.execute(sql: "UPDATE book SET hlc = ?, dirty = 1 WHERE id = ?", arguments: [clock.now(), bookId])
        try Self.reindex(db, bookId: bookId)
    }
}
