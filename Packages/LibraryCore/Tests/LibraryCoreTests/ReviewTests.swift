// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct ReviewTests {
    private func libraryWithBook() async throws -> (Library, String) {
        let lib = try Library(root: Fixtures.tempDir())
        let url = Fixtures.tempDir().appending(path: "book.epub")
        try Fixtures.zip(Fixtures.epub3(), to: url)
        guard case .imported(let id) = await lib.importFiles([url]).first else { throw CocoaError(.fileReadUnknown) }
        return (lib, id)
    }

    @Test func roundTripClampAndTombstone() async throws {
        let (lib, id) = try await libraryWithBook()
        #expect(try await lib.review(of: id) == nil)

        try await lib.setReview(bookId: id, rating: 4, note: "Loved it")
        let r = try #require(try await lib.review(of: id))
        #expect(r.rating == 4 && r.note == "Loved it")

        try await lib.setReview(bookId: id, rating: 99, note: String(repeating: "x", count: 900))
        let clamped = try #require(try await lib.review(of: id))
        #expect(clamped.rating == 5 && clamped.note.count == 500)
        try await lib.setReview(bookId: id, rating: -3, note: "still here")
        #expect(try await lib.review(of: id)?.rating == 0)

        try await lib.setReview(bookId: id, rating: 0, note: "")
        #expect(try await lib.review(of: id) == nil)
        let flags = try await lib.pool.read { try Int.fetchOne($0, sql: "SELECT deleted * 10 + dirty FROM review WHERE bookId = ?", arguments: [id]) }
        #expect(flags == 11) // tombstone stays for sync, dirty
        try await lib.setReview(bookId: id, rating: 2, note: "") // and can come back
        #expect(try await lib.review(of: id)?.rating == 2)
    }
}
