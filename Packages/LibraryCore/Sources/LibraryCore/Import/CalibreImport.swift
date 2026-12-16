// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

public struct CalibreImportReport: Sendable, Equatable {
    public struct Skipped: Sendable, Equatable {
        public var title: String
        public var reason: String

        public init(title: String, reason: String) {
            self.title = title
            self.reason = reason
        }
    }

    public fileprivate(set) var importedIDs: [String] = []
    public fileprivate(set) var duplicateIDs: [String] = []
    public var imported = 0
    public var duplicates = 0
    public var skipped: [Skipped] = []

    public init(imported: Int = 0, duplicates: Int = 0, skipped: [Skipped] = []) {
        self.imported = imported
        self.duplicates = duplicates
        self.skipped = skipped
    }
}

public enum CalibreImportError: Error, LocalizedError, Sendable {
    case missingDatabase
    case unreadableDatabase(String)

    public var errorDescription: String? {
        switch self {
        case .missingDatabase: "No metadata.db found in the selected folder."
        case .unreadableDatabase(let message): "Can’t read calibre database: \(message)"
        }
    }
}

extension Library {
    /// Imports a calibre library folder: reads `metadata.db` read-only, validates every file path stays inside `folder`,
    /// imports EPUB (preferred) or PDF files through `importFiles`, which applies calibre's metadata as each new book is written.
    public func importCalibreLibrary(
        at folder: URL,
        onProgress: (@Sendable (Int, Int) async -> Void)? = nil
    ) async throws -> CalibreImportReport {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        guard case .ok(let dbURL) = CalibreReader.safeFileURL(in: root, relativeDir: "", fileName: "metadata.db") else {
            throw CalibreImportError.missingDatabase
        }

        let catalog = try CalibreReader.read(databaseURL: dbURL, root: root)
        var report = CalibreImportReport(skipped: catalog.skipped)
        let total = catalog.totalBooks
        var done = catalog.skipped.count
        await onProgress?(done, total)

        // One importFiles call: books are written (metadata included) in batches of 100, so observers fire once per
        // batch instead of twice per 24 books. Run it from a `.utility` task, as the app does.
        let entries = catalog.entries
        let results = await importFiles(entries.map(\.fileURL), hint: { entries[$0].hint }) { _ in
            done += 1
            await onProgress?(done, total)
        }
        for (entry, result) in zip(entries, results) {
            switch result {
            case .imported(let id): report.imported += 1; report.importedIDs.append(id)
            case .duplicate(let id): report.duplicates += 1; report.duplicateIDs.append(id) // existing books are left untouched (not dirtied, not re-synced)
            case .failed(let reason): report.skipped.append(.init(title: entry.title, reason: reason))
            }
        }
        return report
    }
}

// MARK: - Calibre DB reader & trust boundary

private struct CalibreEntry: Sendable {
    var fileURL: URL
    var root: URL
    var bookDir: String
    var hasCover: Bool
    var title: String
    var authors: [Person]
    var series: String?
    var seriesIndex: Double?
    var tags: [String]
    var rawComment: String? // plain text and cover.jpg are resolved in `hint`, only for books new to the library
    var publisher: String?
    var isbn: String?
    var publishedDate: String?

    var hint: ImportHint {
        let cover: URL? = if hasCover, case .ok(let url) = CalibreReader.safeFileURL(in: root, relativeDir: bookDir, fileName: "cover.jpg") {
            url
        } else {
            nil
        }
        return ImportHint(title: title, authors: authors, series: series, seriesIndex: seriesIndex, tags: tags,
                          description: rawComment.flatMap { CalibreReader.plainDescription($0) },
                          publisher: publisher, isbn: isbn, publishedDate: publishedDate, coverURL: cover)
    }
}

private struct CalibreCatalog: Sendable {
    var totalBooks: Int
    var entries: [CalibreEntry]
    var skipped: [CalibreImportReport.Skipped]
}

enum CalibreReader {
    private enum Caps {
        static let title = 500
        static let short = 200
        static let tag = 100
        static let isbn = 32
        static let rawComment = 100_000
        static let comment = 20_000
        static let path = 1024
        static let fileName = 512
        static let authorsPerBook = 20
        static let tagsPerBook = 50
    }

    enum PathCheck: Equatable {
        case ok(URL)
        case unsafe
        case missing
    }

    fileprivate static func read(databaseURL: URL, root: URL) throws -> CalibreCatalog {
        var config = Configuration()
        config.readonly = true
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA query_only = ON")
        }

        let queue: DatabaseQueue
        do {
            queue = try DatabaseQueue(path: databaseURL.path, configuration: config)
        } catch {
            throw CalibreImportError.unreadableDatabase(error.localizedDescription)
        }

        struct RawBook {
            var id: Int64
            var title: String
            var pubdate: String?
            var seriesIndex: Double?
            var authorSort: String?
            var isbn: String?
            var path: String
            var hasCover: Bool
        }

        let books: [RawBook]
        let authorsByBook: [Int64: [(name: String, sort: String?)]]
        let seriesByBook: [Int64: String]
        let tagsByBook: [Int64: [String]]
        let commentsByBook: [Int64: String]
        let isbnByBook: [Int64: String]
        let publisherByBook: [Int64: String]
        let dataByBook: [Int64: [(format: String, name: String)]]

        do {
            (books, authorsByBook, seriesByBook, tagsByBook, commentsByBook, isbnByBook, publisherByBook, dataByBook) = try queue.read { db in
                let rawBooks: [RawBook] = try Row.fetchAll(db, sql: """
                    SELECT * FROM books ORDER BY id
                    """).map { row in // *: calibre drops columns across versions (books.isbn is gone); missing ones read as nil
                        RawBook(
                            id: row["id"],
                            title: row["title"] ?? "",
                            pubdate: row["pubdate"],
                            seriesIndex: row["series_index"],
                            authorSort: row["author_sort"],
                            isbn: row["isbn"],
                            path: row["path"] ?? "",
                            hasCover: (row["has_cover"] as Int? ?? 0) != 0
                        )
                    }

                var authors: [Int64: [(name: String, sort: String?)]] = [:]
                for row in try Row.fetchAll(db, sql: """
                    SELECT bal.book, a.name, a.sort
                    FROM books_authors_link bal
                    JOIN authors a ON a.id = bal.author
                    ORDER BY bal.book, bal.id
                    """) {
                    let bookId: Int64 = row["book"]
                    if (authors[bookId]?.count ?? 0) < Caps.authorsPerBook, let name: String = row["name"] {
                        authors[bookId, default: []].append((name, row["sort"]))
                    }
                }

                var series: [Int64: String] = [:]
                for row in try Row.fetchAll(db, sql: """
                    SELECT bsl.book, s.name
                    FROM books_series_link bsl
                    JOIN series s ON s.id = bsl.series
                    """) {
                    if let name: String = row["name"] { series[row["book"]] = name }
                }

                var tags: [Int64: [String]] = [:]
                for row in try Row.fetchAll(db, sql: """
                    SELECT btl.book, t.name
                    FROM books_tags_link btl
                    JOIN tags t ON t.id = btl.tag
                    ORDER BY btl.book, btl.id
                    """) {
                    let bookId: Int64 = row["book"]
                    if (tags[bookId]?.count ?? 0) < Caps.tagsPerBook, let name: String = row["name"] {
                        tags[bookId, default: []].append(name)
                    }
                }

                var comments: [Int64: String] = [:]
                for row in try Row.fetchAll(db, sql: "SELECT book, text FROM comments") {
                    if let text: String = row["text"] { comments[row["book"]] = text }
                }

                var isbns: [Int64: String] = [:]
                for row in try Row.fetchAll(db, sql: "SELECT book, val FROM identifiers WHERE lower(type) = 'isbn'") {
                    if let val: String = row["val"] { isbns[row["book"]] = val }
                }

                var publishers: [Int64: String] = [:]
                for row in try Row.fetchAll(db, sql: """
                    SELECT bpl.book, p.name
                    FROM books_publishers_link bpl
                    JOIN publishers p ON p.id = bpl.publisher
                    """) {
                    if let name: String = row["name"] { publishers[row["book"]] = name }
                }

                var data: [Int64: [(format: String, name: String)]] = [:]
                for row in try Row.fetchAll(db, sql: "SELECT book, format, name FROM data ORDER BY book, id") {
                    if let format: String = row["format"], let name: String = row["name"] {
                        data[row["book"], default: []].append((format, name))
                    }
                }

                return (rawBooks, authors, series, tags, comments, isbns, publishers, data)
            }
        } catch {
            throw CalibreImportError.unreadableDatabase(error.localizedDescription)
        }

        var entries: [CalibreEntry] = []
        var skipped: [CalibreImportReport.Skipped] = []

        for book in books {
            let title = cap(book.title, max: Caps.title) ?? "Untitled"
            let files = dataByBook[book.id] ?? []

            let chosen = files.first { $0.format.caseInsensitiveCompare("epub") == .orderedSame }
                ?? files.first { $0.format.caseInsensitiveCompare("pdf") == .orderedSame }

            guard let chosen else {
                if files.isEmpty {
                    skipped.append(.init(title: title, reason: "no book files"))
                } else {
                    var seen: Set<String> = []
                    let formats = files.compactMap { f -> String? in
                        guard let u = cap(f.format.uppercased(), max: 16), seen.insert(u).inserted else { return nil }
                        return u
                    }.prefix(5).joined(separator: ", ")
                    skipped.append(.init(title: title, reason: "unsupported format (\(formats))"))
                }
                continue
            }

            guard book.path.count <= Caps.path, chosen.name.count <= Caps.fileName else {
                skipped.append(.init(title: title, reason: "unsafe path"))
                continue
            }

            let fileName = "\(chosen.name).\(chosen.format.lowercased())"
            let fileURL: URL
            switch safeFileURL(in: root, relativeDir: book.path, fileName: fileName) {
            case .ok(let url): fileURL = url
            case .unsafe:
                skipped.append(.init(title: title, reason: "unsafe path"))
                continue
            case .missing:
                skipped.append(.init(title: title, reason: "file not found"))
                continue
            }

            let people = buildAuthors(authorsByBook[book.id] ?? [], bookAuthorSort: book.authorSort)
            let series = cap(seriesByBook[book.id], max: Caps.short)
            let seriesIndex: Double? = series != nil ? book.seriesIndex.flatMap { $0.isFinite ? $0 : nil } : nil
            let tags = deduplicateTags(tagsByBook[book.id] ?? [])
            let rawComment = commentsByBook[book.id].map { String($0.prefix(Caps.rawComment)) }
            let publisher = cap(publisherByBook[book.id], max: Caps.short)
            let isbn = cap(isbnByBook[book.id], max: Caps.isbn) ?? cap(book.isbn, max: Caps.isbn)
            let publishedDate = parsePubdate(book.pubdate)

            entries.append(CalibreEntry(
                fileURL: fileURL,
                root: root,
                bookDir: book.path,
                hasCover: book.hasCover,
                title: title,
                authors: people,
                series: series,
                seriesIndex: seriesIndex,
                tags: tags,
                rawComment: rawComment,
                publisher: publisher,
                isbn: isbn,
                publishedDate: publishedDate
            ))
        }

        return CalibreCatalog(totalBooks: books.count, entries: entries, skipped: skipped)
    }

    /// Validates that `<root>/<relativeDir>/<fileName>` is a regular file strictly inside `root`,
    /// rejecting `..`, absolute paths, backslashes, NUL bytes, and symlinks that escape `root`.
    static func safeFileURL(in root: URL, relativeDir: String, fileName: String) -> PathCheck {
        guard !fileName.isEmpty,
              !fileName.contains("\0"), !fileName.contains("/"), !fileName.contains("\\"),
              fileName != ".", fileName != ".." else { return .unsafe }

        var components: [String] = []
        if !relativeDir.isEmpty {
            guard !relativeDir.contains("\0"), !relativeDir.contains("\\"),
                  !relativeDir.hasPrefix("/"), !relativeDir.hasPrefix("~") else { return .unsafe }
            for part in relativeDir.split(separator: "/", omittingEmptySubsequences: false) {
                let s = String(part)
                guard !s.isEmpty, s != ".", s != ".." else { return .unsafe }
                components.append(s)
            }
        }
        components.append(fileName)

        let canonicalRoot = root // callers pass a root already canonicalised once (resolvingSymlinksInPath + standardized)
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"

        var candidate = canonicalRoot
        for part in components {
            candidate.appendPathComponent(part, isDirectory: false)
        }

        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(rootPrefix) else { return .unsafe }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            // Dangling symlink pointing outside root: treat as unsafe rather than missing.
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) != nil { return .unsafe }
            return .missing
        }
        return isDir.boolValue ? .unsafe : .ok(resolved)
    }

    static func plainDescription(_ raw: String) -> String? {
        cap(MetadataLookup.plainText(raw), max: Caps.comment)
    }

    static func parsePubdate(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10 else { return nil }
        let date = String(trimmed.prefix(10))
        guard date != "0101-01-01" else { return nil }
        let bytes = Array(date.utf8)
        guard bytes.count == 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-") else { return nil }
        for i in [0, 1, 2, 3, 5, 6, 8, 9] where !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[i]) {
            return nil
        }
        return date
    }

    private static func buildAuthors(_ raw: [(name: String, sort: String?)], bookAuthorSort: String?) -> [Person] {
        let sortParts: [String] = (bookAuthorSort ?? "")
            .components(separatedBy: " & ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let useBookSort = sortParts.count == raw.count

        var out: [Person] = []
        for (i, author) in raw.enumerated() {
            guard let name = cap(author.name, max: Caps.short) else { continue }
            let sort: String? = if useBookSort {
                cap(sortParts[i], max: Caps.short) ?? cap(author.sort, max: Caps.short)
            } else {
                cap(author.sort, max: Caps.short) ?? (i == 0 ? cap(bookAuthorSort, max: Caps.short) : nil)
            }
            out.append(Person(name: name, sortName: sort))
        }
        return out
    }

    private static func deduplicateTags(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for t in raw {
            guard let clean = cap(t, max: Caps.tag) else { continue }
            if seen.insert(clean.lowercased()).inserted {
                out.append(clean)
            }
        }
        return out
    }

    private static func cap(_ s: String?, max: Int) -> String? {
        guard let s else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count <= max ? trimmed : String(trimmed.prefix(max))
    }
}
