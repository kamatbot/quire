// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct GardenTests {
    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }()

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private func importBook(_ lib: Library, title: String, author: String, series: String? = nil, seriesIndex: Double? = nil, tags: [String] = []) async throws -> String {
        let url = Fixtures.tempDir().appending(path: "\(UUID().uuidString).epub")
        try Fixtures.zip(Fixtures.epub3(title: title), to: url)
        guard case .imported(let id) = await lib.importFiles([url]).first else {
            throw TestFailure(description: "import failed")
        }
        try await lib.updateMetadata(id, BookMetadata(
            title: title,
            authors: [Person(name: author)],
            tags: tags,
            series: series,
            seriesIndex: seriesIndex
        ))
        return id
    }

    @Test func emptyGardenAndPaletteInference() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T12:00:00Z")
        let empty = try await lib.gardenSnapshot(now: now, calendar: utc)

        #expect(empty.flowerCount == 0)
        #expect(empty.treeCount == 0)
        #expect(empty.cottageCount == 0)
        #expect(empty.sceneCount == 0)
        #expect(empty.landmarkCount == 0)
        #expect(empty.totalActiveDays == 0)
        #expect(empty.palette == .woodland)
        #expect(empty.milestones.isEmpty)
        #expect(empty.accessibleSummary.contains("0 flowers"))

        _ = try await importBook(lib, title: "Dark Clue", author: "Detective Author", tags: ["Mystery", "Noir"])
        let noirGarden = try await lib.gardenSnapshot(now: now, calendar: utc)
        #expect(noirGarden.palette == .noir)
    }

    @Test func milestonesIdempotencyAndPrivacy() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let now = date("2026-12-16T12:00:00Z")
        let vol1 = try await importBook(lib, title: "Secret Nebula Title", author: "Secret Author Name", series: "Nebula Saga", seriesIndex: 1, tags: ["Science Fiction"])
        let vol2 = try await importBook(lib, title: "Hidden Starlight Volume", author: "Secret Author Name", series: "Nebula Saga", seriesIndex: 2, tags: ["Science Fiction"])

        // Short session (< 300s) does not plant a flower.
        try await lib.recordReadingSeconds(200, on: date("2026-12-01T10:00:00Z"), bookId: vol1, calendar: utc)
        let beforeQualifying = try await lib.syncGardenMilestones(now: now, calendar: utc)
        #expect(beforeQualifying.flowerCount == 0)
        #expect(beforeQualifying.totalActiveDays == 1)

        // 7 distinct active days (with timezone travel included) -> 6 more qualifying sessions (>= 300s).
        for day in 2...7 {
            let d = date(String(format: "2026-12-%02dT10:00:00Z", day))
            try await lib.recordReadingSeconds(350, on: d, bookId: vol1, calendar: utc)
        }
        // Second qualifying session on same day+book does NOT duplicate flower.
        try await lib.recordReadingSeconds(400, on: date("2026-12-07T20:00:00Z"), bookId: vol1, calendar: utc)

        // Finish both books in series -> 3 trees each (6 total), 2 cottages, 1 series landmark, 1 7-day scene.
        // Single-volume series must NOT earn a landmark.
        _ = try await importBook(lib, title: "Solo Series Vol", author: "Solo Author", series: "Solo Saga", seriesIndex: 1, tags: [])
        let solo = try await lib.pool.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM book WHERE title = 'Solo Series Vol'")!
        }
        try await lib.setReadingState(solo, locator: "end", progress: 1.0)
        try await lib.setReadingState(vol1, locator: "end", progress: 1.0)
        try await lib.setReadingState(vol2, locator: "end", progress: 1.0)

        let firstSync = try await lib.syncGardenMilestones(now: now, calendar: utc)
        #expect(firstSync.flowerCount == 6)
        #expect(firstSync.treeCount == 9)
        #expect(firstSync.cottageCount == 3)
        #expect(firstSync.sceneCount == 1)
        #expect(firstSync.landmarkCount == 1)
        #expect(firstSync.totalActiveDays == 7)
        #expect(firstSync.palette == .twilight)

        // Repeated sync is strictly idempotent.
        let secondSync = try await lib.syncGardenMilestones(now: date("2026-12-25T12:00:00Z"), calendar: utc)
        #expect(secondSync.milestones.count == firstSync.milestones.count)

        // Re-reading vol1 (resetting progress to 0.1) and missing days NEVER shrink earned garden growth.
        try await lib.setReadingState(vol1, locator: #"{"spineIndex":0,"progression":0.1}"#, progress: 0.1)
        let afterReread = try await lib.gardenSnapshot(now: date("2026-12-30T12:00:00Z"), calendar: utc)
        #expect(afterReread.flowerCount == 6)
        #expect(afterReread.treeCount == 9)
        #expect(afterReread.cottageCount == 3)
        #expect(afterReread.sceneCount == 1)
        #expect(afterReread.landmarkCount == 1)

        // Private share summary must contain ONLY garden counts/scene/palette and ZERO titles, authors, genres, or dates.
        let share = afterReread.privateShareSummary
        #expect(share.contains("6 flowers"))
        #expect(share.contains("9 trees"))
        #expect(share.contains("3 cottages"))
        #expect(share.contains("1 scene"))
        #expect(share.contains("1 landmark"))
        #expect(share.contains("Twilight"))
        #expect(!share.contains("Secret Nebula Title"))
        #expect(!share.contains("Hidden Starlight Volume"))
        #expect(!share.contains("Secret Author Name"))
        #expect(!share.contains("Science Fiction"))
        #expect(!share.contains("Nebula Saga"))
        #expect(!share.contains("2026"))
    }
}
