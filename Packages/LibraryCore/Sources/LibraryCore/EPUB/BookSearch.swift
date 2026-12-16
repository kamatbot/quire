// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Synchronization

public enum BookSearch {
    public struct Hit: Sendable, Hashable, Identifiable {
        public let spineIndex: Int
        public let occurrence: Int
        public let snippet: String
        public let matchRange: Range<String.Index>

        public var id: String { "\(spineIndex):\(occurrence)" }

        public init(spineIndex: Int, occurrence: Int, snippet: String, matchRange: Range<String.Index>) {
            self.spineIndex = spineIndex
            self.occurrence = occurrence
            self.snippet = snippet
            self.matchRange = matchRange
        }
    }

    public static let limit = 500
    private static let contextChars = 40

    /// Case- and diacritic-insensitive search across spine chapters. Queries shorter than 2 characters return nothing.
    public static func search(_ query: String, in chapters: [String], limit: Int = limit) -> [Hit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2, limit > 0 else { return [] }

        // The case/diacritic-folding search is slow (~100 ns a character), so chapters go several at a time, in
        // spine order, and results are taken in order: the same hits as one chapter after another.
        let batch = 2 * ProcessInfo.processInfo.activeProcessorCount
        var hits: [Hit] = []
        for start in stride(from: 0, to: chapters.count, by: batch) {
            if Task.isCancelled { return [] } // the caller discards a cancelled search
            let end = min(start + batch, chapters.count)
            let found = Mutex([[Range<String.Index>]](repeating: [], count: end - start))
            let remaining = limit - hits.count
            DispatchQueue.concurrentPerform(iterations: end - start) { k in
                let text = chapters[start + k]
                var matches: [Range<String.Index>] = []
                var cursor = text.startIndex
                while cursor < text.endIndex, matches.count < remaining,
                      let range = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: cursor..<text.endIndex),
                      !range.isEmpty {
                    matches.append(range)
                    cursor = range.upperBound
                }
                found.withLock { $0[k] = matches }
            }
            // Common words can fill the entire result list in one chapter. Only format the
            // snippets that survive the global limit, keeping the original chapter offsets.
            for (k, ranges) in found.withLock({ $0 }).enumerated() {
                if Task.isCancelled { return [] }
                for (occurrence, range) in ranges.enumerated() {
                    let (snippet, matchRange) = makeSnippet(in: chapters[start + k], match: range)
                    hits.append(Hit(spineIndex: start + k, occurrence: occurrence, snippet: snippet, matchRange: matchRange))
                    if hits.count == limit { return hits }
                }
            }
        }
        return hits
    }

    private static func makeSnippet(in text: String, match: Range<String.Index>) -> (String, Range<String.Index>) {
        var lo = text.index(match.lowerBound, offsetBy: -contextChars, limitedBy: text.startIndex) ?? text.startIndex
        var hi = text.index(match.upperBound, offsetBy: contextChars, limitedBy: text.endIndex) ?? text.endIndex

        if lo > text.startIndex, !text[text.index(before: lo)].isWhitespace,
           let ws = text[lo..<match.lowerBound].firstIndex(where: \.isWhitespace) {
            lo = ws
        }
        if hi < text.endIndex, !text[hi].isWhitespace,
           let ws = text[match.upperBound..<hi].lastIndex(where: \.isWhitespace) {
            hi = ws
        }

        var before = collapseWhitespace(text[lo..<match.lowerBound])
        if before.hasPrefix(" ") { before.removeFirst() }
        let matched = collapseWhitespace(text[match])
        var after = collapseWhitespace(text[match.upperBound..<hi])
        if after.hasSuffix(" ") { after.removeLast() }

        let prefix = (lo > text.startIndex ? "…" : "") + before
        let suffix = after + (hi < text.endIndex ? "…" : "")
        let snippet = prefix + matched + suffix
        let start = snippet.utf8.index(snippet.startIndex, offsetBy: prefix.utf8.count)
        let end = snippet.utf8.index(start, offsetBy: matched.utf8.count)
        return (snippet, start..<end)
    }

    private static func collapseWhitespace(_ sub: Substring) -> String {
        var out = ""
        out.reserveCapacity(sub.utf8.count)
        var inSpace = false
        for ch in sub {
            if ch.isWhitespace {
                if !inSpace { out.append(" "); inSpace = true }
            } else {
                out.append(ch)
                inSpace = false
            }
        }
        return out
    }
}
