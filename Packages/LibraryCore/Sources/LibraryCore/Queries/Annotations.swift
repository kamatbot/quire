// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

public enum AnnotationType: String, Sendable, Codable, Hashable, CaseIterable {
    case highlight
    case note
    case bookmark
}

/// An annotation joined with its book metadata for library-wide highlight browsing and export.
public struct LibraryAnnotation: Sendable, Hashable, Identifiable, FetchableRecord, Decodable {
    public var id: String
    public var bookId: String
    public var type: String
    public var locator: String
    public var text: String?
    public var note: String?
    public var color: String?
    public var createdAt: Double
    public var bookTitle: String
    public var bookAuthors: String
    public var bookCoverSHA: String?

    public init(
        id: String,
        bookId: String,
        type: String,
        locator: String,
        text: String? = nil,
        note: String? = nil,
        color: String? = nil,
        createdAt: Double = 0,
        bookTitle: String,
        bookAuthors: String,
        bookCoverSHA: String? = nil
    ) {
        self.id = id
        self.bookId = bookId
        self.type = type
        self.locator = locator
        self.text = text
        self.note = note
        self.color = color
        self.createdAt = createdAt
        self.bookTitle = bookTitle
        self.bookAuthors = bookAuthors
        self.bookCoverSHA = bookCoverSHA
    }
}

public enum HighlightExportFormat: String, CaseIterable, Identifiable, Sendable {
    case markdown
    case obsidian
    case json
    case csv

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .markdown: "Markdown"
        case .obsidian: "Obsidian Markdown"
        case .json: "JSON"
        case .csv: "CSV"
        }
    }

    public var fileExtension: String {
        switch self {
        case .markdown, .obsidian: "md"
        case .json: "json"
        case .csv: "csv"
        }
    }
}

public enum HighlightExporter {
    private struct JSONExportRow: Codable, Sendable {
        var id: String
        var bookId: String
        var bookTitle: String
        var authors: String
        var type: String
        var color: String?
        var text: String?
        var note: String?
        var locator: String
        var createdAt: Date
    }

    public static func export(
        _ annotations: [LibraryAnnotation],
        format: HighlightExportFormat,
        tagsByBookId: [String: [String]] = [:],
        now: Date = .now
    ) throws -> Data {
        switch format {
        case .markdown:
            return Data(exportMarkdown(annotations).utf8)
        case .obsidian:
            return Data(exportObsidian(annotations, tagsByBookId: tagsByBookId, now: now).utf8)
        case .json:
            let rows = exportable(annotations).map { a in
                JSONExportRow(
                    id: a.id,
                    bookId: a.bookId,
                    bookTitle: a.bookTitle,
                    authors: a.bookAuthors,
                    type: a.type,
                    color: a.color,
                    text: a.text,
                    note: a.note,
                    locator: a.locator,
                    createdAt: Date(timeIntervalSince1970: a.createdAt)
                )
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(rows)
        case .csv:
            return Data(exportCSV(annotations).utf8)
        }
    }

    public static func exportString(
        _ annotations: [LibraryAnnotation],
        format: HighlightExportFormat,
        tagsByBookId: [String: [String]] = [:],
        now: Date = .now
    ) throws -> String {
        String(decoding: try export(annotations, format: format, tagsByBookId: tagsByBookId, now: now), as: UTF8.self)
    }

    private static func exportable(_ annotations: [LibraryAnnotation]) -> [LibraryAnnotation] {
        annotations.filter { $0.type == "highlight" || $0.type == "note" }
    }

    private static func groupedByBook(_ annotations: [LibraryAnnotation]) -> [(bookId: String, title: String, authors: String, items: [LibraryAnnotation])] {
        var order: [String] = []
        var grouped: [String: (title: String, authors: String, items: [LibraryAnnotation])] = [:]
        for item in exportable(annotations) {
            if grouped[item.bookId] == nil {
                order.append(item.bookId)
                grouped[item.bookId] = (item.bookTitle, item.bookAuthors, [item])
            } else {
                grouped[item.bookId]?.items.append(item)
            }
        }
        return order.compactMap { id in
            grouped[id].map { (id, $0.title, $0.authors, $0.items) }
        }
    }

    private static func exportMarkdown(_ annotations: [LibraryAnnotation]) -> String {
        let groups = groupedByBook(annotations)
        guard !groups.isEmpty else { return "" }
        var sections: [String] = []
        for group in groups {
            var blocks: [String] = ["# \(group.title)"]
            if !group.authors.isEmpty {
                blocks.append("*\(group.authors)*")
            }
            for item in group.items {
                let text = (item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    let quoted = text.split(separator: "\n", omittingEmptySubsequences: false)
                        .map { "> \($0)" }
                        .joined(separator: "\n")
                    blocks.append(quoted)
                }
                if let note = item.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    // Indented as a list item, so a note line like "# x" or "---" can't restructure the file.
                    blocks.append("- " + note.split(separator: "\n", omittingEmptySubsequences: false).joined(separator: "\n  "))
                }
            }
            sections.append(blocks.joined(separator: "\n\n"))
        }
        return sections.joined(separator: "\n\n---\n\n") + "\n"
    }

    private static func exportObsidian(_ annotations: [LibraryAnnotation], tagsByBookId: [String: [String]], now: Date) -> String {
        let groups = groupedByBook(annotations)
        let title: String
        let author: String
        if groups.count == 1, let single = groups.first {
            title = single.title
            author = single.authors
        } else {
            title = "Reading Highlights"
            let uniqueAuthors = Array(Set(groups.map(\.authors).filter { !$0.isEmpty })).sorted()
            author = uniqueAuthors.joined(separator: ", ")
        }
        var allTags: [String] = []
        var seenTags: Set<String> = []
        for g in groups {
            for tag in tagsByBookId[g.bookId] ?? [] where !tag.isEmpty && seenTags.insert(tag).inserted {
                allTags.append(tag)
            }
        }
        if seenTags.insert("highlights").inserted {
            allTags.append("highlights")
        }

        let iso = now.ISO8601Format()
        var frontmatter: [String] = [
            "---",
            "title: \(yamlQuoted(title))",
            "author: \(yamlQuoted(author))",
            "tags:"
        ]
        for tag in allTags {
            // Obsidian tags can't contain spaces.
            frontmatter.append("  - \(yamlQuoted(tag.split(whereSeparator: \.isWhitespace).joined(separator: "-")))")
        }
        frontmatter.append("exported: \(iso)")
        frontmatter.append("---")

        var body: [String] = [frontmatter.joined(separator: "\n")]
        for group in groups {
            let linkTitle = wikilinkSafe(group.title)
            body.append("## [[\(linkTitle)]]")
            if !group.authors.isEmpty {
                body.append("*\(group.authors)*")
            }
            for item in group.items {
                let text = (item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }
                    body.append((["> [!quote]"] + lines).joined(separator: "\n"))
                }
                if let note = item.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    let noteLines = note.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }
                    body.append((["> [!note]"] + noteLines).joined(separator: "\n"))
                }
            }
        }
        return body.joined(separator: "\n\n") + "\n"
    }

    private static func exportCSV(_ annotations: [LibraryAnnotation]) -> String {
        var lines: [String] = ["book_title,authors,type,color,text,note,created_at"]
        for item in exportable(annotations) {
            let created = Date(timeIntervalSince1970: item.createdAt).ISO8601Format()
            let row = [
                csvField(item.bookTitle),
                csvField(item.bookAuthors),
                csvField(item.type),
                csvField(item.color ?? ""),
                csvField(item.text ?? ""),
                csvField(item.note ?? ""),
                csvField(created),
            ].joined(separator: ",")
            lines.append(row)
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func csvField(_ raw: String) -> String {
        // Highlight text comes from untrusted books: a leading = + - @ (or tab/CR) would run as a spreadsheet formula.
        let value = raw.first.map { "=+-@\t\r".contains($0) } == true ? "'" + raw : raw
        let needsQuotes = value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r")
        guard needsQuotes else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func yamlQuoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return "\"\(escaped)\""
    }

    private static func wikilinkSafe(_ value: String) -> String {
        value
            .replacingOccurrences(of: "[", with: "(")
            .replacingOccurrences(of: "]", with: ")")
            .replacingOccurrences(of: "|", with: "-")
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "^", with: "")
    }
}

/// A highlight, note, or bookmark attached to a book.
public struct Annotation: Sendable, Hashable, Identifiable, FetchableRecord, Decodable {
    public var id: String
    public var bookId: String
    public var type: String
    public var locator: String
    public var text: String?
    public var note: String?
    public var color: String?
    public var createdAt: Double

    public init(id: String, bookId: String, type: String, locator: String,
                text: String? = nil, note: String? = nil, color: String? = nil, createdAt: Double = 0) {
        self.id = id
        self.bookId = bookId
        self.type = type
        self.locator = locator
        self.text = text
        self.note = note
        self.color = color
        self.createdAt = createdAt
    }

    /// Decoded EPUB highlight range: chapter spine index plus reader.js start/end text anchors.
    public struct Location: Sendable, Hashable, Codable {
        public var spine: Int
        public var start: String
        public var end: String

        public init(spine: Int, start: String, end: String) {
            self.spine = spine
            self.start = start
            self.end = end
        }

        public var json: String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return String(decoding: try! encoder.encode(self), as: UTF8.self)
        }
    }

    /// Decoded locator, or nil when malformed or not an EPUB range locator.
    public var location: Location? {
        guard locator.utf8.count < 4096,
              let loc = try? JSONDecoder().decode(Location.self, from: Data(locator.utf8)),
              loc.spine >= 0,
              Self.isValidAnchor(loc.start), Self.isValidAnchor(loc.end) else { return nil }
        return loc
    }

    private static func isValidAnchor(_ a: String) -> Bool {
        !a.isEmpty && a.count < 512 && a.allSatisfy { "0123456789/:".contains($0) }
    }

    /// Parses `<child index path>:<offset>` for document-order comparison.
    static func parseAnchor(_ anchor: String) -> (path: [Int], offset: Int)? {
        let parts = anchor.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let offset = Int(parts[1]), offset >= 0 else { return nil }
        if parts[0].isEmpty { return ([], offset) }
        var path: [Int] = []
        for seg in parts[0].split(separator: "/", omittingEmptySubsequences: false) {
            guard let i = Int(seg), i >= 0 else { return nil }
            path.append(i)
        }
        return (path, offset)
    }

    fileprivate var sortKey: SortKey {
        if let loc = location, let parsed = Self.parseAnchor(loc.start) {
            return SortKey(spine: loc.spine, hasAnchor: true, path: parsed.path, offset: parsed.offset, createdAt: createdAt, id: id)
        }
        return SortKey(spine: location?.spine ?? .max, hasAnchor: false, path: [], offset: .max, createdAt: createdAt, id: id)
    }

    fileprivate struct SortKey: Comparable {
        let spine: Int
        let hasAnchor: Bool
        let path: [Int]
        let offset: Int
        let createdAt: Double
        let id: String

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.spine != rhs.spine { return lhs.spine < rhs.spine }
            if lhs.hasAnchor != rhs.hasAnchor { return lhs.hasAnchor }
            if lhs.path != rhs.path { return lhs.path.lexicographicallyPrecedes(rhs.path) }
            if lhs.offset != rhs.offset { return lhs.offset < rhs.offset }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
    }
}

extension Library {
    /// Non-deleted annotations of a book in reading order: spine, then start anchor in document order, then createdAt.
    public func annotations(of bookId: String) async throws -> [Annotation] {
        let rows = try await pool.read { db in
            try Annotation.fetchAll(db, sql: """
                SELECT id, bookId, type, locator, text, note, color, createdAt
                FROM annotation WHERE bookId = ? AND deleted = 0
                """, arguments: [bookId])
        }
        // Key computed once per row (it JSON-decodes the locator). SortKey ends in id, so the order is total and no SQL ORDER BY is needed.
        return rows.map { ($0.sortKey, $0) }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    public func allAnnotations(
        search: String = "",
        bookId: String? = nil,
        color: String? = nil,
        type: AnnotationType? = nil
    ) async throws -> [LibraryAnnotation] {
        try await pool.read { db in
            try Self.allAnnotations(db, search: search, bookId: bookId, color: color, type: type)
        }
    }

    public func observeAllAnnotations(
        search: String = "",
        bookId: String? = nil,
        color: String? = nil,
        type: AnnotationType? = nil
    ) -> AsyncValueObservation<[LibraryAnnotation]> {
        observe { db in
            try Self.allAnnotations(db, search: search, bookId: bookId, color: color, type: type)
        }
    }

    public static func allAnnotations(
        _ db: Database,
        search: String = "",
        bookId: String? = nil,
        color: String? = nil,
        type: AnnotationType? = nil
    ) throws -> [LibraryAnnotation] {
        var clauses = ["a.deleted = 0", "b.deleted = 0"]
        var args: StatementArguments = []

        if let bookId, !bookId.isEmpty {
            clauses.append("a.bookId = ?")
            args += [bookId]
        }
        if let color, !color.isEmpty {
            clauses.append("coalesce(a.color, 'yellow') = ?") // no colour shows as yellow
            args += [color]
        }
        if let type {
            clauses.append("a.type = ?")
            args += [type.rawValue]
        }
        let trimmedSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearch.isEmpty {
            let escaped = trimmedSearch
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let pattern = "%\(escaped)%"
            clauses.append("""
                (coalesce(a.text, '') LIKE ? ESCAPE '\\'
                 OR coalesce(a.note, '') LIKE ? ESCAPE '\\'
                 OR b.title LIKE ? ESCAPE '\\'
                 OR b.authors LIKE ? ESCAPE '\\')
                """)
            args += [pattern, pattern, pattern, pattern]
        }

        return try LibraryAnnotation.fetchAll(db, sql: """
            SELECT a.id, a.bookId, a.type, a.locator, a.text, a.note, a.color, a.createdAt,
                   b.title AS bookTitle, b.authors AS bookAuthors, b.coverSHA AS bookCoverSHA
            FROM annotation a
            JOIN book b ON b.id = a.bookId
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY a.createdAt DESC, a.id ASC
            """, arguments: args)
    }

    public func bookTags(for bookIds: Set<String>) async throws -> [String: [String]] {
        guard !bookIds.isEmpty else { return [:] }
        let ids = Array(bookIds)
        return try await pool.read { db in
            var result: [String: [String]] = [:]
            for start in stride(from: 0, to: ids.count, by: 500) {
                let slice = Array(ids[start..<min(start + 500, ids.count)])
                let marks = databaseQuestionMarks(count: slice.count)
                for row in try Row.fetchAll(db, sql: """
                    SELECT bt.bookId, t.name
                    FROM bookTag bt
                    JOIN tag t ON t.id = bt.tagId
                    WHERE bt.bookId IN (\(marks))
                    ORDER BY t.name COLLATE NOCASE ASC
                    """, arguments: StatementArguments(slice)) {
                    result[row[0] as String, default: []].append(row[1])
                }
            }
            return result
        }
    }

    @discardableResult
    public func addHighlight(bookId: String, locator: String, text: String,
                             color: String = "yellow", note: String? = nil) async throws -> String {
        let id = UUID().uuidString
        let cleanNote = Self.normalizedNote(note)
        let type = cleanNote != nil ? "note" : "highlight"
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO annotation (id, bookId, type, locator, text, note, color, createdAt, hlc, dirty, deleted)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 0)
                """, arguments: [id, bookId, type, locator, text, cleanNote, color,
                                 Date().timeIntervalSince1970, self.clock.now()])
        }
        return id
    }

    /// A bookmark: `locator` is the reader's position JSON (not a highlight range); `text` is the start of the page.
    @discardableResult
    public func addBookmark(bookId: String, locator: String, text: String) async throws -> String {
        let id = UUID().uuidString
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO annotation (id, bookId, type, locator, text, note, color, createdAt, hlc, dirty, deleted)
                VALUES (?, ?, 'bookmark', ?, ?, NULL, NULL, ?, ?, 1, 0)
                """, arguments: [id, bookId, locator, text, Date().timeIntervalSince1970, self.clock.now()])
        }
        return id
    }

    public func updateAnnotation(_ id: String, note: String?, color: String?) async throws {
        let cleanNote = Self.normalizedNote(note)
        let type = cleanNote != nil ? "note" : "highlight"
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE annotation SET type = ?, note = ?, color = ?, hlc = ?, dirty = 1
                WHERE id = ? AND deleted = 0
                """, arguments: [type, cleanNote, color, self.clock.now(), id])
        }
    }

    public func deleteAnnotation(_ id: String) async throws {
        try await pool.write { db in
            try db.execute(sql: "UPDATE annotation SET deleted = 1, dirty = 1, hlc = ? WHERE id = ?",
                           arguments: [self.clock.now(), id])
        }
    }

    private static func normalizedNote(_ note: String?) -> String? {
        guard let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
