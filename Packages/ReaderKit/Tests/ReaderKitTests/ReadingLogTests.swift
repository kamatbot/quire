// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import ReaderKit

@MainActor struct ReadingLogTests {
    let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
    func log(now: String) -> ReadingLog {
        let suite = UserDefaults(suiteName: "ReadingLogTests-\(UUID().uuidString)")!
        return ReadingLog(defaults: suite, calendar: calendar, now: { [self] in date(now) })
    }

    @Test func defaultGoalAndTodayTotal() {
        let log = log(now: "2026-12-09T12:00:00Z")
        #expect(log.goalMinutes == 30 && log.todaySeconds == 0 && log.streak == 0)
        log.add(seconds: 600, on: date("2026-12-09T08:00:00Z"))
        log.add(seconds: 300, on: date("2026-12-09T23:59:59Z"))
        log.add(seconds: 999, on: date("2026-12-08T23:59:59Z")) // previous day, not today
        #expect(log.todaySeconds == 900)
    }

    @Test func streakCountsBackFromYesterdayWhenTodayNotYetMet() {
        let log = log(now: "2026-12-09T12:00:00Z")
        log.add(seconds: 1800, on: date("2026-12-08T10:00:00Z"))
        log.add(seconds: 2000, on: date("2026-12-07T10:00:00Z"))
        log.add(seconds: 100, on: date("2026-12-09T10:00:00Z")) // today, below goal
        #expect(log.streak == 2)
        log.add(seconds: 1700, on: date("2026-12-09T11:00:00Z")) // today now met
        #expect(log.streak == 3)
    }

    @Test func gapBreaksTheStreakAndGoalChangeApplies() {
        let log = log(now: "2026-12-09T12:00:00Z")
        log.add(seconds: 1800, on: date("2026-12-09T10:00:00Z"))
        log.add(seconds: 1800, on: date("2026-12-07T10:00:00Z")) // 12-08 missing
        #expect(log.streak == 1)
        log.goalMinutes = 60
        #expect(log.streak == 0)
        log.goalMinutes = 10
        #expect(log.streak == 1)
    }

    @Test func persistsAndPrunesOldDays() {
        let suite = UserDefaults(suiteName: "ReadingLogTests-\(UUID().uuidString)")!
        let now = date("2026-12-09T12:00:00Z")
        let a = ReadingLog(defaults: suite, calendar: calendar, now: { now })
        a.goalMinutes = 15
        a.add(seconds: 900, on: now)
        a.add(seconds: 900, on: date("2026-09-01T10:00:00Z")) // > 60 days ago, dropped
        let b = ReadingLog(defaults: suite, calendar: calendar, now: { now })
        #expect(b.goalMinutes == 15 && b.todaySeconds == 900 && b.streak == 1)
        #expect(suite.data(forKey: "readingLog.days").flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) }?.count == 1)
    }
}
