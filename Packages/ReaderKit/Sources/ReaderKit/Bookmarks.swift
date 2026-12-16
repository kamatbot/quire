// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore

/// A bookmark as the contents sheet lists it.
struct Bookmark: Identifiable, Equatable {
    let id: String
    let text: String
    let chapter: String
    let locator: Locator
}

extension EPUBReaderModel {
    /// Bookmarks in reading order. Locators come from the DB and other devices: decoded defensively, bad ones dropped.
    func computeBookmarks() -> [Bookmark] {
        annotations.compactMap { a -> Bookmark? in
            guard a.type == "bookmark", let l = Locator.decode(a.locator, spineCount: manifest.spine.count) else { return nil }
            return Bookmark(id: a.id, text: (a.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                            chapter: chapterTitle(forSpine: l.spineIndex) ?? "Chapter \(l.spineIndex + 1)", locator: l)
        }
        .sorted { ($0.locator.spineIndex, $0.locator.progression) < ($1.locator.spineIndex, $1.locator.progression) }
    }

    /// Removes the bookmark(s) on this page, or adds one at the page's first text. Returns whether it took.
    @discardableResult
    func toggleBookmark() async -> Bool {
        guard isReady else { return false }
        var ok = true
        if pageBookmarks.isEmpty {
            let text = position.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            ok = (try? await library.addBookmark(bookId: bookId, locator: locator.json, text: String(text.prefix(80)))) != nil
        } else {
            for id in pageBookmarks { if (try? await library.deleteAnnotation(id)) == nil { ok = false } }
        }
        await loadAnnotations()
        return ok
    }

    func go(to bookmark: Bookmark) async {
        let l = bookmark.locator
        await load(l.spineIndex, l.anchor.map { .anchor($0, fallback: l.progression) } ?? .progression(l.progression))
    }

    /// Which bookmarks of this chapter are on the page now (asked of the page itself, so it follows reflow).
    func refreshPageBookmarks() async {
        guard isReady else { return }
        let (spine, snapshot) = (spineIndex, position)
        let candidates = bookmarks.filter { $0.locator.spineIndex == spine && $0.locator.anchor != nil }
        var visible: [String] = []
        if !candidates.isEmpty,
           let json = await call("return JSON.stringify(list.map(a => Reader.isVisible(a)))", ["list": candidates.map { $0.locator.anchor! }]),
           let flags = try? JSONDecoder().decode([Bool].self, from: Data(json.utf8)), flags.count == candidates.count {
            visible = zip(candidates, flags).filter(\.1).map(\.0.id)
        }
        guard spineIndex == spine, position == snapshot, visible != pageBookmarks else { return } // stale answer or no change
        pageBookmarks = visible
    }
}
