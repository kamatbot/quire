// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import ZIPFoundation

public enum WorldAssetKind: String, Sendable, Codable, Hashable, CaseIterable {
    case portrait
    case place
    case scene
    case map
}

public enum WorldArchiveError: Error, Equatable, Sendable {
    case bookNotFound(String)
    case assetNotFound(String)
    case invalidIdentifier(String)
    case emptyImageData
    case unsupportedImageFormat(String)
    case missingAssetFile(String)
    case exportValidationFailed(String)
}

public struct WorldVisualAsset: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var bookId: String
    public var editionHash: String
    public var entryKey: String
    public var kind: WorldAssetKind
    public var title: String
    public var sourceLocatorJSON: String
    public var spoilerThreshold: Double
    public var chapterIndex: Int
    public var generationVersion: Int
    public var imagePath: String
    public var caption: String?
    public var clearedForExport: Bool
    public var isArchived: Bool
    public var createdAt: Double
    public var updatedAt: Double

    public init(
        id: String,
        bookId: String,
        editionHash: String,
        entryKey: String,
        kind: WorldAssetKind,
        title: String,
        sourceLocatorJSON: String,
        spoilerThreshold: Double,
        chapterIndex: Int = 0,
        generationVersion: Int = 1,
        imagePath: String,
        caption: String? = nil,
        clearedForExport: Bool = false,
        isArchived: Bool = false,
        createdAt: Double,
        updatedAt: Double
    ) {
        self.id = id
        self.bookId = bookId
        self.editionHash = editionHash
        self.entryKey = entryKey
        self.kind = kind
        self.title = title
        self.sourceLocatorJSON = sourceLocatorJSON
        self.spoilerThreshold = spoilerThreshold
        self.chapterIndex = chapterIndex
        self.generationVersion = generationVersion
        self.imagePath = imagePath
        self.caption = caption
        self.clearedForExport = clearedForExport
        self.isArchived = isArchived
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        guard let kindValue = WorldAssetKind(rawValue: row["kind"]) else {
            throw DatabaseError(message: "unknown worldAsset kind")
        }
        id = row["id"]
        bookId = row["bookId"]
        editionHash = row["editionHash"]
        entryKey = row["entryKey"]
        kind = kindValue
        title = row["title"]
        sourceLocatorJSON = row["sourceLocatorJSON"]
        spoilerThreshold = row["spoilerThreshold"]
        chapterIndex = row["chapterIndex"]
        generationVersion = row["generationVersion"]
        imagePath = row["imagePath"]
        caption = row["caption"]
        clearedForExport = (row["clearedForExport"] as Int) != 0
        isArchived = (row["isArchived"] as Int) != 0
        createdAt = row["createdAt"]
        updatedAt = row["updatedAt"]
    }
}

public struct WorldRelationshipEdge: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var bookId: String
    public var fromKey: String
    public var fromName: String
    public var toKey: String
    public var toName: String
    public var relation: String
    public var spoilerThreshold: Double
    public var chapterIndex: Int
    public var createdAt: Double

    public init(
        id: String = UUID().uuidString,
        bookId: String,
        fromKey: String,
        fromName: String,
        toKey: String,
        toName: String,
        relation: String,
        spoilerThreshold: Double,
        chapterIndex: Int = 0,
        createdAt: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.bookId = bookId
        self.fromKey = fromKey
        self.fromName = fromName
        self.toKey = toKey
        self.toName = toName
        self.relation = relation
        self.spoilerThreshold = spoilerThreshold
        self.chapterIndex = chapterIndex
        self.createdAt = createdAt
    }

    init(row: Row) {
        id = row["id"]
        bookId = row["bookId"]
        fromKey = row["fromKey"]
        fromName = row["fromName"]
        toKey = row["toKey"]
        toName = row["toName"]
        relation = row["relation"]
        spoilerThreshold = row["spoilerThreshold"]
        chapterIndex = row["chapterIndex"]
        createdAt = row["createdAt"]
    }
}

public struct WorldTimelineEvent: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var bookId: String
    public var title: String
    public var summary: String
    public var placeName: String?
    public var characterNames: [String]
    public var sourceLocatorJSON: String
    public var spoilerThreshold: Double
    public var chapterIndex: Int
    public var sequenceOrder: Int
    public var createdAt: Double

    public init(
        id: String = UUID().uuidString,
        bookId: String,
        title: String,
        summary: String,
        placeName: String? = nil,
        characterNames: [String] = [],
        sourceLocatorJSON: String = "{}",
        spoilerThreshold: Double,
        chapterIndex: Int = 0,
        sequenceOrder: Int = 0,
        createdAt: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.bookId = bookId
        self.title = title
        self.summary = summary
        self.placeName = placeName
        self.characterNames = characterNames
        self.sourceLocatorJSON = sourceLocatorJSON
        self.spoilerThreshold = spoilerThreshold
        self.chapterIndex = chapterIndex
        self.sequenceOrder = sequenceOrder
        self.createdAt = createdAt
    }

    init(row: Row) {
        id = row["id"]
        bookId = row["bookId"]
        title = row["title"]
        summary = row["summary"]
        placeName = row["placeName"]
        let rawJSON: String = row["characterNamesJSON"]
        characterNames = (try? JSONDecoder().decode([String].self, from: Data(rawJSON.utf8))) ?? []
        sourceLocatorJSON = row["sourceLocatorJSON"]
        spoilerThreshold = row["spoilerThreshold"]
        chapterIndex = row["chapterIndex"]
        sequenceOrder = row["sequenceOrder"]
        createdAt = row["createdAt"]
    }
}

public struct WorldCollectionSnapshot: Sendable, Codable, Hashable {
    public var bookId: String
    public var bookTitle: String
    public var readingProgress: Double
    public var isFinished: Bool
    public var effectiveThreshold: Double
    public var includeFinishedEdition: Bool
    public var stricterLimit: Double?
    public var assets: [WorldVisualAsset]
    public var appearanceHistory: [WorldVisualAsset]
    public var relationships: [WorldRelationshipEdge]
    public var events: [WorldTimelineEvent]

    public init(
        bookId: String,
        bookTitle: String,
        readingProgress: Double,
        isFinished: Bool,
        effectiveThreshold: Double,
        includeFinishedEdition: Bool,
        stricterLimit: Double?,
        assets: [WorldVisualAsset],
        appearanceHistory: [WorldVisualAsset],
        relationships: [WorldRelationshipEdge],
        events: [WorldTimelineEvent]
    ) {
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.readingProgress = readingProgress
        self.isFinished = isFinished
        self.effectiveThreshold = effectiveThreshold
        self.includeFinishedEdition = includeFinishedEdition
        self.stricterLimit = stricterLimit
        self.assets = assets
        self.appearanceHistory = appearanceHistory
        self.relationships = relationships
        self.events = events
    }
}

public struct ClearedCollectionManifest: Sendable, Codable, Hashable {
    public struct Asset: Sendable, Codable, Hashable, Identifiable {
        public var id: String
        public var kind: WorldAssetKind
        public var entryKey: String
        public var title: String
        public var caption: String?
        public var chapterIndex: Int
        public var spoilerThreshold: Double
        public var generationVersion: Int
        public var relativePath: String

        public init(
            id: String,
            kind: WorldAssetKind,
            entryKey: String,
            title: String,
            caption: String?,
            chapterIndex: Int,
            spoilerThreshold: Double,
            generationVersion: Int,
            relativePath: String
        ) {
            self.id = id
            self.kind = kind
            self.entryKey = entryKey
            self.title = title
            self.caption = caption
            self.chapterIndex = chapterIndex
            self.spoilerThreshold = spoilerThreshold
            self.generationVersion = generationVersion
            self.relativePath = relativePath
        }
    }

    public var schemaVersion: Int
    public var bookId: String
    public var bookTitle: String
    public var exportedAt: Date
    public var effectiveThreshold: Double
    public var assets: [Asset]
    public var relationships: [WorldRelationshipEdge]
    public var events: [WorldTimelineEvent]

    public init(
        schemaVersion: Int = 1,
        bookId: String,
        bookTitle: String,
        exportedAt: Date,
        effectiveThreshold: Double,
        assets: [Asset],
        relationships: [WorldRelationshipEdge],
        events: [WorldTimelineEvent]
    ) {
        self.schemaVersion = schemaVersion
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.exportedAt = exportedAt
        self.effectiveThreshold = effectiveThreshold
        self.assets = assets
        self.relationships = relationships
        self.events = events
    }
}

public struct ClearedCollectionExportResult: Sendable, Codable, Hashable {
    public var directoryURL: URL
    public var archiveURL: URL { directoryURL.appending(path: "Quire-World.zip") }
    public var indexHTMLURL: URL
    public var manifestURL: URL
    public var assetsDirectoryURL: URL
    public var manifest: ClearedCollectionManifest
    public var exportedAssetCount: Int

    public init(
        directoryURL: URL,
        indexHTMLURL: URL,
        manifestURL: URL,
        assetsDirectoryURL: URL,
        manifest: ClearedCollectionManifest,
        exportedAssetCount: Int
    ) {
        self.directoryURL = directoryURL
        self.indexHTMLURL = indexHTMLURL
        self.manifestURL = manifestURL
        self.assetsDirectoryURL = assetsDirectoryURL
        self.manifest = manifest
        self.exportedAssetCount = exportedAssetCount
    }
}

extension Library {
    private static let allowedWorldImageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "gif"]
    private static let forbiddenEbookExtensions: Set<String> = ["epub", "cbz", "pdf", "mobi", "azw3"]

    /// Resolves a stored `WorldVisualAsset.imagePath` relative to the library root.
    public func worldAssetURL(for asset: WorldVisualAsset) -> URL {
        worldAssetURL(imagePath: asset.imagePath)
    }

    /// Resolves a relative `Worlds/<bookId>/<id>.<ext>` path against `library.root`.
    public func worldAssetURL(imagePath: String) -> URL {
        root.appending(path: imagePath)
    }

    /// Saves a newly generated world visual asset without overwriting or removing earlier spoiler-safe versions.
    @discardableResult
    public func saveWorldAsset(
        id: String = UUID().uuidString,
        bookId: String,
        editionHash: String,
        entryKey: String,
        kind: WorldAssetKind,
        title: String,
        sourceLocatorJSON: String = "{}",
        spoilerThreshold: Double,
        chapterIndex: Int = 0,
        imageData: Data,
        fileExtension: String = "png",
        caption: String? = nil,
        clearedForExport: Bool = false,
        now: Date = Date()
    ) async throws -> WorldVisualAsset {
        try Self.validatePathComponent(bookId)
        try Self.validatePathComponent(id)
        guard !imageData.isEmpty else { throw WorldArchiveError.emptyImageData }

        let ext = try Self.normalizedImageExtension(fileExtension)
        let clampedThreshold = Self.clamp01(spoilerThreshold)
        let normalizedChapter = max(0, chapterIndex)
        let trimmedCaption = Self.normalizedOptionalText(caption)
        let relativePath = "Worlds/\(bookId)/\(id).\(ext)"
        let fileURL = root.appending(path: relativePath)

        let bookExists = try await pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM book WHERE id = ? AND deleted = 0)", arguments: [bookId]) ?? false
        }
        guard bookExists else { throw WorldArchiveError.bookNotFound(bookId) }

        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // IDs may be retried. Never overwrite an existing version before the INSERT succeeds.
        try imageData.write(to: fileURL, options: .withoutOverwriting)

        let timestamp = now.timeIntervalSince1970
        do {
            return try await pool.write { db in
                let nextVersion = (try Int.fetchOne(
                    db,
                    sql: """
                        SELECT COALESCE(MAX(generationVersion), 0) + 1
                        FROM worldAsset
                        WHERE bookId = ? AND kind = ? AND entryKey = ?
                        """,
                    arguments: [bookId, kind.rawValue, entryKey]
                )) ?? 1

                try db.execute(
                    sql: """
                        INSERT INTO worldAsset (
                            id, bookId, editionHash, entryKey, kind, title, sourceLocatorJSON,
                            spoilerThreshold, chapterIndex, generationVersion, imagePath, caption,
                            clearedForExport, isArchived, createdAt, updatedAt
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                        """,
                    arguments: [
                        id, bookId, editionHash, entryKey, kind.rawValue, title, sourceLocatorJSON,
                        clampedThreshold, normalizedChapter, nextVersion, relativePath, trimmedCaption,
                        clearedForExport ? 1 : 0, timestamp, timestamp
                    ]
                )

                return WorldVisualAsset(
                    id: id,
                    bookId: bookId,
                    editionHash: editionHash,
                    entryKey: entryKey,
                    kind: kind,
                    title: title,
                    sourceLocatorJSON: sourceLocatorJSON,
                    spoilerThreshold: clampedThreshold,
                    chapterIndex: normalizedChapter,
                    generationVersion: nextVersion,
                    imagePath: relativePath,
                    caption: trimmedCaption,
                    clearedForExport: clearedForExport,
                    isArchived: false,
                    createdAt: timestamp,
                    updatedAt: timestamp
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
    }

    public func updateWorldAssetCaption(assetId: String, caption: String?, now: Date = Date()) async throws {
        let normalized = Self.normalizedOptionalText(caption)
        let timestamp = now.timeIntervalSince1970
        let updated = try await pool.write { db -> Int in
            try db.execute(
                sql: "UPDATE worldAsset SET caption = ?, updatedAt = ? WHERE id = ?",
                arguments: [normalized, timestamp, assetId]
            )
            return db.changesCount
        }
        guard updated > 0 else { throw WorldArchiveError.assetNotFound(assetId) }
    }

    public func setWorldAssetCleared(assetId: String, clearedForExport: Bool, now: Date = Date()) async throws {
        let timestamp = now.timeIntervalSince1970
        let updated = try await pool.write { db -> Int in
            try db.execute(
                sql: "UPDATE worldAsset SET clearedForExport = ?, updatedAt = ? WHERE id = ?",
                arguments: [clearedForExport ? 1 : 0, timestamp, assetId]
            )
            return db.changesCount
        }
        guard updated > 0 else { throw WorldArchiveError.assetNotFound(assetId) }
    }

    public func deleteWorldAsset(assetId: String, archiveOnly: Bool = false, now: Date = Date()) async throws {
        let timestamp = now.timeIntervalSince1970
        let removedPath: String? = try await pool.write { db in
            if archiveOnly {
                try db.execute(
                    sql: "UPDATE worldAsset SET isArchived = 1, updatedAt = ? WHERE id = ?",
                    arguments: [timestamp, assetId]
                )
                guard db.changesCount > 0 else { throw WorldArchiveError.assetNotFound(assetId) }
                return nil
            }
            guard let path = try String.fetchOne(db, sql: "SELECT imagePath FROM worldAsset WHERE id = ?", arguments: [assetId]) else {
                throw WorldArchiveError.assetNotFound(assetId)
            }
            try db.execute(sql: "DELETE FROM worldAsset WHERE id = ?", arguments: [assetId])
            let stillReferenced = (try Int.fetchOne(db, sql: "SELECT count(*) FROM worldAsset WHERE imagePath = ?", arguments: [path])) ?? 0
            return stillReferenced == 0 ? path : nil
        }

        if let removedPath {
            let fileURL = worldAssetURL(imagePath: removedPath)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    public func upsertWorldRelationships(
        bookId: String,
        relationships: [WorldRelationshipEdge],
        now: Date = Date()
    ) async throws {
        guard !relationships.isEmpty else { return }
        let defaultTimestamp = now.timeIntervalSince1970
        try await pool.write { db in
            let bookExists = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM book WHERE id = ? AND deleted = 0)", arguments: [bookId]) ?? false
            guard bookExists else { throw WorldArchiveError.bookNotFound(bookId) }

            for edge in relationships {
                try db.execute(
                    sql: """
                        INSERT INTO worldRelationship (
                            id, bookId, fromKey, fromName, toKey, toName, relation,
                            spoilerThreshold, chapterIndex, createdAt
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET
                            bookId = excluded.bookId,
                            fromKey = excluded.fromKey,
                            fromName = excluded.fromName,
                            toKey = excluded.toKey,
                            toName = excluded.toName,
                            relation = excluded.relation,
                            spoilerThreshold = excluded.spoilerThreshold,
                            chapterIndex = excluded.chapterIndex
                        """,
                    arguments: [
                        edge.id, bookId, edge.fromKey, edge.fromName, edge.toKey, edge.toName,
                        edge.relation, Self.clamp01(edge.spoilerThreshold), max(0, edge.chapterIndex),
                        edge.createdAt > 0 ? edge.createdAt : defaultTimestamp
                    ]
                )
            }
        }
    }

    public func upsertWorldEvents(
        bookId: String,
        events: [WorldTimelineEvent],
        now: Date = Date()
    ) async throws {
        guard !events.isEmpty else { return }
        let defaultTimestamp = now.timeIntervalSince1970
        let encoder = JSONEncoder()
        try await pool.write { db in
            let bookExists = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM book WHERE id = ? AND deleted = 0)", arguments: [bookId]) ?? false
            guard bookExists else { throw WorldArchiveError.bookNotFound(bookId) }

            for event in events {
                let namesJSON = String(decoding: try encoder.encode(event.characterNames), as: UTF8.self)
                try db.execute(
                    sql: """
                        INSERT INTO worldEvent (
                            id, bookId, title, summary, placeName, characterNamesJSON,
                            sourceLocatorJSON, spoilerThreshold, chapterIndex, sequenceOrder, createdAt
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET
                            bookId = excluded.bookId,
                            title = excluded.title,
                            summary = excluded.summary,
                            placeName = excluded.placeName,
                            characterNamesJSON = excluded.characterNamesJSON,
                            sourceLocatorJSON = excluded.sourceLocatorJSON,
                            spoilerThreshold = excluded.spoilerThreshold,
                            chapterIndex = excluded.chapterIndex,
                            sequenceOrder = excluded.sequenceOrder
                        """,
                    arguments: [
                        event.id, bookId, event.title, event.summary, Self.normalizedOptionalText(event.placeName),
                        namesJSON, event.sourceLocatorJSON, Self.clamp01(event.spoilerThreshold),
                        max(0, event.chapterIndex), event.sequenceOrder,
                        event.createdAt > 0 ? event.createdAt : defaultTimestamp
                    ]
                )
            }
        }
    }

    /// Observe the art itself, not the persisted reading position (which trails live page turns).
    /// A redraw or deletion must update the open page even if the reader never navigates away.
    public func observeCastPortraits(bookId: String, editionHash: String) -> AsyncValueObservation<[WorldVisualAsset]> {
        observe { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM worldAsset
                WHERE bookId = ? AND editionHash = ? AND kind = 'portrait' AND isArchived = 0
                ORDER BY generationVersion DESC, updatedAt DESC, id DESC
                """, arguments: [bookId, editionHash]).map(WorldVisualAsset.init(row:))
        }
    }

    /// Reads the spoiler-gated world snapshot for a single book.
    /// Never inspects friend progress (the shared-reading tables) or private personal notes (`annotation`/`review`).
    public func worldCollectionSnapshot(
        bookId: String,
        stricterLimit: Double? = nil,
        includeFinishedEdition: Bool = false
    ) async throws -> WorldCollectionSnapshot {
        try await pool.read { db in
            let (bookTitle, readingProgress, isFinished, effectiveThreshold) = try Self.loadBookThreshold(
                db,
                bookId: bookId,
                stricterLimit: stricterLimit,
                includeFinishedEdition: includeFinishedEdition
            )

            let visibleAssets = try Row.fetchAll(
                db,
                sql: """
                    SELECT *
                    FROM worldAsset
                    WHERE bookId = ? AND isArchived = 0 AND spoilerThreshold <= ?
                    ORDER BY chapterIndex ASC, spoilerThreshold ASC, generationVersion ASC, createdAt ASC, id ASC
                    """,
                arguments: [bookId, effectiveThreshold + 1e-9]
            ).map(WorldVisualAsset.init(row:))

            let activeAssets = Self.pickLatestGenerationPerEntry(from: visibleAssets)
            let relationships = try Self.fetchRelationships(db, bookId: bookId, maxThreshold: effectiveThreshold)
            let events = try Self.fetchEvents(db, bookId: bookId, maxThreshold: effectiveThreshold)

            return WorldCollectionSnapshot(
                bookId: bookId,
                bookTitle: bookTitle,
                readingProgress: readingProgress,
                isFinished: isFinished,
                effectiveThreshold: effectiveThreshold,
                includeFinishedEdition: includeFinishedEdition,
                stricterLimit: stricterLimit.map(Self.clamp01),
                assets: activeAssets,
                appearanceHistory: visibleAssets,
                relationships: relationships,
                events: events
            )
        }
    }

    /// Exports a self-contained static collection (`index.html`, `manifest.json`, `assets/*`) containing ONLY
    /// cleared, non-archived art within the effective spoiler cap. Never bundles ebook files or private notes.
    public func exportClearedWorldCollection(
        bookId: String,
        toDirectory destination: URL,
        stricterLimit: Double? = nil,
        includeFinishedEdition: Bool = false,
        now: Date = Date()
    ) async throws -> ClearedCollectionExportResult {
        let (bookTitle, effectiveThreshold, clearedAssets, relationships, events) = try await pool.read { db -> (String, Double, [WorldVisualAsset], [WorldRelationshipEdge], [WorldTimelineEvent]) in
            let (title, _, _, threshold) = try Self.loadBookThreshold(
                db,
                bookId: bookId,
                stricterLimit: stricterLimit,
                includeFinishedEdition: includeFinishedEdition
            )
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT *
                    FROM worldAsset
                    WHERE bookId = ?
                      AND isArchived = 0
                      AND spoilerThreshold <= ?
                    ORDER BY chapterIndex ASC, spoilerThreshold ASC, generationVersion ASC, createdAt ASC, id ASC
                    """,
                arguments: [bookId, threshold + 1e-9]
            ).map(WorldVisualAsset.init(row:))

            // Match the reviewed gallery. A new private generation must not silently
            // reintroduce an older approved portrait that is absent from the preview.
            let activeCleared = Self.pickLatestGenerationPerEntry(from: rows).filter(\.clearedForExport)
            let rels = try Self.fetchRelationships(db, bookId: bookId, maxThreshold: threshold)
            let evts = try Self.fetchEvents(db, bookId: bookId, maxThreshold: threshold)
            return (title, threshold, activeCleared, rels, evts)
        }

        let fm = FileManager.default
        let assetsDir = destination.appending(path: "assets")
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        guard try fm.contentsOfDirectory(atPath: destination.path).isEmpty else {
            throw WorldArchiveError.exportValidationFailed("Choose an empty folder for this export.")
        }
        try fm.createDirectory(at: assetsDir, withIntermediateDirectories: false)

        var manifestAssets: [ClearedCollectionManifest.Asset] = []
        manifestAssets.reserveCapacity(clearedAssets.count)

        for asset in clearedAssets {
            guard asset.clearedForExport, !asset.isArchived, asset.spoilerThreshold <= effectiveThreshold + 1e-9 else {
                throw WorldArchiveError.exportValidationFailed("Asset \(asset.id) violates cleared/spoiler invariant.")
            }
            let sourceURL = worldAssetURL(for: asset)
            let ext = sourceURL.pathExtension.lowercased()
            if Self.forbiddenEbookExtensions.contains(ext) || !Self.allowedWorldImageExtensions.contains(ext) {
                throw WorldArchiveError.unsupportedImageFormat(ext)
            }
            guard fm.fileExists(atPath: sourceURL.path) else {
                throw WorldArchiveError.missingAssetFile(asset.imagePath)
            }
            try Self.validatePathComponent(asset.id)
            let relativeAssetPath = "assets/\(asset.id).\(ext)"
            let destAssetURL = destination.appending(path: relativeAssetPath)
            try fm.copyItem(at: sourceURL, to: destAssetURL)

            manifestAssets.append(
                ClearedCollectionManifest.Asset(
                    id: asset.id,
                    kind: asset.kind,
                    entryKey: asset.entryKey,
                    title: asset.title,
                    caption: asset.caption,
                    chapterIndex: asset.chapterIndex,
                    spoilerThreshold: asset.spoilerThreshold,
                    generationVersion: asset.generationVersion,
                    relativePath: relativeAssetPath
                )
            )
        }

        let manifest = ClearedCollectionManifest(
            schemaVersion: 1,
            bookId: bookId,
            bookTitle: bookTitle,
            exportedAt: now,
            effectiveThreshold: effectiveThreshold,
            assets: manifestAssets,
            relationships: relationships,
            events: events
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let manifestURL = destination.appending(path: "manifest.json")
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)

        let indexHTMLURL = destination.appending(path: "index.html")
        let html = Self.renderClearedHTML(manifest: manifest)
        try Data(html.utf8).write(to: indexHTMLURL, options: .atomic)

        // Post-export audit: guarantee zero ebook files or unexpected paths exist in assets/.
        let exportedItems = try fm.contentsOfDirectory(at: assetsDir, includingPropertiesForKeys: nil)
        for item in exportedItems {
            let ext = item.pathExtension.lowercased()
            if Self.forbiddenEbookExtensions.contains(ext) || !Self.allowedWorldImageExtensions.contains(ext) {
                throw WorldArchiveError.exportValidationFailed("Disallowed file exported: \(item.lastPathComponent)")
            }
        }
        let expectedNames = Set(manifestAssets.map { URL(fileURLWithPath: $0.relativePath).lastPathComponent })
        let actualNames = Set(exportedItems.map(\.lastPathComponent))
        guard expectedNames == actualNames else {
            throw WorldArchiveError.exportValidationFailed("Exported assets directory does not match cleared manifest.")
        }

        let result = ClearedCollectionExportResult(
            directoryURL: destination,
            indexHTMLURL: indexHTMLURL,
            manifestURL: manifestURL,
            assetsDirectoryURL: assetsDir,
            manifest: manifest,
            exportedAssetCount: manifestAssets.count
        )
        // The share sheet needs a single portable file. Only add the reviewed files.
        let archive = try Archive(url: result.archiveURL, accessMode: .create)
        for path in ["index.html", "manifest.json"] + manifestAssets.map(\.relativePath) {
            try Task.checkCancellation()
            try archive.addEntry(with: path, relativeTo: destination)
        }
        return result
    }

    // MARK: - Private helpers

    private struct EntryIdentity: Hashable {
        var kind: WorldAssetKind
        var entryKey: String
    }

    private static func pickLatestGenerationPerEntry(from assets: [WorldVisualAsset]) -> [WorldVisualAsset] {
        var bestByKey: [EntryIdentity: WorldVisualAsset] = [:]
        for asset in assets {
            let identity = EntryIdentity(kind: asset.kind, entryKey: asset.entryKey)
            if let existing = bestByKey[identity] {
                if asset.generationVersion > existing.generationVersion ||
                    (asset.generationVersion == existing.generationVersion && asset.updatedAt > existing.updatedAt) {
                    bestByKey[identity] = asset
                }
            } else {
                bestByKey[identity] = asset
            }
        }
        return bestByKey.values.sorted {
            if $0.chapterIndex != $1.chapterIndex { return $0.chapterIndex < $1.chapterIndex }
            if $0.spoilerThreshold != $1.spoilerThreshold { return $0.spoilerThreshold < $1.spoilerThreshold }
            if $0.kind.rawValue != $1.kind.rawValue { return $0.kind.rawValue < $1.kind.rawValue }
            if $0.title != $1.title { return $0.title < $1.title }
            return $0.id < $1.id
        }
    }

    private static func loadBookThreshold(
        _ db: Database,
        bookId: String,
        stricterLimit: Double?,
        includeFinishedEdition: Bool
    ) throws -> (bookTitle: String, readingProgress: Double, isFinished: Bool, effectiveThreshold: Double) {
        guard let title = try String.fetchOne(
            db,
            sql: "SELECT title FROM book WHERE id = ? AND deleted = 0",
            arguments: [bookId]
        ) else {
            throw WorldArchiveError.bookNotFound(bookId)
        }
        let rsRow = try Row.fetchOne(
            db,
            sql: "SELECT progress, finishedAt FROM readingState WHERE bookId = ? AND deleted = 0",
            arguments: [bookId]
        )
        let rawProgress: Double? = rsRow?["progress"]
        let finishedAt: Double? = rsRow?["finishedAt"]
        let resolved = resolveThreshold(
            progress: rawProgress,
            finishedAt: finishedAt,
            stricterLimit: stricterLimit,
            includeFinishedEdition: includeFinishedEdition
        )
        return (title, resolved.readingProgress, resolved.isFinished, resolved.effectiveThreshold)
    }

    private static func resolveThreshold(
        progress: Double?,
        finishedAt: Double?,
        stricterLimit: Double?,
        includeFinishedEdition: Bool
    ) -> (readingProgress: Double, isFinished: Bool, effectiveThreshold: Double) {
        let clampedProgress = clamp01(progress ?? 0.0)
        let isFinished = clampedProgress >= 0.999 || finishedAt != nil
        let clampedLimit = stricterLimit.map(clamp01) ?? 1.0
        let effective = (includeFinishedEdition && isFinished)
            ? min(1.0, clampedLimit)
            : min(clampedProgress, clampedLimit)
        return (clampedProgress, isFinished, effective)
    }

    private static func fetchRelationships(
        _ db: Database,
        bookId: String,
        maxThreshold: Double
    ) throws -> [WorldRelationshipEdge] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT *
                FROM worldRelationship
                WHERE bookId = ? AND spoilerThreshold <= ?
                ORDER BY chapterIndex ASC, spoilerThreshold ASC, createdAt ASC, id ASC
                """,
            arguments: [bookId, maxThreshold + 1e-9]
        ).map(WorldRelationshipEdge.init(row:))
    }

    private static func fetchEvents(
        _ db: Database,
        bookId: String,
        maxThreshold: Double
    ) throws -> [WorldTimelineEvent] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT *
                FROM worldEvent
                WHERE bookId = ? AND spoilerThreshold <= ?
                ORDER BY sequenceOrder ASC, chapterIndex ASC, spoilerThreshold ASC, createdAt ASC, id ASC
                """,
            arguments: [bookId, maxThreshold + 1e-9]
        ).map(WorldTimelineEvent.init(row:))
    }

    private static func clamp01(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(max(value, 0.0), 1.0)
    }

    private static func normalizedOptionalText(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func validatePathComponent(_ component: String) throws {
        guard !component.isEmpty,
              component != ".",
              component != "..",
              !component.contains("/"),
              !component.contains("\\"),
              !component.contains(".."),
              !component.contains("\0") else {
            throw WorldArchiveError.invalidIdentifier(component)
        }
    }

    private static func normalizedImageExtension(_ raw: String) throws -> String {
        let stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "." })
            .lowercased()
        guard allowedWorldImageExtensions.contains(stripped) else {
            throw WorldArchiveError.unsupportedImageFormat(raw)
        }
        return stripped
    }

    private static func renderClearedHTML(manifest: ClearedCollectionManifest) -> String {
        let percent = Int((manifest.effectiveThreshold * 100).rounded())
        let cardsHTML = manifest.assets.map { asset in
            let captionHTML = asset.caption.map { "<p class=\"caption\">\(escapeHTML($0))</p>" } ?? ""
            return """
                <article class="card">
                  <img src="\(escapeHTML(asset.relativePath))" alt="\(escapeHTML(asset.title))" loading="lazy">
                  <div class="meta">
                    <span class="badge">\(escapeHTML(asset.kind.rawValue.capitalized)) · Ch. \(asset.chapterIndex + 1)</span>
                    <h2>\(escapeHTML(asset.title))</h2>
                    \(captionHTML)
                  </div>
                </article>
                """
        }.joined(separator: "\n")

        let relationshipsHTML: String
        if manifest.relationships.isEmpty {
            relationshipsHTML = ""
        } else {
            let items = manifest.relationships.map { edge in
                "<li><strong>\(escapeHTML(edge.fromName))</strong> — \(escapeHTML(edge.relation)) — <strong>\(escapeHTML(edge.toName))</strong></li>"
            }.joined(separator: "\n")
            relationshipsHTML = """
                <section class="panel">
                  <h2>Connections</h2>
                  <ul>\(items)</ul>
                </section>
                """
        }

        let eventsHTML: String
        if manifest.events.isEmpty {
            eventsHTML = ""
        } else {
            let items = manifest.events.map { event in
                let place = event.placeName.map { " <span class=\"muted\">(\(escapeHTML($0)))</span>" } ?? ""
                return "<li><strong>\(escapeHTML(event.title))</strong>\(place)<p>\(escapeHTML(event.summary))</p></li>"
            }.joined(separator: "\n")
            eventsHTML = """
                <section class="panel">
                  <h2>Timeline</h2>
                  <ol>\(items)</ol>
                </section>
                """
        }

        return """
            <!DOCTYPE html>
            <html lang="en">
            <head>
              <meta charset="utf-8">
              <meta name="viewport" content="width=device-width, initial-scale=1">
              <title>\(escapeHTML(manifest.bookTitle)) — Illustrated World</title>
              <style>
                :root { --bg: #F7F5EF; --card: #FFFEFA; --ink: #143639; --muted: #626F6D; --accent: #0D5854; }
                body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background: var(--bg); color: var(--ink); line-height: 1.5; }
                main { max-width: 1120px; margin: 0 auto; padding: 32px 20px 64px; }
                header { margin-bottom: 28px; }
                h1 { font-family: Georgia, serif; margin: 0 0 8px; font-size: clamp(28px, 4vw, 42px); }
                .subtitle { color: var(--muted); margin: 0; }
                .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(260px, 1fr)); gap: 20px; margin-bottom: 32px; }
                .card { background: var(--card); border-radius: 16px; overflow: hidden; box-shadow: 0 2px 10px rgba(20, 54, 57, 0.08); }
                .card img { width: 100%; height: 260px; object-fit: cover; display: block; }
                .meta { padding: 16px; }
                .badge { display: inline-block; font-size: 12px; font-weight: 600; color: var(--accent); margin-bottom: 6px; }
                .meta h2 { margin: 0 0 8px; font-size: 18px; }
                .caption { margin: 0; color: var(--muted); font-size: 14px; }
                .panel { background: var(--card); border-radius: 16px; padding: 20px; margin-bottom: 20px; box-shadow: 0 2px 10px rgba(20, 54, 57, 0.06); }
                .panel h2 { margin-top: 0; font-size: 20px; }
                .muted { color: var(--muted); }
              </style>
            </head>
            <body>
              <main>
                <header>
                  <h1>\(escapeHTML(manifest.bookTitle))</h1>
                  <p class="subtitle">Cleared illustrated collection · Spoiler limit \(percent)%</p>
                </header>
                <section class="grid">
                  \(cardsHTML)
                </section>
                \(relationshipsHTML)
                \(eventsHTML)
              </main>
            </body>
            </html>
            """
    }

    private static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
