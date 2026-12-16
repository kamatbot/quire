// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

public enum ReadingTimeBucket: String, Codable, CaseIterable, Sendable {
    case morning
    case afternoon
    case evening
    case lateNight

    public static func from(date: Date, calendar: Calendar = .current) -> ReadingTimeBucket {
        let hour = calendar.component(.hour, from: date)
        switch hour {
        case 5...11: return .morning
        case 12...16: return .afternoon
        case 17...21: return .evening
        default: return .lateNight
        }
    }
}

public struct DailyReadingPoint: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { day }
    public var day: String
    public var date: Date
    public var seconds: Int

    public var minutes: Double { Double(seconds) / 60.0 }

    public init(day: String, date: Date, seconds: Int) {
        self.day = day
        self.date = date
        self.seconds = seconds
    }
}

public struct MonthlyReadingPoint: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { month }
    public var month: String
    public var date: Date
    public var seconds: Int

    public var hours: Double { Double(seconds) / 3600.0 }

    public init(month: String, date: Date, seconds: Int) {
        self.month = month
        self.date = date
        self.seconds = seconds
    }
}

public struct StatRank: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public var name: String
    public var count: Int

    public init(name: String, count: Int) {
        self.name = name
        self.count = count
    }
}

public struct ReadingStatsSummary: Sendable, Equatable {
    public var todaySeconds: Int
    public var currentStreak: Int
    public var longestStreak: Int
    public var totalSeconds: Int
    public var last7Days: [DailyReadingPoint]
    public var last30Days: [DailyReadingPoint]
    public var monthlyHours: [MonthlyReadingPoint]
    public var booksFinishedTotal: Int
    public var booksFinishedThisYear: Int
    public var booksReadingCount: Int
    public var topAuthors: [StatRank]
    public var topTags: [StatRank]

    public init(
        todaySeconds: Int = 0,
        currentStreak: Int = 0,
        longestStreak: Int = 0,
        totalSeconds: Int = 0,
        last7Days: [DailyReadingPoint] = [],
        last30Days: [DailyReadingPoint] = [],
        monthlyHours: [MonthlyReadingPoint] = [],
        booksFinishedTotal: Int = 0,
        booksFinishedThisYear: Int = 0,
        booksReadingCount: Int = 0,
        topAuthors: [StatRank] = [],
        topTags: [StatRank] = []
    ) {
        self.todaySeconds = todaySeconds
        self.currentStreak = currentStreak
        self.longestStreak = longestStreak
        self.totalSeconds = totalSeconds
        self.last7Days = last7Days
        self.last30Days = last30Days
        self.monthlyHours = monthlyHours
        self.booksFinishedTotal = booksFinishedTotal
        self.booksFinishedThisYear = booksFinishedThisYear
        self.booksReadingCount = booksReadingCount
        self.topAuthors = topAuthors
        self.topTags = topTags
    }
}

extension Library {
    private static let legacyMigrationMetaKey = "legacyReadingDaysMigrated"

    private static let utcGregorian: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return c
    }()

    /// Adds `seconds` of reading time to today's (or `date`'s) row for this device and records a bounded local session entry.
    /// Each device owns its own `(day, deviceId)` row so LWW sync never overwrites another device's reading time.
    public func recordReadingSeconds(
        _ seconds: Int,
        on date: Date = .now,
        bookId: String? = nil,
        isListening: Bool = false,
        calendar: Calendar = .current
    ) async throws {
        guard seconds > 0 else { return }
        let deviceId = clock.deviceId
        try await pool.write { db in
            let nowTS = Date().timeIntervalSince1970
            var start = date
            var remaining = seconds
            while remaining > 0 {
                // Calendar days may have 23 or 25 hours. Keep both sides of midnight in this transaction.
                let midnight = calendar.dateInterval(of: .day, for: start)?.end
                let untilMidnight = midnight.map { max(1, Int(ceil($0.timeIntervalSince(start)))) } ?? remaining
                let seconds = min(remaining, untilMidnight)
                let day = Self.dayKey(for: start, calendar: calendar)
                let bucket = ReadingTimeBucket.from(date: start, calendar: calendar)
                // readingDay syncs without a media type. Listening stays in the local ledger only.
                if !isListening {
                    let id = "\(day)|\(deviceId)"
                    let hlc = self.clock.now()
                    try db.execute(sql: """
                        INSERT INTO readingDay (id, day, deviceId, seconds, updatedAt, hlc, dirty, deleted)
                        VALUES (?, ?, ?, ?, ?, ?, 1, 0)
                        ON CONFLICT(id) DO UPDATE SET
                            seconds = CASE WHEN readingDay.deleted = 1 THEN excluded.seconds ELSE readingDay.seconds + excluded.seconds END,
                            updatedAt = excluded.updatedAt,
                            hlc = excluded.hlc,
                            dirty = 1,
                            deleted = 0
                        """, arguments: [id, day, deviceId, seconds, nowTS, hlc])
                }
                try db.execute(sql: """
                    INSERT INTO readingSession (id, bookId, activeSeconds, localDate, timeBucket, isListening)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [UUID().uuidString, bookId, seconds, day, bucket.rawValue, isListening])
                remaining -= seconds
                start = start.addingTimeInterval(Double(seconds))
            }

            let sessionCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM readingSession") ?? 0
            if sessionCount > 10_000 {
                try db.execute(sql: """
                    DELETE FROM readingSession WHERE rowid IN (
                        SELECT rowid FROM readingSession ORDER BY localDate ASC, rowid ASC LIMIT ?
                    )
                    """, arguments: [sessionCount - 10_000])
            }
        }
    }

    /// One-time idempotent import of legacy `UserDefaults` `ReadingLog` `yyyy-MM-dd -> seconds` entries
    /// keyed by the local device's `deviceId`.
    public func migrateLegacyReadingDays(_ legacy: [String: Int]) async throws {
        let alreadyDone = try await pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [Self.legacyMigrationMetaKey]) == "1"
        }
        guard !alreadyDone else { return }
        let deviceId = clock.deviceId
        try await pool.write { db in
            if try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [Self.legacyMigrationMetaKey]) == "1" {
                return
            }
            let nowTS = Date().timeIntervalSince1970
            for (day, seconds) in legacy where seconds > 0 && Self.isValidDay(day) {
                let id = "\(day)|\(deviceId)"
                let hlc = self.clock.now()
                try db.execute(sql: """
                    INSERT INTO readingDay (id, day, deviceId, seconds, updatedAt, hlc, dirty, deleted)
                    VALUES (?, ?, ?, ?, ?, ?, 1, 0)
                    ON CONFLICT(id) DO UPDATE SET
                        seconds = CASE WHEN readingDay.deleted = 1 THEN excluded.seconds ELSE readingDay.seconds + excluded.seconds END,
                        updatedAt = excluded.updatedAt,
                        hlc = excluded.hlc,
                        dirty = 1,
                        deleted = 0
                    """, arguments: [id, day, deviceId, seconds, nowTS, hlc])
            }
            try db.execute(sql: """
                INSERT INTO meta (key, value) VALUES (?, '1')
                ON CONFLICT(key) DO UPDATE SET value = '1'
                """, arguments: [Self.legacyMigrationMetaKey])
        }
    }

    public func readingStats(goalMinutes: Int, now: Date = .now, calendar: Calendar = .current) async throws -> ReadingStatsSummary {
        try await pool.read { db in
            try Self.readingStats(db, goalMinutes: goalMinutes, now: now, calendar: calendar)
        }
    }

    public func observeReadingStats(goalMinutes: Int, calendar: Calendar = .current) -> AsyncValueObservation<ReadingStatsSummary> {
        observe { db in
            try Self.readingStats(db, goalMinutes: goalMinutes, now: Date(), calendar: calendar)
        }
    }

    /// Today's seconds and the current streak, reading only `readingDay`: cheap enough for the always-visible
    /// sidebar ring, which must not re-run the full dashboard on every position save.
    public func observeDailyGoal(goalMinutes: Int, calendar: Calendar = .current) -> AsyncValueObservation<[Int]> {
        observe { db in
            let totals = try Self.dayTotals(db)
            let today = calendar.startOfDay(for: Date())
            return [totals[Self.dayKey(for: today, calendar: calendar)] ?? 0,
                    Self.computeCurrentStreak(dayTotals: totals, goalSeconds: max(1, goalMinutes) * 60, todayStart: today, calendar: calendar)]
        }
    }

    static func dayTotals(_ db: Database) throws -> [String: Int] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT day, CAST(SUM(seconds) AS INTEGER) AS totalSeconds
            FROM readingDay
            WHERE deleted = 0
            GROUP BY day
            """)
        var dayTotals: [String: Int] = [:]
        dayTotals.reserveCapacity(rows.count)
        for row in rows {
            let day: String = row[0]
            let secs: Int = row[1]
            if secs > 0 {
                dayTotals[day] = secs
            }
        }
        return dayTotals
    }

    public static func readingStats(_ db: Database, goalMinutes: Int, now: Date = .now, calendar: Calendar = .current) throws -> ReadingStatsSummary {
        let dayTotals = try dayTotals(db)
        let totalSeconds = dayTotals.values.reduce(0, +)

        let goalSeconds = max(1, goalMinutes) * 60
        let todayStart = calendar.startOfDay(for: now)
        let todayKey = dayKey(for: todayStart, calendar: calendar)
        let todaySeconds = dayTotals[todayKey] ?? 0

        let currentStreak = computeCurrentStreak(dayTotals: dayTotals, goalSeconds: goalSeconds, todayStart: todayStart, calendar: calendar)
        let longestStreak = computeLongestStreak(dayTotals: dayTotals, goalSeconds: goalSeconds)

        let last7Days = dailySeries(days: 7, endingAt: todayStart, dayTotals: dayTotals, calendar: calendar)
        let last30Days = dailySeries(days: 30, endingAt: todayStart, dayTotals: dayTotals, calendar: calendar)
        let monthlyHours = monthlySeries(months: 12, containing: todayStart, dayTotals: dayTotals, calendar: calendar)

        let yearStart = calendar.date(from: calendar.dateComponents([.year], from: now)) ?? todayStart
        let nextYearStart = calendar.date(byAdding: .year, value: 1, to: yearStart) ?? now.addingTimeInterval(366 * 86_400)
        let bookCounts = try Row.fetchOne(db, sql: """
            SELECT
                COALESCE(SUM(CASE WHEN rs.progress >= 1 THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN rs.progress >= 1 AND COALESCE(rs.finishedAt, rs.updatedAt) >= ? AND COALESCE(rs.finishedAt, rs.updatedAt) < ? THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN rs.progress > 0 AND rs.progress < 1 THEN 1 ELSE 0 END), 0)
            FROM readingState rs
            JOIN book b ON b.id = rs.bookId
            WHERE rs.deleted = 0 AND b.deleted = 0
            """, arguments: [yearStart.timeIntervalSince1970, nextYearStart.timeIntervalSince1970])

        let finishedTotal: Int = bookCounts?[0] ?? 0
        let finishedThisYear: Int = bookCounts?[1] ?? 0
        let readingCount: Int = bookCounts?[2] ?? 0

        // As in sidebarCounts, skip tombstones on the membership indexes instead of fetching every book twice.
        let topAuthors = try Row.fetchAll(db, sql: """
            SELECT a.name, count(*) AS cnt
            FROM bookAuthor ba
            JOIN author a ON a.id = ba.authorId
            WHERE ba.bookId NOT IN (SELECT id FROM book WHERE deleted = 1)
            GROUP BY ba.authorId
            ORDER BY cnt DESC, a.name COLLATE NOCASE ASC
            LIMIT 5
            """).map { StatRank(name: $0[0], count: $0[1]) }

        let topTags = try Row.fetchAll(db, sql: """
            SELECT t.name, count(*) AS cnt
            FROM bookTag bt
            JOIN tag t ON t.id = bt.tagId
            WHERE bt.bookId NOT IN (SELECT id FROM book WHERE deleted = 1)
            GROUP BY bt.tagId
            ORDER BY cnt DESC, t.name COLLATE NOCASE ASC
            LIMIT 5
            """).map { StatRank(name: $0[0], count: $0[1]) }

        return ReadingStatsSummary(
            todaySeconds: todaySeconds,
            currentStreak: currentStreak,
            longestStreak: longestStreak,
            totalSeconds: totalSeconds,
            last7Days: last7Days,
            last30Days: last30Days,
            monthlyHours: monthlyHours,
            booksFinishedTotal: finishedTotal,
            booksFinishedThisYear: finishedThisYear,
            booksReadingCount: readingCount,
            topAuthors: topAuthors,
            topTags: topTags
        )
    }

    static func dayKey(for date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func monthKey(for date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
    }

    static func computeCurrentStreak(dayTotals: [String: Int], goalSeconds: Int, todayStart: Date, calendar: Calendar) -> Int {
        var cursor = todayStart
        if (dayTotals[dayKey(for: cursor, calendar: calendar)] ?? 0) < goalSeconds {
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: cursor) else { return 0 }
            cursor = yesterday
        }
        var streak = 0
        while (dayTotals[dayKey(for: cursor, calendar: calendar)] ?? 0) >= goalSeconds {
            streak += 1
            guard let prev = calendar.date(byAdding: .day, value: -1, to: cursor), prev < cursor else { break }
            cursor = prev
        }
        return streak
    }

    private static func computeLongestStreak(dayTotals: [String: Int], goalSeconds: Int) -> Int {
        let ordinals = dayTotals.compactMap { day, secs -> Int? in
            guard secs >= goalSeconds else { return nil }
            return dayOrdinal(day)
        }.sorted()
        var longest = 0
        var run = 0
        var previous: Int?
        for ord in ordinals {
            if let previous, ord == previous + 1 {
                run += 1
            } else if previous != ord {
                run = 1
            }
            previous = ord
            if run > longest { longest = run }
        }
        return longest
    }

    /// Maps `yyyy-MM-dd` to an exact integer day count (UTC Gregorian, immune to local DST shifts).
    private static func dayOrdinal(_ day: String) -> Int? {
        guard isValidDay(day) else { return nil }
        let parts = day.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        let comps = DateComponents(year: y, month: m, day: d)
        guard let date = utcGregorian.date(from: comps) else { return nil }
        return Int((date.timeIntervalSince1970 / 86_400.0).rounded())
    }

    private static func dailySeries(days: Int, endingAt todayStart: Date, dayTotals: [String: Int], calendar: Calendar) -> [DailyReadingPoint] {
        guard days > 0 else { return [] }
        return (-(days - 1)...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: todayStart) else { return nil }
            let key = dayKey(for: date, calendar: calendar)
            return DailyReadingPoint(day: key, date: date, seconds: dayTotals[key] ?? 0)
        }
    }

    private static func monthlySeries(months: Int, containing todayStart: Date, dayTotals: [String: Int], calendar: Calendar) -> [MonthlyReadingPoint] {
        guard months > 0,
              let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: todayStart)) else { return [] }
        var monthTotals: [String: Int] = [:]
        for (day, secs) in dayTotals {
            monthTotals[String(day.prefix(7)), default: 0] += secs
        }
        return (-(months - 1)...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .month, value: offset, to: monthStart) else { return nil }
            let key = monthKey(for: date, calendar: calendar)
            return MonthlyReadingPoint(month: key, date: date, seconds: monthTotals[key] ?? 0)
        }
    }
}
