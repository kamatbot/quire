// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import ReaderKit

@MainActor struct ReadingLogTests {
    @Test func goalPersistsAndLegacyDaysDrainOnce() throws {
        let suite = UserDefaults(suiteName: "ReadingLogTests-\(UUID().uuidString)")!
        let a = ReadingLog(defaults: suite)
        #expect(a.goalMinutes == 30 && a.legacyDays.isEmpty)
        a.goalMinutes = 15
        suite.set(try JSONEncoder().encode(["2026-12-09": 900]), forKey: "readingLog.days")
        let b = ReadingLog(defaults: suite)
        #expect(b.goalMinutes == 15 && b.legacyDays == ["2026-12-09": 900])
        b.clearLegacyDays()
        #expect(ReadingLog(defaults: suite).legacyDays.isEmpty)
    }
}
