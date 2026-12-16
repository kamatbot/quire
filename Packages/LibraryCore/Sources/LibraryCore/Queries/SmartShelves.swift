// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

/// A saved rule-based shelf whose membership updates dynamically from the library database.
public struct SmartShelf: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var definition: SmartShelfDefinition
    public var createdAt: Date
    public var bookCount: Int?

    public init(id: String, name: String, definition: SmartShelfDefinition, createdAt: Date = Date(), bookCount: Int? = nil) {
        self.id = id
        self.name = name
        self.definition = definition
        self.createdAt = createdAt
        self.bookCount = bookCount
    }

    /// Computes the live matching book count for this shelf's definition.
    public func count(in library: Library) async throws -> Int {
        try await library.bookCount(for: definition)
    }
}

public struct SmartShelfDefinition: Codable, Sendable, Hashable {
    public enum MatchMode: String, Codable, Sendable, Hashable, CaseIterable {
        case all
        case any
    }

    public var match: MatchMode
    public var rules: [SmartShelfRule]

    public init(match: MatchMode = .all, rules: [SmartShelfRule] = []) {
        self.match = match
        self.rules = rules
    }

    var needsReadingState: Bool {
        rules.contains {
            if case .status = $0 { true } else { false }
        }
    }

    var needsReview: Bool {
        rules.contains {
            if case .minRating = $0 { true } else { false }
        }
    }

    /// Compiles the definition into a strictly parameterized SQL predicate over `book b`
    /// (plus `readingState rs` when `needsReadingState` and `review rv` when `needsReview`).
    func sqlPredicate(now: Date = Date()) -> (sql: String, arguments: StatementArguments) {
        guard !rules.isEmpty else { return ("0 = 1", []) }
        var clauses: [String] = []
        var args: StatementArguments = []
        for rule in rules {
            let (clause, ruleArgs) = rule.sqlPredicate(now: now)
            clauses.append(clause)
            args += ruleArgs
        }
        let joiner = match == .all ? " AND " : " OR "
        return ("(\(clauses.joined(separator: joiner)))", args)
    }
}

public enum SmartShelfRule: Codable, Sendable, Hashable {
    case status(ReadingStatus)
    case tag(String)
    case notTag(String)
    case author(String)
    case series(String)
    case inSeries(Bool)
    case format(BookFormat)
    case minRating(Int)
    case hasCover(Bool)
    case addedWithinDays(Int)

    func sqlPredicate(now: Date = Date()) -> (sql: String, arguments: StatementArguments) {
        switch self {
        case .status(.unread):
            return ("(rs.progress IS NULL OR rs.progress = 0)", [])
        case .status(.reading):
            return ("(rs.progress > 0 AND rs.progress < 1)", [])
        case .status(.finished):
            return ("(rs.progress >= 1)", [])
        case .tag(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return ("0 = 1", []) }
            return ("""
                EXISTS (SELECT 1 FROM bookTag bt JOIN tag t ON t.id = bt.tagId \
                WHERE bt.bookId = b.id AND t.name = ? COLLATE NOCASE)
                """, [trimmed])
        case .notTag(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return ("1 = 1", []) }
            return ("""
                NOT EXISTS (SELECT 1 FROM bookTag bt JOIN tag t ON t.id = bt.tagId \
                WHERE bt.bookId = b.id AND t.name = ? COLLATE NOCASE)
                """, [trimmed])
        case .author(let substring):
            let trimmed = substring.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return ("0 = 1", []) }
            return ("(b.authors LIKE ? ESCAPE '\\')", [Self.likePattern(trimmed)])
        case .series(let substring):
            let trimmed = substring.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return ("0 = 1", []) }
            return ("(b.series IS NOT NULL AND b.series LIKE ? ESCAPE '\\')", [Self.likePattern(trimmed)])
        case .inSeries(let yes):
            return (yes ? "(b.series IS NOT NULL)" : "(b.series IS NULL)", [])
        case .format(let format):
            return ("(b.format = ?)", [format.rawValue])
        case .minRating(let minStars):
            let clamped = min(max(minStars, 1), 5)
            return ("(rv.rating IS NOT NULL AND rv.rating >= ?)", [clamped])
        case .hasCover(let yes):
            return (yes ? "(b.coverSHA IS NOT NULL)" : "(b.coverSHA IS NULL)", [])
        case .addedWithinDays(let days):
            let cutoff = now.timeIntervalSince1970 - Double(max(0, days)) * 86_400
            return ("(b.addedAt >= ?)", [cutoff])
        }
    }

    private static func likePattern(_ substring: String) -> String {
        let escaped = substring
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return "%\(escaped)%"
    }
}

public enum SmartShelfError: Error, Sendable, LocalizedError {
    case emptyName

    public var errorDescription: String? {
        switch self {
        case .emptyName: "Smart shelf name cannot be empty."
        }
    }
}

extension Library {
    @discardableResult
    public func createSmartShelf(named name: String, definition: SmartShelfDefinition) async throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SmartShelfError.emptyName }
        let id = UUID().uuidString
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let rulesJSON = String(decoding: try encoder.encode(definition), as: UTF8.self)
        let now = Date().timeIntervalSince1970
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO smartShelf (id, name, rulesJSON, createdAt, hlc, dirty, deleted)
                VALUES (?, ?, ?, ?, ?, 1, 0)
                """, arguments: [id, trimmed, rulesJSON, now, self.clock.now()])
        }
        return id
    }

    public func updateSmartShelf(id: String, name: String, definition: SmartShelfDefinition) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SmartShelfError.emptyName }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let rulesJSON = String(decoding: try encoder.encode(definition), as: UTF8.self)
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE smartShelf SET name = ?, rulesJSON = ?, hlc = ?, dirty = 1
                WHERE id = ? AND deleted = 0
                """, arguments: [trimmed, rulesJSON, self.clock.now(), id])
        }
    }

    public func deleteSmartShelf(_ id: String) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE smartShelf SET deleted = 1, dirty = 1, hlc = ? WHERE id = ?
                """, arguments: [self.clock.now(), id])
        }
    }

    public func smartShelves() async throws -> [SmartShelf] {
        try await pool.read { try Self.smartShelves($0) }
    }

    public static func smartShelves(_ db: Database) throws -> [SmartShelf] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT id, name, rulesJSON, createdAt FROM smartShelf
            WHERE deleted = 0 ORDER BY createdAt, name COLLATE NOCASE
            """)
        let decoder = JSONDecoder()
        return try rows.compactMap { row in
            let id: String = row["id"]
            let name: String = row["name"]
            let rulesJSON: String = row["rulesJSON"]
            let createdAt: Double = row["createdAt"]
            guard let def = try? decoder.decode(SmartShelfDefinition.self, from: Data(rulesJSON.utf8)) else {
                return nil
            }
            let count = try BookQuery(filter: .smartShelf(def)).count(db)
            return SmartShelf(id: id, name: name, definition: def,
                              createdAt: Date(timeIntervalSince1970: createdAt), bookCount: count)
        }
    }

    public func observeSmartShelves() -> AsyncValueObservation<[SmartShelf]> {
        ValueObservation.tracking { db in
            try Self.smartShelves(db)
        }
        .removeDuplicates()
        .values(in: pool)
    }

    public func bookCount(for definition: SmartShelfDefinition) async throws -> Int {
        try await pool.read { db in
            try BookQuery(filter: .smartShelf(definition)).count(db)
        }
    }
}
