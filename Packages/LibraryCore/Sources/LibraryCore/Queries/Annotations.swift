// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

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
