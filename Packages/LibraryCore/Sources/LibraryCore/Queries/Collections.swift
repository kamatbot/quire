// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

/// Live collections for building context menus; a book's memberships are looked up when a menu asks.
public struct CollectionMenuState: Sendable, Hashable {
    public struct Item: Sendable, Hashable, Identifiable, FetchableRecord, Decodable {
        public var id: String
        public var name: String
    }

    public var items: [Item] = []
    private let reader: (any DatabaseReader)?

    public init() { reader = nil }
    init(items: [Item], reader: any DatabaseReader) { self.items = items; self.reader = reader }

    /// One indexed lookup (cheap enough for a menu being built), so memberships never sit in memory or wake observers.
    public func contains(_ bookId: String, in collectionId: String) -> Bool {
        (try? reader?.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM collectionBook WHERE collectionId = ? AND bookId = ?)",
                              arguments: [collectionId, bookId])
        }) ?? false
    }

    // Only the items count as state: they are what a view shows; membership is read live.
    public static func == (a: Self, b: Self) -> Bool { a.items == b.items }
    public func hash(into h: inout Hasher) { h.combine(items) }
}

extension Library {
    public func renameCollection(_ id: String, to name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try await pool.write { db in
            try db.execute(sql: "UPDATE collection SET name = ?, hlc = ?, dirty = 1 WHERE id = ? AND deleted = 0",
                           arguments: [name, self.clock.now(), id])
        }
    }

    /// Tombstones the collection (row stays for sync) and removes its memberships.
    public func deleteCollection(_ id: String) async throws {
        try await pool.write { db in
            try db.execute(sql: "UPDATE collection SET deleted = 1, dirty = 1, hlc = ? WHERE id = ?",
                           arguments: [self.clock.now(), id])
            try db.execute(sql: "DELETE FROM collectionBook WHERE collectionId = ?", arguments: [id])
        }
    }

    /// Membership is part of the collection record for sync, so the collection is stamped.
    public func removeBook(_ bookId: String, fromCollection collectionId: String) async throws {
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM collectionBook WHERE collectionId = ? AND bookId = ?",
                           arguments: [collectionId, bookId])
            try db.execute(sql: "UPDATE collection SET hlc = ?, dirty = 1 WHERE id = ? AND deleted = 0",
                           arguments: [self.clock.now(), collectionId])
        }
    }

    /// IDs of live collections that contain `bookId`.
    public func collectionIDs(containing bookId: String) async throws -> Set<String> {
        try await pool.read { db in try Self.collectionIDs(db, containing: bookId) }
    }

    public static func collectionIDs(_ db: Database, containing bookId: String) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: """
            SELECT cb.collectionId FROM collectionBook cb
            JOIN collection c ON c.id = cb.collectionId
            WHERE cb.bookId = ? AND c.deleted = 0
            """, arguments: [bookId]))
    }

    /// Observes the live collections (reads only `collection`), emitting when the list actually changes.
    public func observeCollectionMenu() -> AsyncValueObservation<CollectionMenuState> {
        let pool = self.pool
        return ValueObservation.trackingConstantRegion { db in
            CollectionMenuState(items: try CollectionMenuState.Item.fetchAll(db, sql: """
                SELECT id, name FROM collection WHERE deleted = 0 ORDER BY name
                """), reader: pool)
        }
        .removeDuplicates()
        .values(in: pool)
    }
}
