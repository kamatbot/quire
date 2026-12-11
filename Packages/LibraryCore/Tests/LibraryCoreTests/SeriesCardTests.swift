// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite(.serialized) struct ProgressAndSeriesCardTests {
    @Test func progressSortAndSeriesCards() async throws {
        let library = try Library(root: Fixtures.tempDir())
        var ids: [String] = []
        let books: [(String, String?, Double?)] = [("A", "Saga", 1), ("B", "Saga", 2), ("C", "Saga", 3), ("D", "Saga", 4),
                                                    ("E", "Other", 1), ("F", nil, nil)]
        for (i, (title, series, index)) in books.enumerated() {
            let m = BookMetadata(title: title, authors: [Person(name: "Au \(title)")], series: series, seriesIndex: index)
            let id = try await library.pool.write { db in
                try Library.insertBook(db, metadata: m, format: .epub, fileSHA: "f\(i)", fileSize: 1, coverSHA: nil,
                                       manifest: nil, addedAt: .now, hlc: library.clock.now())
            }
            ids.append(id)
        }
        try await library.setReadingState(ids[1], locator: "x", progress: 0.5) // B
        try await library.setReadingState(ids[2], locator: "x", progress: 1) // C
        // Most progressed first, unread last (title order).
        #expect(try await library.books(BookQuery(sort: .progress)).map(\.title) == ["C", "B", "A", "D", "E", "F"])

        let cards = try await library.pool.read { try BookQuery().seriesCards($0) }
        #expect(cards.map(\.name) == ["Other", "Saga"]) // F has no series
        let saga = try #require(cards.last)
        #expect(saga.count == 4)
        #expect(saga.covers.map(\.title) == ["A", "B", "C"]) // series order, capped at 3
        #expect(abs(saga.progress - 0.375) < 1e-9)
        #expect(saga.author == "Au A")
        // The cards follow the scope: only finished books.
        let finished = try await library.pool.read { try BookQuery(filter: .status(.finished)).seriesCards($0) }
        #expect(finished.map(\.name) == ["Saga"] && finished[0].count == 1 && finished[0].progress == 1)
    }

    @Test func authorAndTagCards() async throws {
        let library = try Library(root: Fixtures.tempDir())
        var ids: [String] = []
        // (title, author, tags, cover): Zed has four books, one with a cover; Amy has one.
        let books: [(String, String, [String], String?)] = [("W", "Zed", ["Fantasy"], nil), ("X", "Zed", ["Fantasy"], nil),
                                                            ("Y", "Zed", ["Horror"], "c1"), ("Z", "Zed", [], nil),
                                                            ("A", "Amy", ["Fantasy"], nil)]
        for (i, (title, author, tags, cover)) in books.enumerated() {
            let m = BookMetadata(title: title, authors: [Person(name: author)], tags: tags)
            let id = try await library.pool.write { db in
                try Library.insertBook(db, metadata: m, format: .epub, fileSHA: "f\(i)", fileSize: 1, coverSHA: cover,
                                       manifest: nil, addedAt: .now, hlc: library.clock.now())
            }
            ids.append(id)
        }
        try await library.setReadingState(ids[0], locator: "x", progress: 1) // W
        try await library.deleteBook(ids[4]) // A: Amy and her tag edge drop out
        let authors = try await library.pool.read { try Library.authorCards($0) }
        #expect(authors.map(\.name) == ["Zed"])
        #expect(authors[0].count == 4 && abs(authors[0].progress - 0.25) < 1e-9)
        #expect(authors[0].covers.map(\.title) == ["Y", "W", "X"]) // the book with a cover leads, capped at 3
        let tags = try await library.pool.read { try Library.tagCards($0) }
        #expect(tags.map(\.name) == ["Fantasy", "Horror"])
        #expect(tags.map(\.count) == [2, 1])
    }
}
