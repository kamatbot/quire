// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

public enum BookFormat: String, Sendable, Codable, Hashable, CaseIterable {
    case epub, pdf, mobi, azw3, cbz
}

public struct Person: Sendable, Codable, Hashable {
    public var name: String
    public var sortName: String

    public init(name: String, sortName: String? = nil) {
        self.name = name
        if let sortName, !sortName.isEmpty { self.sortName = sortName } else { self.sortName = Self.defaultSortName(name) }
    }

    /// "Jane Q. Doe" → "Doe, Jane Q.". Names already containing a comma are kept.
    static func defaultSortName(_ name: String) -> String {
        let parts = name.split(separator: " ")
        guard !name.contains(","), parts.count > 1 else { return name }
        return "\(parts.last!), \(parts.dropLast().joined(separator: " "))"
    }
}

public struct BookMetadata: Sendable, Codable, Hashable {
    public var title: String
    public var authors: [Person] = []
    public var language: String?
    public var publisher: String?
    public var publishedDate: String?
    public var description: String?
    public var isbn: String?
    public var tags: [String] = []
    public var series: String?
    public var seriesIndex: Double?

    public init(title: String, authors: [Person] = [], language: String? = nil, publisher: String? = nil,
                publishedDate: String? = nil, description: String? = nil, isbn: String? = nil,
                tags: [String] = [], series: String? = nil, seriesIndex: Double? = nil) {
        self.title = title; self.authors = authors; self.language = language; self.publisher = publisher
        self.publishedDate = publishedDate; self.description = description; self.isbn = isbn
        self.tags = tags; self.series = series; self.seriesIndex = seriesIndex
    }
}

/// One library folder: `library.sqlite`, `Books/`, `Covers/`.
public final class Library: Sendable {
    public let root: URL
    public let clock: HLC
    let pool: DatabasePool

    public init(root: URL) throws {
        self.root = root
        let fm = FileManager.default
        for dir in ["Books", "Covers"] {
            try fm.createDirectory(at: root.appending(path: dir), withIntermediateDirectories: true)
        }
        var config = Configuration()
        config.prepareDatabase { db in
            // WAL + NORMAL: commits don't fsync, checkpoints do. Durable against app crashes, not power loss of the last txn.
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA cache_size = -8000") // 8 MB page cache per connection (default 2 MB); 32 MB measured no faster on 1.9k books
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
        }
        pool = try DatabasePool(path: root.appending(path: "library.sqlite").path, configuration: config)
        try Self.migrator.migrate(pool)

        // Reads first; the writer is only taken when there is no deviceId yet (first launch).
        let (existingId, maxHLC) = try pool.read { db -> (String?, String?) in
            (try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'deviceId'"),
             try String.fetchOne(db, sql: """
                SELECT max(h) FROM (SELECT max(hlc) h FROM book UNION ALL SELECT max(hlc) FROM readingState
                UNION ALL SELECT max(hlc) FROM annotation UNION ALL SELECT max(hlc) FROM collection
                UNION ALL SELECT max(hlc) FROM review UNION ALL SELECT max(hlc) FROM smartShelf
                UNION ALL SELECT max(hlc) FROM readingDay)
                """))
        }
        var deviceId = existingId
        if deviceId == nil {
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
            try pool.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO meta(key, value) VALUES ('deviceId', ?)", arguments: [id])
                deviceId = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'deviceId'")
            }
        }
        clock = HLC(deviceId: deviceId!)
        if let maxHLC { clock.receive(maxHLC) } // stay monotonic across launches even if the wall clock went back
    }

    /// Background startup maintenance kept off `Library.init` so app launch never blocks on full-table scans or analyze.
    public func runDeferredStartupMaintenance() async {
        do {
            try backfillSeries()
            try await pool.write { try $0.execute(sql: "PRAGMA optimize") }
        } catch {}
    }

    public enum CoverSize: String, Sendable { case grid, detail }

    /// Pure path construction (zero filesystem `stat` calls), safe on the main thread inside cell `body`.
    public func coverURL(sha: String, size: CoverSize) -> URL {
        root.appending(path: "Covers/\(sha.prefix(2))/\(sha)-\(size.rawValue).jpg")
    }

    /// Resolves an on-disk cover, falling back to legacy `.heic` thumbnails from older libraries.
    /// Call off the main thread only (performs filesystem checks).
    public func existingCoverURL(sha: String, size: CoverSize) -> URL {
        let jpg = coverURL(sha: sha, size: size)
        // ponytail: thumbnails written before the JPEG switch are still `.heic` (every reader sniffs content, so either opens);
        // no migration, they stay until the cover changes. Drop this fallback once old libraries are gone.
        if !FileManager.default.fileExists(atPath: jpg.path) {
            let heic = jpg.deletingPathExtension().appendingPathExtension("heic")
            if FileManager.default.fileExists(atPath: heic.path) { return heic }
        }
        return jpg
    }

    public func coverData(of bookId: String, size: CoverSize = .detail) async -> Data? {
        guard let sha = try? await pool.read({
            try String.fetchOne($0, sql: "SELECT coverSHA FROM book WHERE id = ? AND deleted = 0", arguments: [bookId])
        }) else { return nil }
        return try? Data(contentsOf: existingCoverURL(sha: sha, size: size))
    }

    func bookFileURL(sha: String, format: BookFormat) -> URL {
        root.appending(path: "Books/\(sha.prefix(2))/\(sha).\(format.rawValue)")
    }

    // MARK: - Schema

    static let migrator: DatabaseMigrator = {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            // Syncable tables (book, readingState, annotation, collection) carry hlc/dirty/deleted.
            // Every index used by list views is partial on `deleted = 0`, so queries must say `deleted = 0` literally.
            try db.execute(sql: """
                CREATE TABLE meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);

                CREATE TABLE book (
                    id TEXT PRIMARY KEY NOT NULL,
                    title TEXT NOT NULL,
                    sortTitle TEXT NOT NULL,
                    authors TEXT NOT NULL DEFAULT '',     -- display string, denormalized from bookAuthor for the grid
                    authorSort TEXT NOT NULL DEFAULT '',
                    series TEXT,
                    seriesIndex REAL,
                    language TEXT,
                    publisher TEXT,
                    publishedDate TEXT,
                    description TEXT,
                    isbn TEXT,
                    format TEXT NOT NULL CHECK (format IN ('epub', 'pdf')),
                    fileSHA TEXT NOT NULL,
                    fileSize INTEGER NOT NULL,
                    coverSHA TEXT,
                    addedAt REAL NOT NULL,
                    hlc TEXT NOT NULL,
                    dirty BOOLEAN NOT NULL DEFAULT 1,
                    deleted BOOLEAN NOT NULL DEFAULT 0
                );
                CREATE UNIQUE INDEX book_fileSHA ON book(fileSHA) WHERE deleted = 0;
                CREATE INDEX book_sortTitle ON book(sortTitle, id) WHERE deleted = 0;
                CREATE INDEX book_authorSort ON book(authorSort, sortTitle, id) WHERE deleted = 0;
                CREATE INDEX book_addedAt ON book(addedAt DESC, id) WHERE deleted = 0;
                CREATE INDEX book_series ON book(series, seriesIndex) WHERE deleted = 0;
                CREATE INDEX book_dirty ON book(dirty) WHERE dirty = 1;

                CREATE TABLE author (
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE,
                    sortName TEXT NOT NULL
                );
                CREATE TABLE bookAuthor (
                    bookId TEXT NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    authorId INTEGER NOT NULL REFERENCES author(id) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    PRIMARY KEY (bookId, authorId)
                ) WITHOUT ROWID;
                CREATE INDEX bookAuthor_author ON bookAuthor(authorId, bookId);

                CREATE TABLE tag (
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE COLLATE NOCASE
                );
                CREATE TABLE bookTag (
                    bookId TEXT NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    tagId INTEGER NOT NULL REFERENCES tag(id) ON DELETE CASCADE,
                    PRIMARY KEY (bookId, tagId)
                ) WITHOUT ROWID;
                CREATE INDEX bookTag_tag ON bookTag(tagId, bookId);

                CREATE TABLE readingState (
                    bookId TEXT PRIMARY KEY NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    locator TEXT NOT NULL,
                    progress REAL NOT NULL CHECK (progress BETWEEN 0 AND 1),
                    updatedAt REAL NOT NULL,
                    hlc TEXT NOT NULL,
                    dirty BOOLEAN NOT NULL DEFAULT 1,
                    deleted BOOLEAN NOT NULL DEFAULT 0
                );
                CREATE INDEX readingState_updatedAt ON readingState(updatedAt DESC) WHERE deleted = 0;

                CREATE TABLE annotation (
                    id TEXT PRIMARY KEY NOT NULL,
                    bookId TEXT NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    type TEXT NOT NULL CHECK (type IN ('highlight', 'note', 'bookmark')),
                    locator TEXT NOT NULL,
                    text TEXT,
                    note TEXT,
                    color TEXT,
                    createdAt REAL NOT NULL,
                    hlc TEXT NOT NULL,
                    dirty BOOLEAN NOT NULL DEFAULT 1,
                    deleted BOOLEAN NOT NULL DEFAULT 0
                );
                CREATE INDEX annotation_book ON annotation(bookId) WHERE deleted = 0;

                CREATE TABLE collection (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    createdAt REAL NOT NULL,
                    hlc TEXT NOT NULL,
                    dirty BOOLEAN NOT NULL DEFAULT 1,
                    deleted BOOLEAN NOT NULL DEFAULT 0
                );
                CREATE TABLE collectionBook (
                    collectionId TEXT NOT NULL REFERENCES collection(id) ON DELETE CASCADE,
                    bookId TEXT NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    PRIMARY KEY (collectionId, bookId)
                ) WITHOUT ROWID;

                -- Local-only parse cache for the reader (spine, TOC, cover href). Never synced.
                CREATE TABLE bookManifest (
                    bookId TEXT PRIMARY KEY NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    json TEXT NOT NULL
                );

                -- rowid = book.rowid. Maintained by `reindex(_:bookId:)` inside the same write transaction.
                -- ponytail: book has an implicit rowid, which VACUUM may renumber; if VACUUM is ever run,
                -- rebuild bookSearch afterwards (or give book an INTEGER PRIMARY KEY alias).
                CREATE VIRTUAL TABLE bookSearch USING fts5(
                    title, authors, series, tags, description,
                    tokenize = 'unicode61 remove_diacritics 2',
                    prefix = '2 3'
                );
                """)
        }
        m.registerMigration("v2-sync") { db in
            try db.execute(sql: """
                -- SHA-256 of the cover's -detail thumbnail bytes = its blob name on the server. Travels in the book record.
                ALTER TABLE book ADD COLUMN coverBlob TEXT;
                CREATE INDEX readingState_dirty ON readingState(dirty) WHERE dirty = 1;
                CREATE INDEX annotation_dirty ON annotation(dirty) WHERE dirty = 1;
                CREATE INDEX collection_dirty ON collection(dirty) WHERE dirty = 1;
                -- Local-only: blobs known to be on the server (uploaded, confirmed by HEAD, or downloaded from it).
                CREATE TABLE remoteBlob (sha TEXT PRIMARY KEY NOT NULL) WITHOUT ROWID;
                -- Local-only: pulled records whose book has not arrived yet; retried with every pulled page.
                CREATE TABLE syncPending (
                    kind TEXT NOT NULL, id TEXT NOT NULL, hlc TEXT NOT NULL, json TEXT NOT NULL,
                    PRIMARY KEY (kind, id)
                ) WITHOUT ROWID;
                """)
        }
        m.registerMigration("v3-finishedAt") { db in
            // When the book first reached 100%. Already-finished books get their last save as a best guess.
            try db.execute(sql: """
                ALTER TABLE readingState ADD COLUMN finishedAt REAL;
                UPDATE readingState SET finishedAt = updatedAt WHERE progress >= 1;
                """)
        }
        m.registerMigration("v4-indexes") { db in
            // Sort/filter indexes (each ORDER BY ends in sortTitle, id so a page is an index walk, forward or backward),
            // hlc indexes for max(hlc) (plain: it spans tombstones), a tombstone index, cover-blob work, reverse collectionBook.
            try db.execute(sql: """
                CREATE INDEX book_publishedDate ON book(publishedDate DESC, sortTitle, id) WHERE deleted = 0;
                CREATE INDEX book_fileSize ON book(fileSize DESC, sortTitle, id) WHERE deleted = 0;
                CREATE INDEX book_format ON book(format, sortTitle, id) WHERE deleted = 0;
                CREATE INDEX book_seriesSort ON book(series, seriesIndex, sortTitle, id) WHERE deleted = 0;
                CREATE INDEX readingState_progress ON readingState(progress, bookId) WHERE deleted = 0;
                CREATE INDEX readingState_finishedAt ON readingState(finishedAt, bookId) WHERE deleted = 0;
                CREATE INDEX book_hlc ON book(hlc);
                CREATE INDEX readingState_hlc ON readingState(hlc);
                CREATE INDEX annotation_hlc ON annotation(hlc);
                CREATE INDEX collection_hlc ON collection(hlc);
                CREATE INDEX book_tombstone ON book(id) WHERE deleted = 1;
                CREATE INDEX book_coverBlob ON book(coverBlob, coverSHA) WHERE deleted = 0 AND coverBlob IS NOT NULL AND coverSHA IS NOT NULL;
                CREATE INDEX collectionBook_book ON collectionBook(bookId, collectionId);
                """)
        }
        m.registerMigration("v5-null-sorts") { db in
            // Ascending sorts that put NULLs last order by `x IS NULL, x, …`: the index has to be built on that same expression.
            // book_publishedAsc is the "oldest first" order, whose tie-breakers are mirrored (see BookQuery.orderBy).
            // book_idSeries lets "which series has a started book" read `series` without touching the wide book row.
            try db.execute(sql: """
                CREATE INDEX book_seriesNullsLast ON book(series IS NULL, series, seriesIndex, sortTitle, id) WHERE deleted = 0;
                CREATE INDEX book_publishedAsc ON book(publishedDate IS NULL, publishedDate, sortTitle DESC, id DESC) WHERE deleted = 0;
                CREATE INDEX book_idSeries ON book(id, series) WHERE deleted = 0 AND series IS NOT NULL;
                """)
        }
        m.registerMigration("v6-review") { db in
            // The reader's rating and note: its own record kind so a position save never overwrites it. rating 0 = unrated.
            try db.execute(sql: """
                CREATE TABLE review (
                    bookId TEXT PRIMARY KEY NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    rating INTEGER NOT NULL DEFAULT 0,
                    note TEXT NOT NULL DEFAULT '',
                    updatedAt REAL NOT NULL,
                    hlc TEXT,
                    dirty INTEGER NOT NULL DEFAULT 1,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX review_dirty ON review(dirty) WHERE dirty = 1;
                CREATE INDEX review_hlc ON review(hlc);
                """)
        }
        m.registerMigration("v7-formats") { db in
            // The format CHECK has to admit mobi/azw3/cbz. SQLite can't ALTER a CHECK (and refuses writable_schema edits), so
            // rebuild `book` as the docs describe: new table, copy (rowid kept: bookSearch rowids = book rowids), drop, rename,
            // recreate indexes. GRDB runs migrations with foreign keys off, so the children's rows survive the DROP.
            let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'book'") ?? ""
            let widened = sql.replacingOccurrences(of: "CHECK (format IN ('epub', 'pdf'))",
                                                   with: "CHECK (format IN ('epub', 'pdf', 'mobi', 'azw3', 'cbz'))")
            guard widened != sql, let head = widened.range(of: "CREATE TABLE book") else { return }
            let indexes = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'index' AND tbl_name = 'book' AND sql IS NOT NULL")
            let columns = try db.columns(in: "book").map { "\"\($0.name)\"" }.joined(separator: ", ")
            try db.execute(sql: widened.replacingCharacters(in: head, with: "CREATE TABLE book_new"))
            try db.execute(sql: "INSERT INTO book_new (rowid, \(columns)) SELECT rowid, \(columns) FROM book")
            try db.execute(sql: "DROP TABLE book")
            try db.execute(sql: "ALTER TABLE book_new RENAME TO book")
            for index in indexes { try db.execute(sql: index) }
        }
        m.registerMigration("v8-smart-shelves") { db in
            try db.execute(sql: """
                CREATE TABLE smartShelf (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    rulesJSON TEXT NOT NULL,
                    createdAt REAL NOT NULL,
                    hlc TEXT NOT NULL,
                    dirty BOOLEAN NOT NULL DEFAULT 1,
                    deleted BOOLEAN NOT NULL DEFAULT 0
                );
                CREATE INDEX smartShelf_dirty ON smartShelf(dirty) WHERE dirty = 1;
                CREATE INDEX smartShelf_hlc ON smartShelf(hlc);
                """)
            // Older builds skipped this kind but still moved the cursor past it: pull everything once more
            // (re-applying a record is a no-op under last-writer-wins).
            try db.execute(sql: "DELETE FROM meta WHERE key = 'syncCursor'")
        }
        m.registerMigration("v9-reading-days") { db in
            try db.execute(sql: """
                CREATE TABLE readingDay (
                    id TEXT PRIMARY KEY NOT NULL,
                    day TEXT NOT NULL,
                    deviceId TEXT NOT NULL,
                    seconds INTEGER NOT NULL DEFAULT 0,
                    updatedAt REAL NOT NULL,
                    hlc TEXT NOT NULL,
                    dirty BOOLEAN NOT NULL DEFAULT 1,
                    deleted BOOLEAN NOT NULL DEFAULT 0
                );
                CREATE INDEX readingDay_day ON readingDay(day) WHERE deleted = 0;
                CREATE INDEX readingDay_dirty ON readingDay(dirty) WHERE dirty = 1;
                CREATE INDEX readingDay_hlc ON readingDay(hlc);
                """)
            try db.execute(sql: "DELETE FROM meta WHERE key = 'syncCursor'") // as in v8: re-pull for the new kind
        }
        m.registerMigration("v10-clubs") { db in
            try db.execute(sql: """
                CREATE TABLE buddyClub (
                    bookId TEXT PRIMARY KEY NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    clubId TEXT NOT NULL,
                    workKey TEXT NOT NULL,
                    title TEXT NOT NULL,
                    author TEXT NOT NULL,
                    inviteCode TEXT NOT NULL,
                    createdAt REAL NOT NULL
                );
                CREATE TABLE buddyMember (
                    clubId TEXT NOT NULL,
                    userId TEXT NOT NULL,
                    displayName TEXT NOT NULL,
                    progress REAL NOT NULL DEFAULT 0,
                    chapterLabel TEXT NOT NULL DEFAULT '',
                    updatedAt REAL NOT NULL,
                    PRIMARY KEY (clubId, userId)
                );
                CREATE TABLE buddyNote (
                    id TEXT PRIMARY KEY NOT NULL,
                    clubId TEXT NOT NULL,
                    userId TEXT NOT NULL,
                    authorName TEXT NOT NULL,
                    quote TEXT NOT NULL,
                    prefix TEXT NOT NULL,
                    suffix TEXT NOT NULL,
                    progress REAL NOT NULL,
                    body TEXT NOT NULL,
                    spoiler BOOLEAN NOT NULL DEFAULT 0,
                    createdAt REAL NOT NULL
                );
                CREATE INDEX buddyNote_club ON buddyNote(clubId, progress, createdAt DESC);
                """)
        }
        m.registerMigration("v11-bookclubs") { db in
            try db.execute(sql: """
                CREATE TABLE bookClub (
                    clubId TEXT PRIMARY KEY NOT NULL,
                    json BLOB NOT NULL,
                    name TEXT NOT NULL,
                    phase TEXT NOT NULL,
                    readingWorkKey TEXT,
                    updatedAt REAL NOT NULL,
                    muted INTEGER NOT NULL DEFAULT 0,
                    seenRevealRound INTEGER NOT NULL DEFAULT 0,
                    editionBookId TEXT,
                    mode TEXT,
                    checkpoint REAL
                );
                CREATE INDEX bookClub_workKey ON bookClub(readingWorkKey);
                """)
        }
        m.registerMigration("v12-reading-history-and-sessions") { db in
            try db.execute(sql: """
                CREATE TABLE readingHistoryBatch (
                    id TEXT PRIMARY KEY NOT NULL,
                    source TEXT NOT NULL,
                    fileName TEXT NOT NULL,
                    importedAt REAL NOT NULL,
                    addedCount INTEGER NOT NULL DEFAULT 0,
                    linkedCount INTEGER NOT NULL DEFAULT 0,
                    skippedCount INTEGER NOT NULL DEFAULT 0
                );

                CREATE TABLE readingHistory (
                    id TEXT PRIMARY KEY NOT NULL,
                    batchId TEXT NOT NULL REFERENCES readingHistoryBatch(id) ON DELETE CASCADE,
                    source TEXT NOT NULL,
                    sourceKey TEXT NOT NULL,
                    title TEXT NOT NULL,
                    normalizedTitle TEXT NOT NULL,
                    authors TEXT NOT NULL,
                    normalizedAuthors TEXT NOT NULL,
                    isbn TEXT,
                    workKey TEXT NOT NULL,
                    localBookId TEXT REFERENCES book(id) ON DELETE SET NULL,
                    status TEXT NOT NULL CHECK (status IN ('finished', 'reading', 'toRead', 'dnf')),
                    rating REAL,
                    ratingScale INTEGER,
                    completionDate TEXT,
                    datePrecision TEXT NOT NULL CHECK (datePrecision IN ('day', 'month', 'year', 'none')),
                    readIndex INTEGER NOT NULL DEFAULT 1,
                    importedAt REAL NOT NULL,
                    userEdited BOOLEAN NOT NULL DEFAULT 0
                );
                CREATE INDEX readingHistory_batchId ON readingHistory(batchId);
                CREATE INDEX readingHistory_workKey ON readingHistory(workKey);
                CREATE INDEX readingHistory_sourceKey ON readingHistory(source, sourceKey, readIndex);
                CREATE INDEX readingHistory_completionDate ON readingHistory(completionDate);
                CREATE INDEX readingHistory_localBookId ON readingHistory(localBookId);

                CREATE TABLE readingSession (
                    id TEXT PRIMARY KEY NOT NULL,
                    bookId TEXT,
                    activeSeconds INTEGER NOT NULL,
                    localDate TEXT NOT NULL,
                    timeBucket TEXT NOT NULL CHECK (timeBucket IN ('morning', 'afternoon', 'evening', 'lateNight')),
                    isListening BOOLEAN NOT NULL DEFAULT 0
                );
                CREATE INDEX readingSession_localDate ON readingSession(localDate);
                """)
        }
        m.registerMigration("v13-return-visits") { db in
            try db.execute(sql: """
                CREATE TABLE dismissedSuggestion (
                    bookId TEXT PRIMARY KEY NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    reason TEXT NOT NULL,
                    dismissedAt REAL NOT NULL,
                    untilAt REAL
                );
                CREATE TABLE journalResurfacing (
                    bookId TEXT PRIMARY KEY NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    enabled INTEGER NOT NULL DEFAULT 1,
                    updatedAt REAL NOT NULL
                );
                CREATE TABLE gardenMilestone (
                    id TEXT PRIMARY KEY NOT NULL,
                    kind TEXT NOT NULL CHECK (kind IN ('session', 'chapter', 'finish', 'streak7', 'series')),
                    bookId TEXT,
                    seriesName TEXT,
                    title TEXT NOT NULL,
                    genre TEXT,
                    unlockedDay TEXT NOT NULL,
                    createdAt REAL NOT NULL
                );
                CREATE INDEX gardenMilestone_kind_createdAt ON gardenMilestone(kind, createdAt DESC);
                """)
        }
        m.registerMigration("v14-worlds-and-comics") { db in
            try db.execute(sql: """
                CREATE TABLE worldAsset (
                    id TEXT PRIMARY KEY NOT NULL,
                    bookId TEXT NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    editionHash TEXT NOT NULL,
                    entryKey TEXT NOT NULL,
                    kind TEXT NOT NULL CHECK (kind IN ('portrait', 'place', 'scene', 'map')),
                    title TEXT NOT NULL,
                    sourceLocatorJSON TEXT NOT NULL,
                    spoilerThreshold REAL NOT NULL,
                    chapterIndex INTEGER NOT NULL DEFAULT 0,
                    generationVersion INTEGER NOT NULL DEFAULT 1,
                    imagePath TEXT NOT NULL,
                    caption TEXT,
                    clearedForExport BOOLEAN NOT NULL DEFAULT 1,
                    isArchived INTEGER NOT NULL DEFAULT 0,
                    createdAt REAL NOT NULL,
                    updatedAt REAL NOT NULL
                );
                CREATE INDEX worldAsset_book_lookup
                    ON worldAsset(bookId, kind, entryKey, spoilerThreshold, generationVersion);

                CREATE TABLE worldRelationship (
                    id TEXT PRIMARY KEY NOT NULL,
                    bookId TEXT NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    fromKey TEXT NOT NULL,
                    fromName TEXT NOT NULL,
                    toKey TEXT NOT NULL,
                    toName TEXT NOT NULL,
                    relation TEXT NOT NULL,
                    spoilerThreshold REAL NOT NULL,
                    chapterIndex INTEGER NOT NULL DEFAULT 0,
                    createdAt REAL NOT NULL
                );
                CREATE INDEX worldRelationship_book
                    ON worldRelationship(bookId, spoilerThreshold, chapterIndex);

                CREATE TABLE worldEvent (
                    id TEXT PRIMARY KEY NOT NULL,
                    bookId TEXT NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    title TEXT NOT NULL,
                    summary TEXT NOT NULL,
                    placeName TEXT,
                    characterNamesJSON TEXT NOT NULL DEFAULT '[]',
                    sourceLocatorJSON TEXT NOT NULL,
                    spoilerThreshold REAL NOT NULL,
                    chapterIndex INTEGER NOT NULL DEFAULT 0,
                    sequenceOrder INTEGER NOT NULL DEFAULT 0,
                    createdAt REAL NOT NULL
                );
                CREATE INDEX worldEvent_book
                    ON worldEvent(bookId, spoilerThreshold, sequenceOrder);

                CREATE TABLE comicPreference (
                    bookId TEXT PRIMARY KEY NOT NULL REFERENCES book(id) ON DELETE CASCADE,
                    direction TEXT NOT NULL CHECK (direction IN ('ltr', 'rtl')) DEFAULT 'ltr',
                    spreadMode TEXT NOT NULL CHECK (spreadMode IN ('auto', 'single', 'double')) DEFAULT 'auto',
                    panelFocusEnabled INTEGER NOT NULL DEFAULT 0,
                    panelIndex INTEGER NOT NULL DEFAULT 0,
                    zoomScale REAL NOT NULL DEFAULT 1.0,
                    cropX REAL,
                    cropY REAL,
                    cropWidth REAL,
                    cropHeight REAL,
                    updatedAt REAL NOT NULL
                );
                """)
        }
        return m
    }()

    // MARK: - Shared write helpers (all called inside a write transaction)

    /// Inserts a book with its authors, tags, manifest and search row. Returns the new book id.
    /// `dirty: false` + `coverBlob` is for rows that arrive from the server (nothing to push back).
    static func insertBook(_ db: Database, id: String = UUID().uuidString, metadata m: BookMetadata, format: BookFormat,
                           fileSHA: String, fileSize: Int64, coverSHA: String?, manifest: BookManifest?,
                           addedAt: Date = Date(), hlc: String, reindex: Bool = true,
                           dirty: Bool = true, coverBlob: String? = nil) throws -> String {
        try db.run("""
            INSERT INTO book (id, title, sortTitle, authors, authorSort, series, seriesIndex, language, publisher, publishedDate,
                              description, isbn, format, fileSHA, fileSize, coverSHA, coverBlob, addedAt, hlc, dirty)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [id, m.title, sortKey(m.title), authorsDisplay(m.authors), sortKey(m.authors.first?.sortName ?? ""), m.series,
                  m.seriesIndex, m.language, m.publisher, m.publishedDate, m.description, m.isbn, format.rawValue, fileSHA,
                  fileSize, coverSHA, coverBlob, addedAt.timeIntervalSince1970, hlc, dirty])
        try linkAuthors(db, bookId: id, m.authors)
        for tag in m.tags { try addTag(db, bookId: id, tag) }
        if let manifest {
            let json = String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self)
            try db.run("INSERT INTO bookManifest (bookId, json) VALUES (?, ?)", [id, json])
        }
        if reindex { try Self.reindex(db, bookId: id) }
        return id
    }

    static func authorsDisplay(_ authors: [Person]) -> String { authors.map(\.name).joined(separator: " & ") }

    static func setAuthors(_ db: Database, bookId: String, _ authors: [Person], updateSortName: Bool = false) throws {
        try db.run("DELETE FROM bookAuthor WHERE bookId = ?", [bookId])
        try linkAuthors(db, bookId: bookId, authors, updateSortName: updateSortName)
        try db.run("UPDATE book SET authors = ?, authorSort = ? WHERE id = ?",
                   [authorsDisplay(authors), sortKey(authors.first?.sortName ?? ""), bookId])
    }

    /// Creates the authors and their `bookAuthor` edges (the book's own `authors` columns are the caller's job).
    private static func linkAuthors(_ db: Database, bookId: String, _ authors: [Person], updateSortName: Bool = false) throws {
        let conflict = updateSortName ? "DO UPDATE SET sortName = excluded.sortName" : "DO NOTHING"
        for (i, p) in authors.enumerated() {
            try db.run("INSERT INTO author (name, sortName) VALUES (?, ?) ON CONFLICT(name) \(conflict)", [p.name, p.sortName])
            try db.run("""
                INSERT OR IGNORE INTO bookAuthor (bookId, authorId, position)
                SELECT ?, id, ? FROM author WHERE name = ?
                """, [bookId, i, p.name])
        }
    }

    static func addTag(_ db: Database, bookId: String, _ name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try db.run("INSERT INTO tag (name) VALUES (?) ON CONFLICT(name) DO NOTHING", [name])
        try db.run("INSERT OR IGNORE INTO bookTag (bookId, tagId) SELECT ?, id FROM tag WHERE name = ?", [bookId, name])
    }

    /// Rewrites the book's FTS row from its current columns; removes it for tombstoned books.
    static func reindex(_ db: Database, bookId: String) throws {
        try db.execute(sql: """
            DELETE FROM bookSearch WHERE rowid = (SELECT rowid FROM book WHERE id = ?);
            INSERT INTO bookSearch (rowid, title, authors, series, tags, description)
            SELECT b.rowid, b.title, b.authors, b.series,
                   (SELECT group_concat(t.name, ' ') FROM bookTag bt JOIN tag t ON t.id = bt.tagId WHERE bt.bookId = b.id),
                   b.description
            FROM book b WHERE b.id = ? AND b.deleted = 0;
            """, arguments: [bookId, bookId])
    }

    /// `reindex` for many books at once (one statement pair per 500), e.g. a pulled sync page.
    static func reindex(_ db: Database, bookIds: Set<String>) throws {
        let ids = Array(bookIds)
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = StatementArguments(ids[start..<min(start + 500, ids.count)]), marks = databaseQuestionMarks(count: min(500, ids.count - start))
            try db.execute(sql: "DELETE FROM bookSearch WHERE rowid IN (SELECT rowid FROM book WHERE id IN (\(marks)))", arguments: chunk)
            try db.execute(sql: """
                INSERT INTO bookSearch (rowid, title, authors, series, tags, description)
                SELECT b.rowid, b.title, b.authors, b.series,
                       (SELECT group_concat(t.name, ' ') FROM bookTag bt JOIN tag t ON t.id = bt.tagId WHERE bt.bookId = b.id),
                       b.description
                FROM book b WHERE b.id IN (\(marks)) AND b.deleted = 0
                """, arguments: chunk)
        }
    }

    /// Sort key: case- and diacritic-folded, leading English article dropped, so a plain BINARY index sorts naturally.
    // ponytail: English articles only; per-language article lists when non-English libraries matter.
    static func sortKey(_ s: String) -> String {
        var k = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        for article in ["the ", "a ", "an "] where k.hasPrefix(article) && k.count > article.count {
            k.removeFirst(article.count)
            break
        }
        return k
    }
}

extension Database {
    /// Executes through GRDB's per-connection statement cache: for statements that run thousands of times in one transaction.
    func run(_ sql: String, _ arguments: StatementArguments = []) throws {
        try cachedStatement(sql: sql).execute(arguments: arguments)
    }
}
