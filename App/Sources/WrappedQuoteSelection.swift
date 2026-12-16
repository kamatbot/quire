// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore

/// Changing or removing a passage also withdraws consent to put it on the exported image.
struct WrappedQuoteSelection {
    var enabled = false {
        didSet { if !enabled { selectedID = nil } }
    }
    var selectedID: String? {
        didSet { if selectedID != oldValue { includeInImage = false } }
    }
    var includeInImage = false

    /// Keeps whole graphemes within `limit` UTF-16 units and ends with an ellipsis when it cuts.
    static func excerpt(_ text: String, limit: Int = 280) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.utf16.count > limit else { return clean }
        var result = ""
        var available = limit - 1
        for character in clean {
            let units = character.utf16.count
            guard units <= available else { break }
            result.append(character)
            available -= units
        }
        return result + "…"
    }

    func passage(in highlights: [LibraryAnnotation]) -> LibraryAnnotation? {
        guard enabled, let selectedID else { return nil }
        return highlights.first { $0.id == selectedID && $0.type == AnnotationType.highlight.rawValue }
    }
}
