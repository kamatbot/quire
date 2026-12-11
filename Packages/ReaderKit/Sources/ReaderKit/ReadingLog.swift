// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Observation

/// Seconds read per local day plus the daily goal, for the library's Daily Reading Goal ring.
// ponytail: per-device, not synced; sync as a record kind if users read across devices
@MainActor @Observable public final class ReadingLog {
    public static let shared = ReadingLog()

    public static let goalChoices = [10, 15, 20, 30, 45, 60]
    private static let daysKey = "readingLog.days"
    private static let goalKey = "readingLog.goalMinutes"
    private static let keepDays = 60

    private let defaults: UserDefaults
    private let calendar: Calendar
    private let now: () -> Date
    private var days: [String: Int]

    public var goalMinutes: Int {
        didSet { defaults.set(goalMinutes, forKey: Self.goalKey) }
    }

    public init(defaults: UserDefaults = .standard, calendar: Calendar = .current, now: @escaping () -> Date = { .now }) {
        self.defaults = defaults
        self.calendar = calendar
        self.now = now
        days = defaults.data(forKey: Self.daysKey).flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:]
        let goal = defaults.integer(forKey: Self.goalKey)
        goalMinutes = goal > 0 ? goal : 30
    }

    public var todaySeconds: Int { days[key(now())] ?? 0 }

    /// Consecutive days meeting the goal, counting back from today if today is met, else from yesterday.
    public var streak: Int {
        let goal = goalMinutes * 60
        var day = now()
        if (days[key(day)] ?? 0) < goal { day = calendar.date(byAdding: .day, value: -1, to: day) ?? day }
        var n = 0
        while (days[key(day)] ?? 0) >= goal {
            n += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return n
    }

    public func add(seconds: Int, on date: Date = .now) {
        guard seconds > 0 else { return }
        days[key(date), default: 0] += seconds
        let oldest = key(calendar.date(byAdding: .day, value: -Self.keepDays, to: now()) ?? now())
        days = days.filter { $0.key >= oldest } // yyyy-MM-dd sorts chronologically
        defaults.set(try? JSONEncoder().encode(days), forKey: Self.daysKey)
    }

    private func key(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
