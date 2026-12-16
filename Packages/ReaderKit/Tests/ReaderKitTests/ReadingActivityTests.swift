// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import ReaderKit

@Suite struct ReadingActivityTests {
    @Test func pagesRenewActivityAndIdleTimeIsBounded() throws {
        var clock = ReadingActivityClock()
        let now = Date()
        #expect(clock.update(nil, at: now) == nil)
        #expect(clock.update(.init(bookId: "a"), at: now) == nil)
        #expect(clock.update(.init(bookId: "a", page: 0.2), at: now + 100) == nil)
        let previousResult = clock.update(.init(bookId: "a", page: 0.3), at: now + 1000)
        let previous = try #require(previousResult)
        #expect(previous.seconds == 400)
        #expect(clock.update(nil, at: now + 1010)?.seconds == 10)
        #expect(clock.update(nil, at: now + 1020) == nil)
    }

    @Test func modeChangesAndInterruptionsKeepTheOriginalBook() throws {
        var clock = ReadingActivityClock()
        let now = Date()
        #expect(clock.update(.init(bookId: "a"), at: now) == nil)
        let readResult = clock.update(.init(bookId: "a", listening: true), at: now + 30)
        let read = try #require(readResult)
        #expect(read.seconds == 30 && !read.listening)
        #expect(clock.idleDeadline == nil)
        let audioResult = clock.update(.init(bookId: "b"), at: now + 650)
        let audio = try #require(audioResult)
        #expect(audio.seconds == 620 && audio.listening && audio.bookId == "a")
        #expect(clock.update(nil, at: now + 670)?.bookId == "b")
    }
}
