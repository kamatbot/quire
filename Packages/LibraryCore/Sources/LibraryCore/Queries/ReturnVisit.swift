// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import PDFKit

/// A single saved highlight quote surfaced on the daily return-visit view.
/// Deliberately excludes private `note` text unless the caller explicitly requests the journal view.
public struct DailySavedLine: Sendable, Hashable, Identifiable, Equatable {
    public var id: String
    public var bookId: String
    public var bookTitle: String
    public var bookAuthors: String
    public var quoteText: String
    public var locator: String
    public var createdAt: Double

    public init(
        id: String,
        bookId: String,
        bookTitle: String,
        bookAuthors: String,
        quoteText: String,
        locator: String,
        createdAt: Double
    ) {
        self.id = id
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.bookAuthors = bookAuthors
        self.quoteText = quoteText
        self.locator = locator
        self.createdAt = createdAt
    }
}

/// Time-budget buckets for unfinished rescue suggestions.
public enum RescueTimeBucket: String, Sendable, Codable, Hashable, CaseIterable {
    case all
    case fifteenMinutes
    case oneHour
    case thisWeek

    func matches(remainingMinutes: Int?) -> Bool {
        switch self {
        case .all:
            return true
        case .fifteenMinutes:
            guard let remainingMinutes else { return false }
            return remainingMinutes <= 15
        case .oneHour:
            guard let remainingMinutes else { return false }
            return remainingMinutes <= 60
        case .thisWeek:
            guard let remainingMinutes else { return false }
            return remainingMinutes <= 420
        }
    }
}

/// Confidence of a reading-time estimate derived from observed session data.
public enum EstimateConfidence: String, Sendable, Codable, Hashable {
    case confident
    case insufficientEvidence
}

/// An active, unfinished book surfaced for easy return or rescue.
public struct RescueBookCandidate: Sendable, Hashable, Identifiable {
    public var id: String { book.id }
    public var book: BookSummary
    public var remainingMinutes: Int?
    public var remainingPages: Int?
    public var confidence: EstimateConfidence
    public var daysSinceLastOpened: Int
    public var reasonLabel: String

    public init(
        book: BookSummary,
        remainingMinutes: Int?,
        remainingPages: Int?,
        confidence: EstimateConfidence,
        daysSinceLastOpened: Int,
        reasonLabel: String
    ) {
        self.book = book
        self.remainingMinutes = remainingMinutes
        self.remainingPages = remainingPages
        self.confidence = confidence
        self.daysSinceLastOpened = daysSinceLastOpened
        self.reasonLabel = reasonLabel
    }
}

/// Complete snapshot powering the Daily Return-Visit page.
public struct DailyPageSnapshot: Sendable, Equatable {
    public var currentBook: BookSummary?
    public var estimatedRemainingMinutes: Int?
    public var dailyGoalSeconds: Int
    public var todaySeconds: Int
    public var currentStreak: Int
    public var resurfacedLine: DailySavedLine?
    public var neglectedBook: RescueBookCandidate?

    public init(
        currentBook: BookSummary? = nil,
        estimatedRemainingMinutes: Int? = nil,
        dailyGoalSeconds: Int = 1800,
        todaySeconds: Int = 0,
        currentStreak: Int = 0,
        resurfacedLine: DailySavedLine? = nil,
        neglectedBook: RescueBookCandidate? = nil
    ) {
        self.currentBook = currentBook
        self.estimatedRemainingMinutes = estimatedRemainingMinutes
        self.dailyGoalSeconds = dailyGoalSeconds
        self.todaySeconds = todaySeconds
        self.currentStreak = currentStreak
        self.resurfacedLine = resurfacedLine
        self.neglectedBook = neglectedBook
    }
}

/// Observed reading pace across non-listening reading sessions and progressed books.
public struct ReadingPaceProfile: Sendable, Equatable {
    public var wordsPerMinute: Double?
    public var pagesPerMinute: Double?
    public var confidence: EstimateConfidence
    public var sessionCount: Int
    public var totalActiveSeconds: Int

    public init(
        wordsPerMinute: Double? = nil,
        pagesPerMinute: Double? = nil,
        confidence: EstimateConfidence = .insufficientEvidence,
        sessionCount: Int = 0,
        totalActiveSeconds: Int = 0
    ) {
        self.wordsPerMinute = wordsPerMinute
        self.pagesPerMinute = pagesPerMinute
        self.confidence = confidence
        self.sessionCount = sessionCount
        self.totalActiveSeconds = totalActiveSeconds
    }
}

/// Estimates remaining reading time from local sessions and progressed manifests without inventing unreliable values.
public enum ReadingSpeedEstimator {
    /// Approximate XHTML bytes per word, matching the reader's scrubber estimator.
    public static let bytesPerWord: Double = 7.0
    public static let plausibleWPMRange: ClosedRange<Double> = 60.0...600.0
    public static let plausiblePagesPerMinuteRange: ClosedRange<Double> = 0.1...15.0

    struct BookEstimateInput: Sendable {
        var bookId: String
        var format: BookFormat
        var progress: Double
        var spineBytes: Int64
        var pageCount: Int
    }

    static func computePaceProfile(_ db: Database, root: URL) throws -> ReadingPaceProfile {
        // Only count sessions that can actually explain the progress for this book.
        // Unrelated sessions or time with no book ID cannot establish a reading pace.
        let progressedRows = try Row.fetchAll(db, sql: """
            WITH measured AS (
                SELECT bookId, SUM(activeSeconds) AS seconds, COUNT(*) AS sessions
                FROM readingSession
                WHERE isListening = 0 AND activeSeconds > 0 AND bookId IS NOT NULL
                GROUP BY bookId
            )
            SELECT b.id, b.format, b.fileSHA, b.fileSize, rs.progress, bm.json, m.seconds, m.sessions
            FROM measured m
            JOIN readingState rs ON rs.bookId = m.bookId
            JOIN book b ON b.id = rs.bookId
            LEFT JOIN bookManifest bm ON bm.bookId = b.id
            WHERE rs.deleted = 0 AND b.deleted = 0 AND rs.progress > 0
            """)

        var sessionCount = 0
        var totalActiveSeconds = 0
        var matchedWordRates: [Double] = []
        var matchedPageRates: [Double] = []

        for row in progressedRows {
            let seconds: Int = row[6]
            let count: Int = row[7]
            sessionCount += count
            totalActiveSeconds += seconds
            guard seconds >= 600 || (count >= 2 && seconds >= 300) else { continue }
            let activeMinutes = Double(seconds) / 60
            guard let format = BookFormat(rawValue: row[1] as String) else { continue }
            let fileSHA: String = row[2]
            let fileSize: Int64 = row[3]
            let progress = min(max(row[4] as Double, 0), 1)
            let manifestJSON: String? = row[5]

            let manifest = manifestJSON.flatMap { try? JSONDecoder().decode(BookManifest.self, from: Data($0.utf8)) }
            let bookURL = root.appending(path: "Books/\(fileSHA.prefix(2))/\(fileSHA).\(format.rawValue)")

            switch format {
            case .epub, .mobi, .azw3:
                guard let manifest, !manifest.spine.isEmpty else { continue }
                let totalBytes = manifest.spine.reduce(Int64(0)) { $0 + max($1.length, 0) }
                guard totalBytes > 0 else { continue }
                let wordsRead = (Double(totalBytes) / bytesPerWord) * progress
                let rate = wordsRead / activeMinutes
                if plausibleWPMRange.contains(rate) { matchedWordRates.append(rate) }
            case .cbz, .pdf:
                let pages = resolvedPageCount(format: format, manifest: manifest, fileURL: bookURL, fileSHA: fileSHA, fileSize: fileSize)
                guard pages > 1 else { continue }
                let rate = Double(pages) * progress / activeMinutes
                if plausiblePagesPerMinuteRange.contains(rate) { matchedPageRates.append(rate) }
            }
        }

        let resolvedWPM = matchedWordRates.isEmpty ? nil : median(matchedWordRates)
        let resolvedPPM = matchedPageRates.isEmpty ? nil : median(matchedPageRates)
        let confidence: EstimateConfidence = (resolvedWPM != nil || resolvedPPM != nil) ? .confident : .insufficientEvidence
        return ReadingPaceProfile(
            wordsPerMinute: resolvedWPM,
            pagesPerMinute: resolvedPPM,
            confidence: confidence,
            sessionCount: sessionCount,
            totalActiveSeconds: totalActiveSeconds
        )
    }

    static func estimateRemaining(
        format: BookFormat,
        progress: Double,
        spineBytes: Int64,
        pageCount: Int,
        pace: ReadingPaceProfile
    ) -> (minutes: Int?, pages: Int?, confidence: EstimateConfidence) {
        let remainingFraction = max(0, min(1, 1.0 - progress))
        switch format {
        case .epub, .mobi, .azw3:
            guard spineBytes > 0, let wpm = pace.wordsPerMinute, pace.confidence == .confident else {
                return (nil, nil, .insufficientEvidence)
            }
            let remainingWords = (Double(spineBytes) / bytesPerWord) * remainingFraction
            let mins = max(1, Int((remainingWords / wpm).rounded(.up)))
            return (mins, nil, .confident)

        case .pdf, .cbz:
            let remPages: Int? = pageCount > 1 ? max(1, Int((Double(pageCount) * remainingFraction).rounded(.up))) : nil
            guard let remPages else {
                return (nil, nil, .insufficientEvidence)
            }
            if let ppm = pace.pagesPerMinute, pace.confidence == .confident {
                let mins = max(1, Int((Double(remPages) / ppm).rounded(.up)))
                return (mins, remPages, .confident)
            }
            return (nil, remPages, .insufficientEvidence)
        }
    }

    static func resolvedPageCount(
        format: BookFormat,
        manifest: BookManifest?,
        fileURL: URL,
        fileSHA: String,
        fileSize: Int64
    ) -> Int {
        if let count = manifest?.spine.count, count > 0 {
            return count
        }
        if format == .pdf, fileSize > 0, FileManager.default.fileExists(atPath: fileURL.path) {
            if let doc = PDFDocument(url: fileURL), !doc.isLocked {
                return doc.pageCount
            }
        }
        return 0
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return (sorted[mid - 1] + sorted[mid]) * 0.5
    }
}

/// One highlight or note entry within a book's journal group.
public struct JournalEntryItem: Sendable, Hashable, Identifiable {
    public var id: String
    public var bookId: String
    public var type: AnnotationType
    public var locator: String
    public var quoteText: String?
    public var note: String?
    public var color: String?
    public var createdAt: Double
    public var localDate: String

    public init(
        id: String,
        bookId: String,
        type: AnnotationType,
        locator: String,
        quoteText: String?,
        note: String?,
        color: String?,
        createdAt: Double,
        localDate: String
    ) {
        self.id = id
        self.bookId = bookId
        self.type = type
        self.locator = locator
        self.quoteText = quoteText
        self.note = note
        self.color = color
        self.createdAt = createdAt
        self.localDate = localDate
    }
}

/// One local-calendar-day bucket of journal entries within a book.
public struct JournalDateGroup: Sendable, Hashable, Identifiable {
    public var id: String
    public var dateKey: String
    public var entries: [JournalEntryItem]

    public init(id: String, dateKey: String, entries: [JournalEntryItem]) {
        self.id = id
        self.dateKey = dateKey
        self.entries = entries
    }
}

/// Highlights and notes grouped under a single book, along with its resurfacing opt-in state.
public struct JournalBookGroup: Sendable, Hashable, Identifiable {
    public var id: String { bookId }
    public var bookId: String
    public var bookTitle: String
    public var bookAuthors: String
    public var bookCoverSHA: String?
    public var resurfacingEnabled: Bool
    public var dateGroups: [JournalDateGroup]
    public var entryCount: Int

    public init(
        bookId: String,
        bookTitle: String,
        bookAuthors: String,
        bookCoverSHA: String? = nil,
        resurfacingEnabled: Bool = true,
        dateGroups: [JournalDateGroup],
        entryCount: Int? = nil
    ) {
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.bookAuthors = bookAuthors
        self.bookCoverSHA = bookCoverSHA
        self.resurfacingEnabled = resurfacingEnabled
        self.dateGroups = dateGroups
        self.entryCount = entryCount ?? dateGroups.reduce(0) { $0 + $1.entries.count }
    }
}

/// Pure, side-effect-free preview of a Markdown journal export.
public struct JournalMarkdownExportPreview: Sendable, Hashable {
    public var bookCount: Int
    public var entryCount: Int
    public var includedFields: [String]
    public var markdown: String

    public init(bookCount: Int, entryCount: Int, includedFields: [String], markdown: String) {
        self.bookCount = bookCount
        self.entryCount = entryCount
        self.includedFields = includedFields
        self.markdown = markdown
    }
}

extension Library {
    /// Checks that a book's local artifact and manifest are usable (excluding missing, deleted, or corrupt files).
    func isBookAvailableAndValid(
        format: BookFormat,
        fileSHA: String,
        fileSize: Int64,
        manifestJSON: String?
    ) -> BookManifest? {
        guard fileSize > 0 else { return nil }
        let url = bookFileURL(sha: fileSHA, format: format)

        if Self.isSHA256(fileSHA) {
            guard Self.hasCopy(at: url, size: fileSize) else { return nil }
        }

        if let manifestJSON {
            guard let manifest = try? JSONDecoder().decode(BookManifest.self, from: Data(manifestJSON.utf8)),
                  !manifest.spine.isEmpty else {
                return nil
            }
            if format == .pdf, FileManager.default.fileExists(atPath: url.path) {
                guard let doc = PDFDocument(url: url), !doc.isLocked, doc.pageCount > 0 else { return nil }
            }
            return manifest
        }

        if format == .pdf {
            guard Self.hasCopy(at: url, size: fileSize),
                  let doc = PDFDocument(url: url),
                  !doc.isLocked,
                  doc.pageCount > 0 else {
                return nil
            }
            return BookManifest(spine: [], toc: [], coverHref: nil)
        }

        return nil
    }

    /// Computes the full Daily Return-Visit snapshot without altering `readingState` or any sync tables.
    public func dailyPageSnapshot(
        dailyGoalSeconds: Int = 1800,
        includeResurfacedLine: Bool = true,
        now: Date = .now,
        calendar: Calendar = .current
    ) async throws -> DailyPageSnapshot {
        let clampedGoal = max(1, dailyGoalSeconds)
        return try await pool.read { db in
            let dayTotals = try Self.dayTotals(db)
            let todayStart = calendar.startOfDay(for: now)
            let todayKey = Self.dayKey(for: todayStart, calendar: calendar)
            let todaySeconds = dayTotals[todayKey] ?? 0
            let currentStreak = Self.computeCurrentStreak(
                dayTotals: dayTotals,
                goalSeconds: clampedGoal,
                todayStart: todayStart,
                calendar: calendar
            )

            let pace = try ReadingSpeedEstimator.computePaceProfile(db, root: self.root)
            let candidates = try self.fetchRescueCandidates(db, bucket: .all, pace: pace, now: now, limit: 100, calendar: calendar)

            // Keep the actual latest book even if its copy is on another device.
            // Daily Page can offer Get Book. Only estimates and Rescue need a local file.
            let currentRows = try Row.fetchAll(db, sql: """
                SELECT \(BookSummary.columns), b.fileSHA, bm.json
                FROM book b
                JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
                LEFT JOIN bookManifest bm ON bm.bookId = b.id
                WHERE b.deleted = 0 AND rs.progress > 0 AND rs.progress < 0.999 AND rs.finishedAt IS NULL
                ORDER BY rs.updatedAt DESC, b.id ASC LIMIT 1
                """)

            var currentBook: BookSummary?
            var estimatedRemainingMinutes: Int?
            for row in currentRows {
                let summary = try BookSummary(row: row)
                currentBook = summary
                let fileSHA: String = row[13]
                let manifestJSON: String? = row[14]
                guard let manifest = self.isBookAvailableAndValid(
                    format: summary.format,
                    fileSHA: fileSHA,
                    fileSize: Int64(summary.fileSize),
                    manifestJSON: manifestJSON
                ) else {
                    continue
                }
                let spineBytes = manifest.spine.reduce(Int64(0)) { $0 + max($1.length, 0) }
                let pageCount = ReadingSpeedEstimator.resolvedPageCount(
                    format: summary.format,
                    manifest: manifest,
                    fileURL: self.bookFileURL(sha: fileSHA, format: summary.format),
                    fileSHA: fileSHA,
                    fileSize: Int64(summary.fileSize)
                )
                estimatedRemainingMinutes = ReadingSpeedEstimator.estimateRemaining(
                    format: summary.format,
                    progress: summary.progress ?? 0,
                    spineBytes: spineBytes,
                    pageCount: pageCount,
                    pace: pace
                ).minutes
                break
            }

            let resurfacedLine: DailySavedLine? = includeResurfacedLine
                ? try self.pickResurfacedLine(db, dayKey: todayKey)
                : nil

            let neglectedBook = candidates.first { candidate in
                candidate.book.id != currentBook?.id
            }

            return DailyPageSnapshot(
                currentBook: currentBook,
                estimatedRemainingMinutes: estimatedRemainingMinutes,
                dailyGoalSeconds: clampedGoal,
                todaySeconds: todaySeconds,
                currentStreak: currentStreak,
                resurfacedLine: resurfacedLine,
                neglectedBook: neglectedBook
            )
        }
    }

    private func pickResurfacedLine(_ db: Database, dayKey: String) throws -> DailySavedLine? {
        let rows = try Row.fetchAll(db, sql: """
            SELECT a.id, a.bookId, b.title, b.authors, a.text, a.locator, a.createdAt
            FROM annotation a
            JOIN book b ON b.id = a.bookId
            LEFT JOIN journalResurfacing jr ON jr.bookId = b.id
            WHERE a.deleted = 0
              AND b.deleted = 0
              AND a.type IN ('highlight', 'note')
              AND length(trim(coalesce(a.text, ''))) > 0
              AND coalesce(jr.enabled, 1) != 0
            ORDER BY a.createdAt DESC, a.id ASC
            """)
        guard !rows.isEmpty else { return nil }
        let idx = Self.stableDayHash(dayKey) % rows.count
        let row = rows[idx]
        let quote = (row[4] as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return DailySavedLine(
            id: row[0],
            bookId: row[1],
            bookTitle: row[2],
            bookAuthors: row[3],
            quoteText: quote,
            locator: row[5],
            createdAt: row[6]
        )
    }

    private static func stableDayHash(_ key: String) -> Int {
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return Int(hash % UInt64(Int.max))
    }

    /// Returns started, unfinished books eligible for rescue, excluding dismissed or broken/missing books.
    public func unfinishedRescueCandidates(
        bucket: RescueTimeBucket = .all,
        now: Date = .now,
        limit: Int = 20,
        calendar: Calendar = .current
    ) async throws -> [RescueBookCandidate] {
        guard limit > 0 else { return [] }
        return try await pool.read { db in
            let pace = try ReadingSpeedEstimator.computePaceProfile(db, root: self.root)
            return try self.fetchRescueCandidates(db, bucket: bucket, pace: pace, now: now, limit: limit, calendar: calendar)
        }
    }

    func fetchRescueCandidates(
        _ db: Database,
        bucket: RescueTimeBucket,
        pace: ReadingPaceProfile,
        now: Date,
        limit: Int,
        calendar: Calendar
    ) throws -> [RescueBookCandidate] {
        let nowTS = now.timeIntervalSince1970
        let todayStart = calendar.startOfDay(for: now)

        let rows = try Row.fetchAll(db, sql: """
            SELECT \(BookSummary.columns), b.fileSHA, bm.json
            FROM book b
            JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
            LEFT JOIN bookManifest bm ON bm.bookId = b.id
            LEFT JOIN dismissedSuggestion ds ON ds.bookId = b.id
            WHERE b.deleted = 0
              AND rs.progress > 0
              AND rs.progress < 0.999
              AND rs.finishedAt IS NULL
              AND (ds.bookId IS NULL OR (ds.untilAt IS NOT NULL AND ds.untilAt <= ?))
            """, arguments: [nowTS])

        var scored: [(score: Double, updatedAt: Double, candidate: RescueBookCandidate)] = []
        for row in rows {
            let summary = try BookSummary(row: row)
            let fileSHA: String = row[13]
            let manifestJSON: String? = row[14]
            guard let manifest = isBookAvailableAndValid(
                format: summary.format,
                fileSHA: fileSHA,
                fileSize: Int64(summary.fileSize),
                manifestJSON: manifestJSON
            ) else {
                continue
            }

            let progress = summary.progress ?? 0
            let spineBytes = manifest.spine.reduce(Int64(0)) { $0 + max($1.length, 0) }
            let pageCount = ReadingSpeedEstimator.resolvedPageCount(
                format: summary.format,
                manifest: manifest,
                fileURL: bookFileURL(sha: fileSHA, format: summary.format),
                fileSHA: fileSHA,
                fileSize: Int64(summary.fileSize)
            )
            let estimate = ReadingSpeedEstimator.estimateRemaining(
                format: summary.format,
                progress: progress,
                spineBytes: spineBytes,
                pageCount: pageCount,
                pace: pace
            )
            guard bucket.matches(remainingMinutes: estimate.minutes) else { continue }

            let lastTS = summary.lastOpenedAt ?? summary.addedAt
            let lastStart = calendar.startOfDay(for: Date(timeIntervalSince1970: lastTS))
            let days = max(0, calendar.dateComponents([.day], from: lastStart, to: todayStart).day ?? 0)
            let pct = Int((progress * 100).rounded())
            let reason: String
            if days >= 30 {
                reason = "Paused \(days) days ago · \(pct)% read"
            } else if days >= 7 {
                reason = "\(days) days since last opened"
            } else if progress >= 0.75 {
                reason = "Nearly finished (\(pct)% read)"
            } else {
                reason = "\(pct)% read"
            }

            let stalenessWeight = min(Double(days), 30.0) / 30.0
            let score = progress * 0.6 + stalenessWeight * 0.4
            let candidate = RescueBookCandidate(
                book: summary,
                remainingMinutes: estimate.minutes,
                remainingPages: estimate.pages,
                confidence: estimate.confidence,
                daysSinceLastOpened: days,
                reasonLabel: reason
            )
            scored.append((score, lastTS, candidate))
        }

        scored.sort { lhs, rhs in
            // Time budgets must be ranked before the result limit is applied.
            let left = lhs.candidate.remainingMinutes ?? .max
            let right = rhs.candidate.remainingMinutes ?? .max
            if left != right { return left < right }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            return lhs.candidate.book.id < rhs.candidate.book.id
        }
        return Array(scored.prefix(limit).map(\.candidate))
    }

    /// Dismisses or snoozes a rescue suggestion locally without altering `readingState` or sync state.
    public func dismissRescueSuggestion(
        bookId: String,
        reason: String = "dismissed",
        until: Date? = nil,
        now: Date = .now
    ) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO dismissedSuggestion (bookId, reason, dismissedAt, untilAt)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(bookId) DO UPDATE SET
                    reason = excluded.reason,
                    dismissedAt = excluded.dismissedAt,
                    untilAt = excluded.untilAt
                """, arguments: [bookId, reason, now.timeIntervalSince1970, until?.timeIntervalSince1970])
        }
    }

    /// Restores a previously dismissed rescue suggestion.
    public func restoreRescueSuggestion(bookId: String) async throws {
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM dismissedSuggestion WHERE bookId = ?", arguments: [bookId])
        }
    }

    /// Groups highlights and notes by book then local date (`YYYY-MM-DD`), including per-book resurfacing status.
    public func journalGroups(
        search: String = "",
        bookId: String? = nil,
        calendar: Calendar = .current
    ) async throws -> [JournalBookGroup] {
        try await pool.read { db in
            var clauses = ["a.deleted = 0", "b.deleted = 0", "a.type IN ('highlight', 'note')"]
            var args: StatementArguments = []

            if let bookId, !bookId.isEmpty {
                clauses.append("a.bookId = ?")
                args += [bookId]
            }

            let trimmedSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSearch.isEmpty {
                let escaped = trimmedSearch
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_")
                let pattern = "%\(escaped)%"
                clauses.append("""
                    (coalesce(a.text, '') LIKE ? ESCAPE '\\'
                     OR coalesce(a.note, '') LIKE ? ESCAPE '\\'
                     OR b.title LIKE ? ESCAPE '\\'
                     OR b.authors LIKE ? ESCAPE '\\')
                    """)
                args += [pattern, pattern, pattern, pattern]
            }

            let rows = try Row.fetchAll(db, sql: """
                SELECT a.id, a.bookId, a.type, a.locator, a.text, a.note, a.color, a.createdAt,
                       b.title, b.authors, b.coverSHA, coalesce(jr.enabled, 1) AS resurfacingEnabled
                FROM annotation a
                JOIN book b ON b.id = a.bookId
                LEFT JOIN journalResurfacing jr ON jr.bookId = b.id
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY a.createdAt DESC, a.id ASC
                """, arguments: args)

            struct BookAccumulator {
                var bookTitle: String
                var bookAuthors: String
                var bookCoverSHA: String?
                var resurfacingEnabled: Bool
                var maxCreatedAt: Double
                var dateOrder: [String]
                var entriesByDate: [String: [JournalEntryItem]]
            }

            var bookOrder: [String] = []
            var byBook: [String: BookAccumulator] = [:]

            for row in rows {
                let id: String = row[0]
                let bId: String = row[1]
                guard let kind = AnnotationType(rawValue: row[2] as String) else { continue }
                let locator: String = row[3]
                let text: String? = row[4]
                let note: String? = row[5]
                let color: String? = row[6]
                let createdAt: Double = row[7]
                let title: String = row[8]
                let authors: String = row[9]
                let coverSHA: String? = row[10]
                let resurfacingEnabled: Bool = (row[11] as Int) != 0

                let dateKey = Self.dayKey(for: Date(timeIntervalSince1970: createdAt), calendar: calendar)
                let item = JournalEntryItem(
                    id: id,
                    bookId: bId,
                    type: kind,
                    locator: locator,
                    quoteText: text,
                    note: note,
                    color: color,
                    createdAt: createdAt,
                    localDate: dateKey
                )

                if var existing = byBook[bId] {
                    if existing.entriesByDate[dateKey] == nil {
                        existing.dateOrder.append(dateKey)
                    }
                    existing.entriesByDate[dateKey, default: []].append(item)
                    if createdAt > existing.maxCreatedAt {
                        existing.maxCreatedAt = createdAt
                    }
                    byBook[bId] = existing
                } else {
                    bookOrder.append(bId)
                    byBook[bId] = BookAccumulator(
                        bookTitle: title,
                        bookAuthors: authors,
                        bookCoverSHA: coverSHA,
                        resurfacingEnabled: resurfacingEnabled,
                        maxCreatedAt: createdAt,
                        dateOrder: [dateKey],
                        entriesByDate: [dateKey: [item]]
                    )
                }
            }

            return bookOrder.compactMap { bId -> JournalBookGroup? in
                guard let acc = byBook[bId] else { return nil }
                let dateGroups = acc.dateOrder.sorted(by: >).map { key in
                    JournalDateGroup(
                        id: "\(bId)|\(key)",
                        dateKey: key,
                        entries: acc.entriesByDate[key] ?? []
                    )
                }
                return JournalBookGroup(
                    bookId: bId,
                    bookTitle: acc.bookTitle,
                    bookAuthors: acc.bookAuthors,
                    bookCoverSHA: acc.bookCoverSHA,
                    resurfacingEnabled: acc.resurfacingEnabled,
                    dateGroups: dateGroups
                )
            }
        }
    }

    /// Toggles local daily line resurfacing for one book without touching sync state.
    public func setJournalResurfacingEnabled(_ enabled: Bool, bookId: String, now: Date = .now) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO journalResurfacing (bookId, enabled, updatedAt)
                VALUES (?, ?, ?)
                ON CONFLICT(bookId) DO UPDATE SET
                    enabled = excluded.enabled,
                    updatedAt = excluded.updatedAt
                """, arguments: [bookId, enabled ? 1 : 0, now.timeIntervalSince1970])
        }
    }

    /// Returns all book IDs where journal resurfacing has been turned off.
    public func journalResurfacingDisabledBookIds() async throws -> Set<String> {
        try await pool.read { db in
            try String.fetchSet(db, sql: "SELECT bookId FROM journalResurfacing WHERE enabled = 0")
        }
    }

    /// Builds a pure, escaped Markdown export preview without modifying database or sync state.
    public static func previewJournalMarkdownExport(
        _ groups: [JournalBookGroup],
        title: String = "Reading Journal",
        includeNotes: Bool = true,
        includeLocators: Bool = false
    ) -> JournalMarkdownExportPreview {
        var includedFields = ["title", "authors", "date", "quote"]
        if includeNotes { includedFields.append("note") }
        if includeLocators { includedFields.append("locator") }

        let totalEntries = groups.reduce(0) { $0 + $1.entryCount }
        guard !groups.isEmpty, totalEntries > 0 else {
            return JournalMarkdownExportPreview(
                bookCount: 0,
                entryCount: 0,
                includedFields: includedFields,
                markdown: "# \(escapeMarkdownText(title))\n"
            )
        }

        var blocks: [String] = ["# \(escapeMarkdownText(title))"]
        var activeBookCount = 0

        for book in groups where !book.dateGroups.isEmpty {
            activeBookCount += 1
            var bookLines: [String] = ["## \(escapeMarkdownText(book.bookTitle))"]
            if !book.bookAuthors.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bookLines.append("*\(escapeMarkdownText(book.bookAuthors))*")
            }

            for dateGroup in book.dateGroups where !dateGroup.entries.isEmpty {
                bookLines.append("### \(escapeMarkdownText(dateGroup.dateKey))")
                for entry in dateGroup.entries {
                    if let quote = entry.quoteText?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
                        let quoted = quote.split(separator: "\n", omittingEmptySubsequences: false)
                            .map { "> \(escapeMarkdownLine(String($0)))" }
                            .joined(separator: "\n")
                        bookLines.append(quoted)
                    }
                    if includeNotes, let note = entry.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                        let noteLines = note.split(separator: "\n", omittingEmptySubsequences: false)
                        let formatted: [String] = noteLines.enumerated().map { idx, part in
                            let safe = escapeMarkdownLine(String(part))
                            return idx == 0 ? "- **Note:** \(safe)" : "  \(safe)"
                        }
                        bookLines.append(formatted.joined(separator: "\n"))
                    }
                    if includeLocators, !entry.locator.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        bookLines.append("- Location: `\(escapeMarkdownCode(entry.locator))`")
                    }
                }
            }
            blocks.append(bookLines.joined(separator: "\n\n"))
        }

        return JournalMarkdownExportPreview(
            bookCount: activeBookCount,
            entryCount: totalEntries,
            includedFields: includedFields,
            markdown: blocks.joined(separator: "\n\n---\n\n") + "\n"
        )
    }

    public func previewJournalMarkdownExport(
        _ groups: [JournalBookGroup],
        title: String = "Reading Journal",
        includeNotes: Bool = true,
        includeLocators: Bool = false
    ) -> JournalMarkdownExportPreview {
        Self.previewJournalMarkdownExport(
            groups,
            title: title,
            includeNotes: includeNotes,
            includeLocators: includeLocators
        )
    }

    private static func escapeMarkdownText(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            switch ch {
            case "\\", "*", "_", "[", "]", "(", ")", "`", "#", "<", ">", "~", "|":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return out
    }

    private static func escapeMarkdownLine(_ raw: String) -> String {
        var escaped = escapeMarkdownText(raw)
        if let first = escaped.first, first == "-" || first == "+" || first == "=" {
            escaped = "\\" + escaped
        }
        return escaped
    }

    private static func escapeMarkdownCode(_ raw: String) -> String {
        raw.replacingOccurrences(of: "`", with: "'")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}
