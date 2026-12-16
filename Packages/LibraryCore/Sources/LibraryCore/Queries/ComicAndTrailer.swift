// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

public enum ComicReadingDirection: String, Sendable, Codable, Hashable, CaseIterable {
    case ltr
    case rtl
}

public enum ComicSpreadMode: String, Sendable, Codable, Hashable, CaseIterable {
    case auto
    case single
    case double
}

public struct ComicNormalizedRect: Sendable, Codable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = Self.clamp01(x)
        self.y = Self.clamp01(y)
        self.width = Self.clamp01(width)
        self.height = Self.clamp01(height)
    }

    private static func clamp01(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

/// Comic viewing preferences persisted independently from `readingState` page locators.
public struct ComicReadingPreference: Sendable, Codable, Hashable {
    public var bookId: String
    public var direction: ComicReadingDirection
    public var spreadMode: ComicSpreadMode
    public var panelFocusEnabled: Bool
    public var panelIndex: Int
    public var zoomScale: Double
    public var customCrop: ComicNormalizedRect?
    public var updatedAt: Double

    public init(
        bookId: String,
        direction: ComicReadingDirection = .ltr,
        spreadMode: ComicSpreadMode = .auto,
        panelFocusEnabled: Bool = false,
        panelIndex: Int = 0,
        zoomScale: Double = 1.0,
        customCrop: ComicNormalizedRect? = nil,
        updatedAt: Double = 0
    ) {
        self.bookId = bookId
        self.direction = direction
        self.spreadMode = spreadMode
        self.panelFocusEnabled = panelFocusEnabled
        self.panelIndex = max(0, panelIndex)
        self.zoomScale = zoomScale.isFinite ? min(max(zoomScale, 0.1), 20.0) : 1.0
        self.customCrop = customCrop
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        guard let dir = ComicReadingDirection(rawValue: row["direction"]) else {
            throw DatabaseError(message: "unknown comic direction")
        }
        guard let spread = ComicSpreadMode(rawValue: row["spreadMode"]) else {
            throw DatabaseError(message: "unknown comic spreadMode")
        }
        let cropX: Double? = row["cropX"]
        let cropY: Double? = row["cropY"]
        let cropWidth: Double? = row["cropWidth"]
        let cropHeight: Double? = row["cropHeight"]
        let crop: ComicNormalizedRect?
        if let cropX, let cropY, let cropWidth, let cropHeight {
            crop = ComicNormalizedRect(x: cropX, y: cropY, width: cropWidth, height: cropHeight)
        } else {
            crop = nil
        }

        self.init(
            bookId: row["bookId"],
            direction: dir,
            spreadMode: spread,
            panelFocusEnabled: (row["panelFocusEnabled"] as Int) != 0,
            panelIndex: row["panelIndex"],
            zoomScale: row["zoomScale"],
            customCrop: crop,
            updatedAt: row["updatedAt"]
        )
    }
}

extension Library {
    /// Reads comic reading preferences for `bookId`, returning defaults if none have been saved yet.
    public func comicPreference(for bookId: String) async throws -> ComicReadingPreference {
        try await pool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM comicPreference WHERE bookId = ?",
                arguments: [bookId]
            ) else {
                return ComicReadingPreference(bookId: bookId)
            }
            return try ComicReadingPreference(row: row)
        }
    }

    /// Persists comic viewing preferences independently of `readingState` so page/focus changes never collide.
    public func saveComicPreference(_ preference: ComicReadingPreference, now: Date = Date()) async throws {
        let timestamp = now.timeIntervalSince1970
        let panelIndex = max(0, preference.panelIndex)
        let zoomScale = preference.zoomScale.isFinite ? min(max(preference.zoomScale, 0.1), 20.0) : 1.0

        try await pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO comicPreference (
                        bookId, direction, spreadMode, panelFocusEnabled, panelIndex,
                        zoomScale, cropX, cropY, cropWidth, cropHeight, updatedAt
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(bookId) DO UPDATE SET
                        direction = excluded.direction,
                        spreadMode = excluded.spreadMode,
                        panelFocusEnabled = excluded.panelFocusEnabled,
                        panelIndex = excluded.panelIndex,
                        zoomScale = excluded.zoomScale,
                        cropX = excluded.cropX,
                        cropY = excluded.cropY,
                        cropWidth = excluded.cropWidth,
                        cropHeight = excluded.cropHeight,
                        updatedAt = excluded.updatedAt
                    """,
                arguments: [
                    preference.bookId,
                    preference.direction.rawValue,
                    preference.spreadMode.rawValue,
                    preference.panelFocusEnabled ? 1 : 0,
                    panelIndex,
                    zoomScale,
                    preference.customCrop?.x,
                    preference.customCrop?.y,
                    preference.customCrop?.width,
                    preference.customCrop?.height,
                    timestamp
                ]
            )
        }
    }
}

// MARK: - Trailer Storyboard

public enum TrailerAspectRatio: String, Sendable, Codable, Hashable, CaseIterable {
    case vertical9x16 = "9:16"
    case square1x1 = "1:1"

    public var width: Int { 720 }

    public var height: Int {
        switch self {
        case .vertical9x16: 1280
        case .square1x1: 720
        }
    }

    public var pixelSize: (width: Int, height: Int) {
        (width, height)
    }
}

public struct TrailerShot: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var order: Int
    public var assetId: String
    public var title: String
    public var caption: String
    public var imageURL: URL?
    public var spoilerThreshold: Double
    public var durationSeconds: Double

    public init(
        id: String = UUID().uuidString,
        order: Int,
        assetId: String,
        title: String,
        caption: String,
        imageURL: URL? = nil,
        spoilerThreshold: Double,
        durationSeconds: Double = 3.0
    ) {
        self.id = id
        self.order = order
        self.assetId = assetId
        self.title = title
        self.caption = caption
        self.imageURL = imageURL
        self.spoilerThreshold = spoilerThreshold
        self.durationSeconds = durationSeconds
    }
}

public enum TrailerValidationIssue: Sendable, Codable, Hashable {
    case invalidShotCount(actual: Int, expected: Int)
    case invalidTotalDuration(actual: Double, expected: Double)
    case invalidShotDuration(shotIndex: Int, shotTitle: String, durationSeconds: Double)
    case spoilerViolation(shotIndex: Int, shotTitle: String, threshold: Double, limit: Double)
    case missingImage(shotIndex: Int, shotTitle: String)
    case emptyCaption(shotIndex: Int, shotTitle: String)
    case captionTooLong(shotIndex: Int, shotTitle: String, length: Int, maxLength: Int)
}

public struct TrailerValidationResult: Sendable, Codable, Hashable {
    public var issues: [TrailerValidationIssue]
    public var isValid: Bool { issues.isEmpty }

    public init(issues: [TrailerValidationIssue] = []) {
        self.issues = issues
    }
}

public struct TrailerStoryboard: Sendable, Codable, Hashable {
    public static let targetTotalSeconds: Double = 12.0
    public static let requiredShotCount: Int = 4
    public static let maxCaptionLength: Int = 120
    public static let hasUnlicensedAudio: Bool = false

    public var bookId: String
    public var bookTitle: String
    public var aspectRatio: TrailerAspectRatio
    public var shots: [TrailerShot]

    public var hasUnlicensedAudio: Bool { Self.hasUnlicensedAudio }
    public var totalDurationSeconds: Double { shots.reduce(0) { $0 + $1.durationSeconds } }

    public init(
        bookId: String,
        bookTitle: String,
        aspectRatio: TrailerAspectRatio = .vertical9x16,
        shots: [TrailerShot] = []
    ) {
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.aspectRatio = aspectRatio
        self.shots = shots
    }

    public func moveShot(fromIndex: Int, toIndex: Int) -> TrailerStoryboard {
        guard shots.indices.contains(fromIndex), shots.indices.contains(toIndex) else {
            return self
        }
        var updated = shots
        let shot = updated.remove(at: fromIndex)
        updated.insert(shot, at: toIndex)
        return withNormalizedOrder(updated)
    }

    public func replaceShot(at index: Int, with shot: TrailerShot) -> TrailerStoryboard {
        guard shots.indices.contains(index) else { return self }
        var updated = shots
        updated[index] = shot
        return withNormalizedOrder(updated)
    }

    public func removeShot(at index: Int) -> TrailerStoryboard {
        guard shots.indices.contains(index) else { return self }
        var updated = shots
        updated.remove(at: index)
        return withNormalizedOrder(updated)
    }

    public func limited(to maxSpoilerProgress: Double) -> TrailerStoryboard {
        let limit = maxSpoilerProgress.isFinite ? min(max(maxSpoilerProgress, 0), 1) : 0
        return withNormalizedOrder(shots.filter { (0...limit + 1e-9).contains($0.spoilerThreshold) })
    }

    public func validateForExport(maxSpoilerProgress: Double) -> TrailerValidationResult {
        var issues: [TrailerValidationIssue] = []
        let limit = maxSpoilerProgress.isFinite ? min(max(maxSpoilerProgress, 0.0), 1.0) : 0.0

        if shots.count != Self.requiredShotCount {
            issues.append(.invalidShotCount(actual: shots.count, expected: Self.requiredShotCount))
        }

        if !totalDurationSeconds.isFinite || abs(totalDurationSeconds - Self.targetTotalSeconds) > 0.05 {
            issues.append(.invalidTotalDuration(actual: totalDurationSeconds, expected: Self.targetTotalSeconds))
        }

        let fm = FileManager.default
        for (index, shot) in shots.enumerated() {
            if !shot.durationSeconds.isFinite || shot.durationSeconds <= 0 {
                issues.append(.invalidShotDuration(shotIndex: index, shotTitle: shot.title, durationSeconds: shot.durationSeconds))
            }
            if !(0...limit + 1e-9).contains(shot.spoilerThreshold) {
                issues.append(.spoilerViolation(shotIndex: index, shotTitle: shot.title, threshold: shot.spoilerThreshold, limit: limit))
            }

            var isDir: ObjCBool = false
            if let imageURL = shot.imageURL, fm.fileExists(atPath: imageURL.path, isDirectory: &isDir), !isDir.boolValue {
                // Valid local image file exists.
            } else {
                issues.append(.missingImage(shotIndex: index, shotTitle: shot.title))
            }

            let trimmedCaption = shot.caption.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedCaption.isEmpty {
                issues.append(.emptyCaption(shotIndex: index, shotTitle: shot.title))
            } else if trimmedCaption.count > Self.maxCaptionLength {
                issues.append(.captionTooLong(shotIndex: index, shotTitle: shot.title, length: trimmedCaption.count, maxLength: Self.maxCaptionLength))
            }
        }

        return TrailerValidationResult(issues: issues)
    }

    private func withNormalizedOrder(_ updatedShots: [TrailerShot]) -> TrailerStoryboard {
        let reindexed = updatedShots.enumerated().map { idx, shot in
            var copy = shot
            copy.order = idx
            return copy
        }
        return TrailerStoryboard(
            bookId: bookId,
            bookTitle: bookTitle,
            aspectRatio: aspectRatio,
            shots: reindexed
        )
    }
}
