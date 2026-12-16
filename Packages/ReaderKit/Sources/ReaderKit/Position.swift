// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import AppKit

/// Saved reading position. For EPUB: spine item + progression inside it + text anchor
/// (`<child-index path from body>:<char offset>`). For PDF: `spineIndex` is the page index.
struct Locator: Codable, Equatable, Sendable {
    var spineIndex: Int
    var progression: Double
    var anchor: String?

    /// Locators come from the DB and from other devices via sync: treat as untrusted.
    static func decode(_ json: String?, spineCount: Int) -> Locator? {
        guard let json, json.utf8.count < 4096,
              var l = try? JSONDecoder().decode(Locator.self, from: Data(json.utf8)),
              spineCount > 0 else { return nil }
        l.spineIndex = min(max(l.spineIndex, 0), spineCount - 1)
        l.progression = l.progression.isFinite ? min(max(l.progression, 0), 1) : 0
        if let a = l.anchor, a.count > 512 || a.contains(where: { !"0123456789/:".contains($0) }) { l.anchor = nil }
        return l
    }

    var json: String { String(decoding: try! JSONEncoder().encode(self), as: UTF8.self) }
}

enum Progress {
    /// Overall progress through the book, weighting each spine item by its uncompressed length.
    static func overall(lengths: [Int64], spineIndex: Int, progression: Double) -> Double {
        guard lengths.indices.contains(spineIndex) else { return 0 }
        let total = lengths.reduce(0) { $0 + max($1, 1) }
        let before = lengths[..<spineIndex].reduce(0) { $0 + max($1, 1) }
        return min(1, (Double(before) + progression * Double(max(lengths[spineIndex], 1))) / Double(total))
    }

    /// Inverse of `overall`: which spine item and progression a scrubber value lands on.
    static func locate(lengths: [Int64], progress: Double) -> (spineIndex: Int, progression: Double) {
        let total = Double(lengths.reduce(0) { $0 + max($1, 1) })
        var target = min(max(progress, 0), 1) * total
        for (i, l) in lengths.enumerated() {
            let len = Double(max(l, 1))
            if target <= len || i == lengths.count - 1 { return (i, min(1, target / len)) }
            target -= len
        }
        return (0, 0)
    }

    // ponytail: ~7 bytes of XHTML per word at 250 wpm; per-user reading speed when there is reading-time data.
    static func timeLeft(lengths: [Int64], progress: Double) -> String {
        let bytes = Double(lengths.reduce(0, +)) * (1 - progress)
        let minutes = Int((bytes / 7 / 250).rounded(.up))
        if minutes >= 60 { return "\(Int((Double(minutes) / 60).rounded())) h left" }
        return minutes <= 1 ? "1 min left" : "\(minutes) min left"
    }
}

/// Debounced writes of the reading position; `flush()` on close/background, `flushBlocking()` on app quit.
/// Each write wakes every live database observer (sidebar counts, sync push), so writes are rare: 10 s after the last
/// move, and always when the reader closes, goes inactive/background, or the Mac app quits.
@MainActor final class PositionSaver {
    let library: Library
    let bookId: String
    private let debounce: Duration
    private var pending: (locator: Locator, progress: Double)?
    private var task: Task<Void, Never>?
    /// The latest write; each one waits for the one before, so saves land in order.
    private var writing: Task<Void, Never>?
    private var quitObserver: (any NSObjectProtocol)?

    init(library: Library, bookId: String, debounce: Duration = .seconds(10)) {
        self.library = library
        self.bookId = bookId
        self.debounce = debounce
        // Cmd-Q ends the process right after this notification: no onDisappear, no time for an async write.
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushBlocking() }
        }
    }

    isolated deinit {
        quitObserver.map(NotificationCenter.default.removeObserver)
    }

    func schedule(_ locator: Locator, progress: Double) {
        pending = (locator, progress) // encoded at write time, not per page turn
        task?.cancel()
        task = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            self.task = nil // flush() cancels `task`; cancelling ourselves here would abort the write
            await self.flush()
        }
    }

    /// Returns once everything scheduled so far is saved. The write runs in its own task, so a cancelled caller
    /// (a view going away) cannot abort it.
    func flush() async {
        task?.cancel()
        task = nil
        let previous = writing, p = pending
        pending = nil
        let write = Task { [library, bookId] in
            await previous?.value
            if let p { _ = try? await library.setReadingState(bookId, locator: p.locator.json, progress: p.progress) }
        }
        writing = write
        await write.value
    }

    /// For app quit only: blocks the main thread (at most 2 s) until the pending position is written.
    private func flushBlocking() {
        task?.cancel()
        task = nil
        let previous = writing, p = pending
        pending = nil
        guard let p else { return }
        let done = DispatchSemaphore(value: 0)
        let json = p.locator.json
        // Detached: a task inheriting the main actor could never run while the main thread waits here.
        Task.detached { [library, bookId] in
            await previous?.value
            _ = try? await library.setReadingState(bookId, locator: json, progress: p.progress)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }
}
