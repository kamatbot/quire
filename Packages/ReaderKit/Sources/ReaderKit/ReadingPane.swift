// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import ImageIO
import SwiftUI

extension ReadText {
    /// The last `count` sentences of the last non-empty element of `read` (what the reader just finished), whitespace
    /// collapsed; "" when nothing has been read. Pure: the reading pane shows it as "Where you left off".
    static func leftOff(_ read: [String], count: Int = 2) -> String {
        guard let text = read.last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return "" }
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: [.bySentences, .reverse]) { s, _, _, stop in
            guard let s = s?.split(whereSeparator: \.isWhitespace).joined(separator: " "), !s.isEmpty else { return }
            sentences.append(s)
            if sentences.count == count { stop = true }
        }
        let out = sentences.reversed().joined(separator: " ")
        // The reader stopped mid-sentence: say so rather than end on a dangling word.
        return out.isEmpty || ".!?…\"”’'".contains(out.last!) ? out : out + "…"
    }
}

