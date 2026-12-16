// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import SwiftUI

/// reader.js `{type:'select', sel, rect}`: the page is the book's, so everything in it is untrusted.
struct SelectionEvent: Decodable {
    struct Rect: Decodable { var x, y, w, h: Double }
    var sel: ReaderSelection?
    var rect: Rect?

    static let maxText = 2000, maxContext = 1200, maxAnchor = 256

    /// The selection to show the sheet for; nil for a collapsed selection, malformed JSON, a non-finite rect or
    /// bad anchors. Over-long text is cut, not rejected.
    static func decode(_ body: String) -> ReaderSelection? {
        guard let e = try? JSONDecoder().decode(SelectionEvent.self, from: Data(body.utf8)), var s = e.sel else { return nil }
        if let r = e.rect, ![r.x, r.y, r.w, r.h].allSatisfy(\.isFinite) { return nil }
        guard s.start.count <= maxAnchor, s.end.count <= maxAnchor else { return nil }
        s.text = String(s.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxText))
        s.context = s.context.map { String($0.prefix(maxContext)) }
        return s.text.isEmpty ? nil : s
    }
}

extension ReaderSelection: Identifiable {
    var id: String { "\(spineIndex)|\(start)|\(end)" }

    var words: Int { text.split(whereSeparator: \.isWhitespace).count }

    /// The sentence the selection sits in, cut out of `context` (the selection itself when it isn't found there).
    /// ponytail: splits at . ! ? … only, so "Dr. Watson" ends a sentence early; use NLTokenizer(.sentence) if it matters.
    var sentence: String {
        let t = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let context, let r = context.range(of: t) else { return t }
        let ends: Set<Character> = [".", "!", "?", "…"]
        var lo = r.lowerBound
        while lo > context.startIndex {
            let p = context.index(before: lo)
            if ends.contains(context[p]) { break }
            lo = p
        }
        var hi = r.upperBound
        while hi < context.endIndex {
            let c = context[hi]
            hi = context.index(after: hi)
            if ends.contains(c) { break }
        }
        return String(context[lo..<hi].trimmingCharacters(in: .whitespacesAndNewlines).prefix(400))
    }
}

