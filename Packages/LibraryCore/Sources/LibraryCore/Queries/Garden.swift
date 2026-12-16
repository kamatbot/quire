// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

/// Milestone categories that permanently grow the reader's local reading garden.
public enum GardenMilestoneKind: String, Sendable, Codable, Hashable, CaseIterable {
    case session
    case chapter
    case finish
    case streak7
    case series
}

/// Visual palette inferred from the reader's dominant genres/tags.
public enum GardenPalette: String, Sendable, Codable, Hashable, CaseIterable {
    case woodland
    case twilight
    case desert
    case ocean
    case noir

    public var displayName: String {
        switch self {
        case .woodland: "Woodland"
        case .twilight: "Twilight"
        case .desert: "Desert"
        case .ocean: "Ocean"
        case .noir: "Noir"
        }
    }
}

/// One unlocked item in the local reading garden.
public struct GardenMilestone: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var kind: GardenMilestoneKind
    public var bookId: String?
    public var seriesName: String?
    public var title: String
    public var genre: String?
    public var unlockedDay: String
    public var createdAt: Double

    public init(
        id: String,
        kind: GardenMilestoneKind,
        bookId: String? = nil,
        seriesName: String? = nil,
        title: String,
        genre: String? = nil,
        unlockedDay: String,
        createdAt: Double
    ) {
        self.id = id
        self.kind = kind
        self.bookId = bookId
        self.seriesName = seriesName
        self.title = title
        self.genre = genre
        self.unlockedDay = unlockedDay
        self.createdAt = createdAt
    }
}

/// Aggregate view of the reader's non-shrinking reading garden plus accessibility and private-share summaries.
public struct GardenSnapshot: Sendable, Equatable {
    public var flowerCount: Int
    public var treeCount: Int
    public var cottageCount: Int
    public var sceneCount: Int
    public var landmarkCount: Int
    public var totalActiveDays: Int
    public var palette: GardenPalette
    public var milestones: [GardenMilestone]
    public var accessibleSummary: String
    /// Contains ONLY garden counts, scene count, and palette; zero book titles, authors, genres, or dates.
    public var privateShareSummary: String

    public init(
        flowerCount: Int,
        treeCount: Int,
        cottageCount: Int,
        sceneCount: Int,
        landmarkCount: Int,
        totalActiveDays: Int,
        palette: GardenPalette,
        milestones: [GardenMilestone],
        accessibleSummary: String,
        privateShareSummary: String
    ) {
        self.flowerCount = flowerCount
        self.treeCount = treeCount
        self.cottageCount = cottageCount
        self.sceneCount = sceneCount
        self.landmarkCount = landmarkCount
        self.totalActiveDays = totalActiveDays
        self.palette = palette
        self.milestones = milestones
        self.accessibleSummary = accessibleSummary
        self.privateShareSummary = privateShareSummary
    }
}

extension Library {
    /// Idempotently unlocks new reading-garden milestones without ever removing or shrinking earned growth.
    @discardableResult
    public func syncGardenMilestones(now: Date = .now, calendar: Calendar = .current) async throws -> GardenSnapshot {
        let todayKey = Self.dayKey(for: now, calendar: calendar)
        let nowTS = now.timeIntervalSince1970

        return try await pool.write { db in
            // 1. Flower per qualifying reading session (activeSeconds >= 300), keyed by (localDate, bookId).
            let sessionRows = try Row.fetchAll(db, sql: """
                SELECT rsess.localDate, rsess.bookId, b.title
                FROM readingSession rsess
                LEFT JOIN book b ON b.id = rsess.bookId AND b.deleted = 0
                WHERE rsess.isListening = 0 AND rsess.activeSeconds >= 300
                GROUP BY rsess.localDate, COALESCE(rsess.bookId, '')
                """)
            for row in sessionRows {
                let localDate: String = row[0]
                let bookId: String? = row[1]
                let bookTitle: String? = row[2]
                let id = "session:\(localDate):\(bookId ?? "general")"
                let title = bookTitle.map { "Reading session: \($0)" } ?? "Reading session"
                try Self.insertGardenMilestone(
                    db,
                    id: id,
                    kind: .session,
                    bookId: bookId,
                    seriesName: nil,
                    title: title,
                    genre: nil,
                    unlockedDay: localDate,
                    createdAt: nowTS
                )
            }

            // 2. Trees for chapter progress milestones (0.25, 0.50, 0.75) and Cottages for finished books.
            let progressRows = try Row.fetchAll(db, sql: """
                SELECT b.id, b.title, rs.progress, rs.updatedAt, rs.finishedAt
                FROM readingState rs
                JOIN book b ON b.id = rs.bookId
                WHERE rs.deleted = 0 AND b.deleted = 0 AND rs.progress > 0
                """)
            let bands: [(threshold: Double, label: Int)] = [(0.25, 25), (0.50, 50), (0.75, 75)]
            for row in progressRows {
                let bookId: String = row[0]
                let bookTitle: String = row[1]
                let progress: Double = row[2]
                let updatedAt: Double = row[3]
                let finishedAt: Double? = row[4]

                let unlockedDay = Self.dayKey(for: Date(timeIntervalSince1970: updatedAt), calendar: calendar)
                for band in bands where progress >= band.threshold {
                    try Self.insertGardenMilestone(
                        db,
                        id: "chapter:\(bookId):\(band.label)",
                        kind: .chapter,
                        bookId: bookId,
                        seriesName: nil,
                        title: "\(bookTitle) (\(band.label)%)",
                        genre: nil,
                        unlockedDay: unlockedDay,
                        createdAt: nowTS
                    )
                }

                if progress >= 1.0 || finishedAt != nil {
                    let finishDay = Self.dayKey(for: Date(timeIntervalSince1970: finishedAt ?? updatedAt), calendar: calendar)
                    try Self.insertGardenMilestone(
                        db,
                        id: "finish:\(bookId)",
                        kind: .finish,
                        bookId: bookId,
                        seriesName: nil,
                        title: bookTitle,
                        genre: nil,
                        unlockedDay: finishDay,
                        createdAt: nowTS
                    )
                }
            }

            // 3. New scene for every 7 cumulative active reading days (7, 14, 21, ...).
            let distinctDays = try Self.distinctActiveDays(db)
            let totalActiveDays = distinctDays.count
            if totalActiveDays >= 7 {
                for milestoneNumber in 1...(totalActiveDays / 7) {
                    try Self.insertGardenMilestone(
                        db,
                        id: "streak7:\(milestoneNumber)",
                        kind: .streak7,
                        bookId: nil,
                        seriesName: nil,
                        title: "\(milestoneNumber * 7) active reading days",
                        genre: nil,
                        unlockedDay: todayKey,
                        createdAt: nowTS
                    )
                }
            }

            // 4. Landmark for finishing all owned volumes (>= 2) of a series.
            let seriesRows = try Row.fetchAll(db, sql: """
                SELECT b.series, rs.progress, rs.finishedAt
                FROM book b
                LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
                WHERE b.deleted = 0 AND b.series IS NOT NULL AND length(trim(b.series)) > 0
                """)
            struct SeriesAggregate {
                var displayName: String
                var total: Int = 0
                var finished: Int = 0
            }
            var seriesMap: [String: SeriesAggregate] = [:]
            for row in seriesRows {
                let rawSeries: String = row[0]
                let progress: Double = row[1] ?? 0
                let finishedAt: Double? = row[2]
                let norm = SeriesParser.key(rawSeries)
                guard !norm.isEmpty else { continue }
                var agg = seriesMap[norm] ?? SeriesAggregate(displayName: rawSeries)
                agg.total += 1
                if progress >= 1.0 || finishedAt != nil {
                    agg.finished += 1
                }
                seriesMap[norm] = agg
            }
            for (norm, agg) in seriesMap where agg.total >= 2 && agg.finished == agg.total {
                try Self.insertGardenMilestone(
                    db,
                    id: "series:\(norm)",
                    kind: .series,
                    bookId: nil,
                    seriesName: agg.displayName,
                    title: agg.displayName,
                    genre: nil,
                    unlockedDay: todayKey,
                    createdAt: nowTS
                )
            }

            return try Self.buildGardenSnapshot(db, totalActiveDays: totalActiveDays)
        }
    }

    /// Reads the current garden snapshot (syncing any newly earned milestones idempotently first).
    public func gardenSnapshot(now: Date = .now, calendar: Calendar = .current) async throws -> GardenSnapshot {
        try await syncGardenMilestones(now: now, calendar: calendar)
    }

    private static func insertGardenMilestone(
        _ db: Database,
        id: String,
        kind: GardenMilestoneKind,
        bookId: String?,
        seriesName: String?,
        title: String,
        genre: String?,
        unlockedDay: String,
        createdAt: Double
    ) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO gardenMilestone (id, kind, bookId, seriesName, title, genre, unlockedDay, createdAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id, kind.rawValue, bookId, seriesName, title, genre, unlockedDay, createdAt])
    }

    private static func distinctActiveDays(_ db: Database) throws -> Set<String> {
        let dayTableDays = try String.fetchAll(db, sql: """
            SELECT DISTINCT day FROM readingDay WHERE deleted = 0 AND seconds > 0
            """)
        let sessionDays = try String.fetchAll(db, sql: """
            SELECT DISTINCT localDate FROM readingSession WHERE isListening = 0 AND activeSeconds > 0
            """)
        return Set(dayTableDays).union(sessionDays)
    }

    private static func buildGardenSnapshot(_ db: Database, totalActiveDays: Int) throws -> GardenSnapshot {
        let rows = try Row.fetchAll(db, sql: """
            SELECT id, kind, bookId, seriesName, title, genre, unlockedDay, createdAt
            FROM gardenMilestone
            ORDER BY createdAt ASC, id ASC
            """)
        var milestones: [GardenMilestone] = []
        milestones.reserveCapacity(rows.count)
        var flowerCount = 0
        var treeCount = 0
        var cottageCount = 0
        var sceneCount = 0
        var landmarkCount = 0

        for row in rows {
            guard let kind = GardenMilestoneKind(rawValue: row[1] as String) else { continue }
            let milestone = GardenMilestone(
                id: row[0],
                kind: kind,
                bookId: row[2],
                seriesName: row[3],
                title: row[4],
                genre: row[5],
                unlockedDay: row[6],
                createdAt: row[7]
            )
            milestones.append(milestone)
            switch kind {
            case .session: flowerCount += 1
            case .chapter: treeCount += 1
            case .finish: cottageCount += 1
            case .streak7: sceneCount += 1
            case .series: landmarkCount += 1
            }
        }

        let palette = try inferGardenPalette(db)
        let f = plural(flowerCount, "flower")
        let t = plural(treeCount, "tree")
        let c = plural(cottageCount, "cottage")
        let s = plural(sceneCount, "scene")
        let l = plural(landmarkCount, "landmark")
        let d = plural(totalActiveDays, "active reading day")

        let accessibleSummary = "Your reading garden in \(palette.displayName) palette has \(f), \(t), \(c), \(s), and \(l) across \(d)."
        let privateShareSummary = "Quire Reading Garden (\(palette.displayName) palette): \(f), \(t), \(c), \(s), \(l)."

        return GardenSnapshot(
            flowerCount: flowerCount,
            treeCount: treeCount,
            cottageCount: cottageCount,
            sceneCount: sceneCount,
            landmarkCount: landmarkCount,
            totalActiveDays: totalActiveDays,
            palette: palette,
            milestones: milestones,
            accessibleSummary: accessibleSummary,
            privateShareSummary: privateShareSummary
        )
    }

    private static func inferGardenPalette(_ db: Database) throws -> GardenPalette {
        let tagRows = try Row.fetchAll(db, sql: """
            SELECT lower(t.name),
                   SUM(CASE WHEN rs.progress > 0 THEN 2 ELSE 1 END) AS weight
            FROM bookTag bt
            JOIN tag t ON t.id = bt.tagId
            JOIN book b ON b.id = bt.bookId AND b.deleted = 0
            LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
            GROUP BY lower(t.name)
            """)
        guard !tagRows.isEmpty else { return .woodland }

        var scores: [GardenPalette: Int] = [:]
        for row in tagRows {
            let tag: String = row[0]
            let weight: Int = row[1]
            let palette = paletteForTag(tag)
            scores[palette, default: 0] += weight
        }
        return scores.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            // Tie-break deterministically toward woodland if tied.
            return rhs.key == .woodland
        }?.key ?? .woodland
    }

    private static func paletteForTag(_ tag: String) -> GardenPalette {
        if tag.contains("mystery") || tag.contains("thriller") || tag.contains("crime")
            || tag.contains("noir") || tag.contains("detective") || tag.contains("horror") || tag.contains("gothic") {
            return .noir
        }
        if tag.contains("sci-fi") || tag.contains("science fiction") || tag.contains("fantasy")
            || tag.contains("magic") || tag.contains("space") || tag.contains("speculative")
            || tag.contains("cyberpunk") || tag.contains("dystop") || tag.contains("myth") {
            return .twilight
        }
        if tag.contains("history") || tag.contains("historical") || tag.contains("western")
            || tag.contains("philosophy") || tag.contains("ancient") || tag.contains("desert")
            || tag.contains("archaeolog") || tag.contains("biography") || tag.contains("memoir") {
            return .desert
        }
        if tag.contains("sea") || tag.contains("ocean") || tag.contains("maritime")
            || tag.contains("travel") || tag.contains("adventure") || tag.contains("sailing")
            || tag.contains("island") || tag.contains("poetry") {
            return .ocean
        }
        return .woodland
    }

    private static func plural(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }
}
