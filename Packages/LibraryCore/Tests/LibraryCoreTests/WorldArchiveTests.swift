// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import ZIPFoundation
import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct WorldArchiveTests {
    private func makeLibraryWithBook(title: String = "The Way of Kings") async throws -> (Library, String) {
        let lib = try Library(root: Fixtures.tempDir())
        let url = Fixtures.tempDir().appending(path: "\(UUID().uuidString).epub")
        try Fixtures.zip(Fixtures.epub3(title: title), to: url)
        guard case .imported(let bookId) = await lib.importFiles([url]).first else {
            throw TestFailure(description: "Failed to import test EPUB")
        }
        return (lib, bookId)
    }

    @Test func v14MigrationPreservesSyncCursor() throws {
        let queue = try DatabaseQueue()
        try Library.migrator.migrate(queue, upTo: "v13-return-visits")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('syncCursor', 'cursor-42')")
        }
        try Library.migrator.migrate(queue)
        try queue.read { db throws in
            let cursor = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'syncCursor'")
            let hasWorldAsset = try db.tableExists("worldAsset")
            let hasWorldRelationship = try db.tableExists("worldRelationship")
            let hasWorldEvent = try db.tableExists("worldEvent")
            let hasComicPref = try db.tableExists("comicPreference")
            #expect(cursor == "cursor-42")
            #expect(hasWorldAsset)
            #expect(hasWorldRelationship)
            #expect(hasWorldEvent)
            #expect(hasComicPref)
        }
    }

    @Test func laterSpoilerAssetDoesNotOverwriteEarlierSpoilerSafePortrait() async throws {
        let (lib, bookId) = try await makeLibraryWithBook()
        let earlyImage = Fixtures.png(width: 200, height: 200, seed: 1)
        let laterImage = Fixtures.png(width: 200, height: 200, seed: 2)

        let v1 = try await lib.saveWorldAsset(
            id: "kaladin-early",
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "kaladin",
            kind: .portrait,
            title: "Kaladin (Bridge Four)",
            sourceLocatorJSON: #"{"spineIndex":0,"progression":0.1}"#,
            spoilerThreshold: 0.10,
            chapterIndex: 2,
            imageData: earlyImage,
            caption: "Spearman in Bridge Four."
        )
        let v2 = try await lib.saveWorldAsset(
            id: "kaladin-late",
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "kaladin",
            kind: .portrait,
            title: "Kaladin (Radiant)",
            sourceLocatorJSON: #"{"spineIndex":1,"progression":0.75}"#,
            spoilerThreshold: 0.75,
            chapterIndex: 42,
            imageData: laterImage,
            caption: "Windrunner glowing with Stormlight."
        )

        #expect(v1.generationVersion == 1)
        #expect(v2.generationVersion == 2)
        #expect(v1.imagePath == "Worlds/\(bookId)/kaladin-early.png")
        #expect(v2.imagePath == "Worlds/\(bookId)/kaladin-late.png")
        #expect(FileManager.default.fileExists(atPath: lib.worldAssetURL(for: v1).path))
        #expect(FileManager.default.fileExists(atPath: lib.worldAssetURL(for: v2).path))

        // At 30% progress, only the early portrait is visible.
        try await lib.setReadingState(bookId, locator: #"{"spineIndex":0,"progression":0.3}"#, progress: 0.30)
        let earlySnapshot = try await lib.worldCollectionSnapshot(bookId: bookId)
        #expect(earlySnapshot.effectiveThreshold == 0.30)
        #expect(earlySnapshot.assets.map(\.id) == ["kaladin-early"])
        #expect(earlySnapshot.appearanceHistory.map(\.id) == ["kaladin-early"])

        // At 80% progress, both versions exist in appearanceHistory and the active asset picks highest generationVersion <= 0.80.
        try await lib.setReadingState(bookId, locator: #"{"spineIndex":1,"progression":0.8}"#, progress: 0.80)
        let lateSnapshot = try await lib.worldCollectionSnapshot(bookId: bookId)
        #expect(lateSnapshot.assets.map(\.id) == ["kaladin-late"])
        #expect(lateSnapshot.appearanceHistory.map(\.id) == ["kaladin-early", "kaladin-late"])
    }

    @Test func stricterLimitAndFinishedEditionThresholdGating() async throws {
        let (lib, bookId) = try await makeLibraryWithBook()
        _ = try await lib.saveWorldAsset(
            id: "map-1",
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "roshar",
            kind: .map,
            title: "Shattered Plains",
            spoilerThreshold: 0.20,
            chapterIndex: 3,
            imageData: Fixtures.png(seed: 3)
        )
        _ = try await lib.saveWorldAsset(
            id: "scene-end",
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "battle-narak",
            kind: .scene,
            title: "Battle of Narak",
            spoilerThreshold: 0.90,
            chapterIndex: 80,
            imageData: Fixtures.png(seed: 4)
        )

        // Unfinished book at 50%: finished edition flag MUST NOT unlock 90% spoilers.
        try await lib.setReadingState(bookId, locator: #"{"spineIndex":0,"progression":0.5}"#, progress: 0.50)
        let unfinishedWithFlag = try await lib.worldCollectionSnapshot(
            bookId: bookId,
            stricterLimit: nil,
            includeFinishedEdition: true
        )
        #expect(!unfinishedWithFlag.isFinished)
        #expect(unfinishedWithFlag.effectiveThreshold == 0.50)
        #expect(unfinishedWithFlag.assets.map(\.id) == ["map-1"])

        // Stricter limit clamps below current reading progress.
        let clampedSnapshot = try await lib.worldCollectionSnapshot(bookId: bookId, stricterLimit: 0.15)
        #expect(clampedSnapshot.effectiveThreshold == 0.15)
        #expect(clampedSnapshot.assets.isEmpty)

        // Finished book (progress == 1.0), then re-reading at 0.25 (finishedAt remains set).
        try await lib.setReadingState(bookId, locator: #"{"spineIndex":1,"progression":1.0}"#, progress: 1.0)
        try await lib.setReadingState(bookId, locator: #"{"spineIndex":0,"progression":0.25}"#, progress: 0.25)

        let rereadClamped = try await lib.worldCollectionSnapshot(bookId: bookId, includeFinishedEdition: false)
        #expect(rereadClamped.isFinished)
        #expect(rereadClamped.readingProgress == 0.25)
        #expect(rereadClamped.effectiveThreshold == 0.25)
        #expect(rereadClamped.assets.map(\.id) == ["map-1"])

        let finishedEdition = try await lib.worldCollectionSnapshot(bookId: bookId, includeFinishedEdition: true)
        #expect(finishedEdition.isFinished)
        #expect(finishedEdition.effectiveThreshold == 1.0)
        #expect(finishedEdition.assets.map(\.id) == ["map-1", "scene-end"])

        // Finished edition still respects stricterLimit when sharing.
        let finishedWithLimit = try await lib.worldCollectionSnapshot(
            bookId: bookId,
            stricterLimit: 0.60,
            includeFinishedEdition: true
        )
        #expect(finishedWithLimit.effectiveThreshold == 0.60)
        #expect(finishedWithLimit.assets.map(\.id) == ["map-1"])
    }

    @Test func relationshipsTimelineAndPrivacyIsolation() async throws {
        let (lib, bookId) = try await makeLibraryWithBook()
        try await lib.setReadingState(bookId, locator: #"{"spineIndex":0,"progression":0.45}"#, progress: 0.45)

        try await lib.upsertWorldRelationships(bookId: bookId, relationships: [
            WorldRelationshipEdge(
                id: "rel-1",
                bookId: bookId,
                fromKey: "kaladin",
                fromName: "Kaladin",
                toKey: "syl",
                toName: "Syl",
                relation: "companion",
                spoilerThreshold: 0.15,
                chapterIndex: 1
            ),
            WorldRelationshipEdge(
                id: "rel-2",
                bookId: bookId,
                fromKey: "kaladin",
                fromName: "Kaladin",
                toKey: "moash",
                toName: "Moash",
                relation: "betrayed by",
                spoilerThreshold: 0.85,
                chapterIndex: 60
            ),
        ])

        try await lib.upsertWorldEvents(bookId: bookId, events: [
            WorldTimelineEvent(
                id: "ev-1",
                bookId: bookId,
                title: "Bridge Run",
                summary: "Survived the first chasm run.",
                placeName: "Shattered Plains",
                characterNames: ["Kaladin", "Rock"],
                spoilerThreshold: 0.20,
                chapterIndex: 4,
                sequenceOrder: 1
            ),
            WorldTimelineEvent(
                id: "ev-2",
                bookId: bookId,
                title: "Secret Oath",
                summary: "Later-book spoiler event.",
                placeName: "Urithiru",
                characterNames: ["Kaladin"],
                spoilerThreshold: 0.90,
                chapterIndex: 75,
                sequenceOrder: 2
            ),
        ])

        // Insert private note, review, and buddy member progress to ensure zero leakage.
        try await lib.setReview(bookId: bookId, rating: 5, note: "PRIVATE_PERSONAL_REVIEW_SECRET")
        try await lib.pool.write { db in
            try db.execute(sql: """
                INSERT INTO annotation (id, bookId, type, locator, text, note, createdAt, hlc)
                VALUES ('ann-1', ?, 'note', '{}', 'Quoted', 'PRIVATE_ANNOTATION_NOTE', 100, 'h1');
                INSERT INTO buddyClub (bookId, clubId, workKey, title, author, inviteCode, createdAt)
                VALUES (?, 'club-1', 'wk-1', 'T', 'A', 'INV', 100);
                INSERT INTO buddyMember (clubId, userId, displayName, progress, chapterLabel, updatedAt)
                VALUES ('club-1', 'friend-1', 'FRIEND_PROGRESS_SECRET', 0.99, 'Ch 99', 100);
                """, arguments: [bookId, bookId])
        }

        let snap = try await lib.worldCollectionSnapshot(bookId: bookId)
        #expect(snap.relationships.map(\.id) == ["rel-1"])
        #expect(snap.events.map(\.id) == ["ev-1"])
        #expect(snap.events.first?.characterNames == ["Kaladin", "Rock"])
    }

    @Test func exportClearedCollectionExcludesUnclearedArchivedSpoilersAndEbooks() async throws {
        let (lib, bookId) = try await makeLibraryWithBook(title: "Mistborn")
        try await lib.setReadingState(bookId, locator: #"{"spineIndex":0,"progression":0.50}"#, progress: 0.50)

        let cleared = try await lib.saveWorldAsset(
            id: "vin-cleared",
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "vin",
            kind: .portrait,
            title: "Vin",
            spoilerThreshold: 0.20,
            chapterIndex: 2,
            imageData: Fixtures.png(seed: 10),
            caption: "Initial mistcloak sketch.",
            clearedForExport: true
        )
        let uncleared = try await lib.saveWorldAsset(
            id: "kelsier-uncleared",
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "kelsier",
            kind: .portrait,
            title: "KelsierSecret",
            spoilerThreshold: 0.25,
            chapterIndex: 3,
            imageData: Fixtures.png(seed: 11),
            caption: "Not cleared",
            clearedForExport: false
        )
        let archived = try await lib.saveWorldAsset(
            id: "luthadel-archived",
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "luthadel",
            kind: .place,
            title: "LuthadelArchived",
            spoilerThreshold: 0.10,
            chapterIndex: 1,
            imageData: Fixtures.png(seed: 12),
            clearedForExport: true
        )
        let laterSpoiler = try await lib.saveWorldAsset(
            id: "well-spoiler",
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "well",
            kind: .scene,
            title: "WellSpoiler",
            spoilerThreshold: 0.90,
            chapterIndex: 40,
            imageData: Fixtures.png(seed: 13),
            clearedForExport: true
        )

        // Update caption, toggle cleared, and archive one asset.
        try await lib.updateWorldAssetCaption(assetId: cleared.id, caption: "Cleared mistcloak portrait.")
        try await lib.setWorldAssetCleared(assetId: uncleared.id, clearedForExport: false)
        try await lib.deleteWorldAsset(assetId: archived.id, archiveOnly: true)

        // Private annotation that must never appear in exported HTML/JSON.
        try await lib.pool.write { db in
            try db.execute(sql: """
                INSERT INTO annotation (id, bookId, type, locator, text, note, createdAt, hlc)
                VALUES ('ann-secret', ?, 'note', '{}', 'Quote', 'DO_NOT_EXPORT_NOTE', 100, 'h1')
                """, arguments: [bookId])
        }

        let exportDir = Fixtures.tempDir().appending(path: "ClearedExport")
        let result = try await lib.exportClearedWorldCollection(
            bookId: bookId,
            toDirectory: exportDir,
            stricterLimit: 0.40,
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )

        #expect(result.exportedAssetCount == 1)
        #expect(result.manifest.assets.map(\.id) == [cleared.id])
        #expect(result.manifest.assets.first?.caption == "Cleared mistcloak portrait.")
        #expect(FileManager.default.fileExists(atPath: result.indexHTMLURL.path))
        #expect(FileManager.default.fileExists(atPath: result.manifestURL.path))

        let zip = try Archive(url: result.archiveURL, accessMode: .read)
        #expect(Set(zip.map(\.path)) == ["index.html", "manifest.json", "assets/vin-cleared.png"])
        await #expect(throws: WorldArchiveError.self) {
            _ = try await lib.exportClearedWorldCollection(bookId: bookId, toDirectory: exportDir)
        }
        let exportedAssetFiles = try FileManager.default.contentsOfDirectory(atPath: result.assetsDirectoryURL.path)
        #expect(exportedAssetFiles == ["vin-cleared.png"])

        let allExportPaths = FileManager.default.enumerator(at: exportDir, includingPropertiesForKeys: nil)?
            .compactMap { ($0 as? URL)?.lastPathComponent } ?? []
        #expect(allExportPaths.allSatisfy { name in
            !["epub", "cbz", "pdf", "mobi", "azw3"].contains((name as NSString).pathExtension.lowercased())
        })

        let html = try String(contentsOf: result.indexHTMLURL, encoding: .utf8)
        let manifestText = try String(contentsOf: result.manifestURL, encoding: .utf8)
        for text in [html, manifestText] {
            #expect(text.contains("Cleared mistcloak portrait."))
            #expect(!text.contains(uncleared.title))
            #expect(!text.contains(archived.title))
            #expect(!text.contains(laterSpoiler.title))
            #expect(!text.contains("DO_NOT_EXPORT_NOTE"))
        }

        let original = try Data(contentsOf: lib.worldAssetURL(for: cleared))
        await #expect(throws: (any Error).self) {
            _ = try await lib.saveWorldAsset(
                id: cleared.id, bookId: bookId, editionHash: "ed", entryKey: cleared.entryKey,
                kind: cleared.kind, title: "Duplicate", spoilerThreshold: 0.25, imageData: Fixtures.png(seed: 42)
            )
        }
        #expect(try Data(contentsOf: lib.worldAssetURL(for: cleared)) == original)

        // Hard delete removes both the DB row and local image file; uncleared remains visible in local snapshot only.
        try await lib.deleteWorldAsset(assetId: cleared.id, archiveOnly: false)
        #expect(!FileManager.default.fileExists(atPath: lib.worldAssetURL(for: cleared).path))
        let afterDelete = try await lib.worldCollectionSnapshot(bookId: bookId)
        #expect(afterDelete.assets.map(\.id) == [uncleared.id])
    }
}
