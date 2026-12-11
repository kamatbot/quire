// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

/// The reader's own rating (1–5, 0 = unrated) and short note for a book. Synced as kind `review`.
public struct BookReview: Sendable, Hashable {
    public var rating: Int
    public var note: String
    public var updatedAt: Date
}

extension Library {
    public static let maxNoteLength = 500

    public func review(of bookId: String) async throws -> BookReview? {
        try await pool.read { db in
            try Row.fetchOne(db, sql: "SELECT rating, note, updatedAt FROM review WHERE bookId = ? AND deleted = 0", arguments: [bookId])
                .map { BookReview(rating: $0["rating"], note: $0["note"], updatedAt: Date(timeIntervalSince1970: $0["updatedAt"])) }
        }
    }

    /// Clamps rating to 0…5 and the note to 500 characters. Clearing both tombstones the row (it stays for sync).
    public func setReview(bookId: String, rating: Int, note: String) async throws {
        let rating = min(max(rating, 0), 5), note = String(note.prefix(Self.maxNoteLength))
        try await pool.write { db in
            let hlc = self.clock.now(), now = Date().timeIntervalSince1970
            if rating == 0, note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try db.execute(sql: "UPDATE review SET deleted = 1, dirty = 1, hlc = ?, updatedAt = ? WHERE bookId = ? AND deleted = 0",
                               arguments: [hlc, now, bookId])
                return
            }
            try db.execute(sql: """
                INSERT INTO review (bookId, rating, note, updatedAt, hlc, dirty, deleted) VALUES (?, ?, ?, ?, ?, 1, 0)
                ON CONFLICT(bookId) DO UPDATE SET rating = excluded.rating, note = excluded.note, updatedAt = excluded.updatedAt,
                    hlc = excluded.hlc, dirty = 1, deleted = 0
                """, arguments: [bookId, rating, note, now, hlc])
        }
    }
}
