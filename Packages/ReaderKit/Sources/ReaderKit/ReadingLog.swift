// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Observation

/// The daily reading goal. Reading time itself lives in the library DB (`readingDay`, synced per device).
@MainActor @Observable public final class ReadingLog {
    public static let shared = ReadingLog()

    public static let goalChoices = [10, 15, 20, 30, 45, 60]
    private static let daysKey = "readingLog.days"
    private static let goalKey = "readingLog.goalMinutes"

    private let defaults: UserDefaults

    public var goalMinutes: Int {
        didSet { defaults.set(goalMinutes, forKey: Self.goalKey) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let goal = defaults.integer(forKey: Self.goalKey)
        goalMinutes = goal > 0 ? goal : 30
    }

    /// Per-day seconds older builds kept here (`yyyy-MM-dd` → seconds), for a one-time move into the library.
    public var legacyDays: [String: Int] {
        defaults.data(forKey: Self.daysKey).flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:]
    }

    /// Called once the legacy days are safely in the library, so they can never be imported (and counted) twice.
    public func clearLegacyDays() { defaults.removeObject(forKey: Self.daysKey) }
}
