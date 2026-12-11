// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

public struct SeriesMatch: Sendable, Hashable {
    public var title: String
    public var series: String
    public var index: Double
}

/// Series from store-style titles, for books whose file carries no series metadata.
public enum SeriesParser {
    /// "Ghost of the Shadowfort: The Bladeborn Saga, Book Two", "Steel Sharpens (The Eternal Ephemera, Book Two)",
    /// "X (Series #3)"; "Bladeborn Saga 0003: An Echo of Titans" only when its series is in `known` (key → name, from
    /// `canonicalNames`), and then under the known name. Omnibus ranges ("Books 1 - 4") never match.
    public static func parse(_ title: String, known: [String: String] = [:]) -> SeriesMatch? {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        if lower.contains("book") || lower.contains("#") {
            if let m = t.wholeMatch(of: /(.+?)\s*\((.+?),?\s+(?:book\s+|#)(\w+(?:\.\d+)?)\)/.ignoresCase()),
               let hit = make(m.1, m.2, m.3) { return hit }
            if let m = t.wholeMatch(of: /(.+):\s*(.+?),?\s+book\s+(\w+(?:\.\d+)?)/.ignoresCase()),
               let hit = make(m.1, m.2, m.3) { return hit }
        }
        if !known.isEmpty, t.contains(":"), let m = t.wholeMatch(of: /(.+?)\s+(\d+)\s*:\s*(.+)/), let name = known[key(String(m.1))] {
            return make(m.3, Substring(name), m.2)
        }
        return nil
    }

    private static func make(_ title: Substring, _ series: Substring, _ number: Substring) -> SeriesMatch? {
        let title = title.trimmingCharacters(in: .whitespaces), series = series.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, !series.isEmpty, let index = Double(number) ?? words[number.lowercased()], index > 0, index < 10_000 else { return nil }
        return SeriesMatch(title: title, series: series, index: index)
    }

    private static let words: [String: Double] = Dictionary(uniqueKeysWithValues: [
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen",
        "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty",
    ].enumerated().map { ($1, Double($0 + 1)) })

    /// Names that differ only by case, a leading "The" or a trailing Saga/Series/Trilogy/Cycle share a key.
    public static func key(_ name: String) -> String {
        var k = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if k.hasPrefix("the "), k.count > 4 { k.removeFirst(4) }
        for suffix in [" saga", " series", " trilogy", " cycle"] where k.hasSuffix(suffix) && k.count > suffix.count {
            k.removeLast(suffix.count)
            break
        }
        return k.trimmingCharacters(in: .whitespaces)
    }

    /// Series name → book count  ⟶  key → the name to use: the most used one, ties to the longest.
    public static func canonicalNames(_ counts: [String: Int]) -> [String: String] {
        var best: [String: (name: String, count: Int)] = [:]
        for (name, count) in counts {
            let k = key(name)
            if let b = best[k], (b.count, b.name.count, name) >= (count, name.count, b.name) { continue }
            best[k] = (name, count)
        }
        return best.mapValues(\.name)
    }
}
