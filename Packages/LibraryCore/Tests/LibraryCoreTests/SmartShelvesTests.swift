// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct SmartShelvesTests {
    private func makeSeededLibrary() async throws -> (Library, (b1: String, b2: String, b3: String, b4: String)) {
        let lib = try Library(root: Fixtures.tempDir())
        let now = Date()
        let oldDate = now.addingTimeInterval(-60 * 86_400) // 60 days ago

        let ids = try await lib.pool.write { db -> (String, String, String, String) in
            let b1 = try Library.insertBook(
                db,
                metadata: BookMetadata(
                    title: "The Left Hand of Darkness",
                    authors: [Person(name: "Ursula K. Le Guin")],
                    tags: ["Science Fiction", "Fantasy"],
                    series: "Hainish Cycle",
                    seriesIndex: 4
                ),
                format: .epub,
                fileSHA: String(repeating: "a", count: 64),
                fileSize: 1000,
                coverSHA: String(repeating: "1", count: 64),
                manifest: nil,
                addedAt: now,
                hlc: lib.clock.now()
            )
            let b2 = try Library.insertBook(
                db,
                metadata: BookMetadata(
                    title: "The Two Towers",
                    authors: [Person(name: "J. R. R. Tolkien")],
                    tags: ["Fantasy", "Classics"],
                    series: "The Lord of the Rings",
                    seriesIndex: 2
                ),
                format: .epub,
                fileSHA: String(repeating: "b", count: 64),
                fileSize: 2000,
                coverSHA: nil,
                manifest: nil,
                addedAt: oldDate,
                hlc: lib.clock.now()
            )
            let b3 = try Library.insertBook(
                db,
                metadata: BookMetadata(
                    title: "Foundation %_ Special",
                    authors: [Person(name: "Isaac Asimov")],
                    tags: ["Science Fiction"],
                    series: nil,
                    seriesIndex: nil
                ),
                format: .pdf,
                fileSHA: String(repeating: "c", count: 64),
                fileSize: 3000,
                coverSHA: String(repeating: "2", count: 64),
                manifest: nil,
                addedAt: now.addingTimeInterval(-5 * 86_400),
                hlc: lib.clock.now()
            )
            let b4 = try Library.insertBook(
                db,
                metadata: BookMetadata(
                    title: "Dune Messiah",
                    authors: [Person(name: "Frank Herbert")],
                    tags: ["Sci-Fi"],
                    series: "Dune Chronicles",
                    seriesIndex: 2
                ),
                format: .cbz,
                fileSHA: String(repeating: "d", count: 64),
                fileSize: 4000,
                coverSHA: nil,
                manifest: nil,
                addedAt: oldDate,
                hlc: lib.clock.now()
            )
            return (b1, b2, b3, b4)
        }

        // Reading states: b1 unread (explicit progress 0), b2 reading (0.5), b3 finished (1.0), b4 unread (no row)
        try await lib.setReadingState(ids.0, locator: "c0", progress: 0)
        try await lib.setReadingState(ids.1, locator: "c1", progress: 0.5)
        try await lib.setReadingState(ids.2, locator: "c2", progress: 1.0)

        // Reviews: b1 = 5★, b2 = 3★, b3 = 4★ then deleted, b4 = unrated
        try await lib.setReview(bookId: ids.0, rating: 5, note: "Masterpiece")
        try await lib.setReview(bookId: ids.1, rating: 3, note: "Good")
        try await lib.setReview(bookId: ids.2, rating: 4, note: "Temp")
        try await lib.setReview(bookId: ids.2, rating: 0, note: "")

        return (lib, ids)
    }

    @Test func allRuleTypesAndQueryCombinations() async throws {
        let (lib, ids) = try await makeSeededLibrary()

        func fetch(_ def: SmartShelfDefinition, sort: BookQuery.Sort = .title) async throws -> Set<String> {
            let rows = try await lib.books(BookQuery(filter: .smartShelf(def), sort: sort))
            let cnt = try await lib.bookCount(for: def)
            #expect(cnt == rows.count)
            return Set(rows.map(\.id))
        }

        // Status
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.status(.unread)])) == [ids.b1, ids.b4])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.status(.reading)])) == [ids.b2])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.status(.finished)])) == [ids.b3])

        // Tag (case-insensitive) and notTag
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.tag("fantasy")])) == [ids.b1, ids.b2])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.notTag("FANTASY")])) == [ids.b3, ids.b4])

        // Author substring
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.author("le guin")])) == [ids.b1])

        // Series substring / exact and inSeries
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.series("Hainish Cycle")])) == [ids.b1])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.series("chronicles")])) == [ids.b4])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.inSeries(true)])) == [ids.b1, ids.b2, ids.b4])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.inSeries(false)])) == [ids.b3])

        // Format
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.format(.pdf)])) == [ids.b3])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.format(.cbz)])) == [ids.b4])

        // MinRating (ignores deleted review on b3)
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.minRating(4)])) == [ids.b1])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.minRating(3)])) == [ids.b1, ids.b2])

        // HasCover
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.hasCover(true)])) == [ids.b1, ids.b3])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.hasCover(false)])) == [ids.b2, ids.b4])

        // AddedWithinDays
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.addedWithinDays(14)])) == [ids.b1, ids.b3])

        // Match ALL vs ANY
        let allDef = SmartShelfDefinition(match: .all, rules: [.status(.unread), .tag("Fantasy")])
        #expect(try await fetch(allDef) == [ids.b1])

        let anyDef = SmartShelfDefinition(match: .any, rules: [.format(.cbz), .minRating(5)])
        #expect(try await fetch(anyDef) == [ids.b1, ids.b4])

        // Combined minRating + readingState sort (exercises rs.* sort bound path + review join)
        let ratedReadingSort = SmartShelfDefinition(match: .all, rules: [.minRating(3), .status(.reading)])
        #expect(try await fetch(ratedReadingSort, sort: .recentlyRead) == [ids.b2])
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [.minRating(3)]), sort: .progress) == [ids.b1, ids.b2])

        // Empty rules matches nothing
        #expect(try await fetch(SmartShelfDefinition(match: .all, rules: [])).isEmpty)
    }

    @Test func sqlInjectionAndLikeEscapingSafety() async throws {
        let (lib, ids) = try await makeSeededLibrary()

        // SQL injection attempt must be safely bound as parameter and not alter tables.
        let evil = "'; DROP TABLE book; --"
        let injDef = SmartShelfDefinition(match: .any, rules: [
            .author(evil),
            .series(evil),
            .tag(evil),
            .notTag(evil),
        ])
        // notTag(evil) matches all 4 books safely; table `book` remains intact.
        let rows = try await lib.books(BookQuery(filter: .smartShelf(injDef)))
        #expect(rows.count == 4)

        // Wildcard characters `%` and `_` must be escaped so they don't match every row.
        let percentDef = SmartShelfDefinition(match: .all, rules: [.author("%")])
        #expect(try await lib.bookCount(for: percentDef) == 0)

        let underscoreDef = SmartShelfDefinition(match: .all, rules: [.series("_")])
        #expect(try await lib.bookCount(for: underscoreDef) == 0)

        // Add an author containing literal `%` and verify escaping matches ONLY that author.
        try await lib.pool.write { db in
            try Library.setAuthors(db, bookId: ids.b3, [Person(name: "100% Asimov_Test")])
        }
        #expect(try await lib.books(BookQuery(filter: .smartShelf(percentDef))).map(\.id) == [ids.b3])
        #expect(try await lib.books(BookQuery(filter: .smartShelf(SmartShelfDefinition(match: .all, rules: [.author("_")])))).map(\.id) == [ids.b3])
    }

    @Test func crudAndObservation() async throws {
        let dir1 = Fixtures.tempDir()
        let dir2 = Fixtures.tempDir()
        let lib1 = try Library(root: dir1)
        let lib2 = try Library(root: dir2)

        // Empty name throws
        await #expect(throws: SmartShelfError.self) {
            try await lib1.createSmartShelf(named: "   ", definition: SmartShelfDefinition(match: .all, rules: [.status(.unread)]))
        }

        // Create
        let def1 = SmartShelfDefinition(match: .all, rules: [.status(.unread), .tag("Fantasy")])
        let shelfId = try await lib1.createSmartShelf(named: "  Unread Fantasy  ", definition: def1)
        var shelves = try await lib1.smartShelves()
        #expect(shelves.count == 1)
        #expect(shelves[0].id == shelfId)
        #expect(shelves[0].name == "Unread Fantasy")
        #expect(shelves[0].definition == def1)
        #expect(shelves[0].bookCount == 0)

        // Observe emits updates
        let stream = lib1.observeSmartShelves()
        var iter = stream.makeAsyncIterator()
        let firstEmit = try await iter.next()
        #expect(firstEmit?.count == 1)

        // Update
        let def2 = SmartShelfDefinition(match: .any, rules: [.minRating(4), .hasCover(true)])
        try await lib1.updateSmartShelf(id: shelfId, name: "Favorites", definition: def2)
        shelves = try await lib1.smartShelves()
        #expect(shelves[0].name == "Favorites")
        #expect(shelves[0].definition == def2)

    }

    @Test @MainActor func watchFolderAutoImportsDroppedEPUB() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let dropDir = Fixtures.tempDir()
        let suiteName = "SmartShelvesTests.watch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let monitor = WatchFolderMonitor(
            library: lib,
            userDefaults: defaults,
            debounceInterval: .milliseconds(250),
            stabilityInterval: .milliseconds(100)
        )
        defer { monitor.stop() }

        try monitor.setFolder(dropDir)
        #expect(monitor.isActive)
        #expect(monitor.folderURL == dropDir)
        #expect(defaults.data(forKey: WatchFolderMonitor.bookmarkKey) != nil)

        // Wait briefly for initial empty scan to complete
        try await Task.sleep(for: .milliseconds(150))

        // Drop a real EPUB and an unsupported text file
        let epubURL = dropDir.appending(path: "dropped.epub")
        try Fixtures.zip(Fixtures.epub3(), to: epubURL)
        try Data("ignore me".utf8).write(to: dropDir.appending(path: "notes.txt"))

        // Poll up to 4 seconds for DispatchSource + debounce + stability + import to complete
        let deadline = ContinuousClock.now + .seconds(4)
        var importedBooks: [BookSummary] = []
        while ContinuousClock.now < deadline {
            importedBooks = try await lib.books(BookQuery())
            if !importedBooks.isEmpty, monitor.lastScanDate != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }

        #expect(importedBooks.count == 1)
        #expect(importedBooks.first?.title == "The Left Hand of Darkness")
        #expect(monitor.lastImportedCount == 1)
        #expect(monitor.lastError == nil)

        // Verify bookmark restore on a fresh monitor instance
        monitor.stop(clearBookmark: false)
        let restored = WatchFolderMonitor(
            library: lib,
            userDefaults: defaults,
            debounceInterval: .milliseconds(250),
            stabilityInterval: .milliseconds(100)
        )
        defer { restored.stop() }
        restored.restoreSavedFolder()
        #expect(restored.isActive)
        #expect(restored.folderURL?.standardizedFileURL == dropDir.standardizedFileURL)

        restored.stop()
        #expect(!restored.isActive)
        #expect(restored.folderURL == nil)
        #expect(defaults.data(forKey: WatchFolderMonitor.bookmarkKey) == nil)
    }
}
