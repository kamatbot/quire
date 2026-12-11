// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import ReaderKit

/// The faster `ReadText` functions must return exactly what the straightforward versions did. Those live here.
struct CompanionEquivalenceTests {
    static func referenceWords(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map { w in
            w.count > 3 && w.hasSuffix("s") && !w.hasSuffix("ss") ? String(w.dropLast()) : String(w)
        }
    }

    static func referencePassages(for question: String, in chapters: [String], budget: Int, passageChars: Int = 700) -> [String] {
        let terms = Set(referenceWords(question).filter { !ReadText.stopwords.contains($0) })
        guard !terms.isEmpty else { return [] }
        var scored: [(order: Int, score: Double, text: String)] = []
        for chapter in chapters {
            for p in ReadText.chunk(chapter, maxChars: passageChars) {
                let w = referenceWords(p)
                let present = Set(w).intersection(terms)
                guard !present.isEmpty else { continue }
                let hits = w.filter(terms.contains).count
                scored.append((scored.count, Double(present.count) + Double(hits) / Double(w.count + 1), p))
            }
        }
        var used = 0
        var picked: [(order: Int, score: Double, text: String)] = []
        for s in scored.sorted(by: { $0.score > $1.score }) where used + s.text.count <= budget {
            picked.append(s)
            used += s.text.count
        }
        return picked.sorted { $0.order < $1.order }.map(\.text)
    }

    static func referenceMentions(of name: String, in chapters: [String], budget: Int, first: Int = 3, last: Int = 6,
                                  radius: Int = 300) -> [String] {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !needle.isEmpty else { return [] }
        var windows: [String] = []
        for chapter in chapters {
            var lastEnd = chapter.startIndex
            var from = chapter.startIndex
            while let r = chapter.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: from..<chapter.endIndex) {
                from = r.upperBound
                guard r.lowerBound >= lastEnd else { continue }
                var lo = chapter.index(r.lowerBound, offsetBy: -radius, limitedBy: chapter.startIndex) ?? chapter.startIndex
                var hi = chapter.index(r.upperBound, offsetBy: radius, limitedBy: chapter.endIndex) ?? chapter.endIndex
                if lo > chapter.startIndex, let s = chapter[lo...].firstIndex(where: \.isWhitespace), s < r.lowerBound { lo = s }
                if hi < chapter.endIndex, let e = chapter[..<hi].lastIndex(where: \.isWhitespace), e > r.upperBound { hi = e }
                windows.append(chapter[lo..<hi].trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " "))
                lastEnd = hi
            }
        }
        let indices = windows.count <= first + last ? Array(windows.indices)
            : Array(windows.indices.prefix(first)) + Array(windows.indices.suffix(last))
        var keep = indices
        while keep.map({ windows[$0].count }).reduce(0, +) > budget, keep.count > 1 {
            keep.remove(at: min(first, keep.count - 1))
        }
        return keep.map { windows[$0] }.filter { $0.count <= budget }
    }

    static func referenceCandidateNames(in text: String, limit: Int = 6) -> [String] {
        let closers = CharacterSet(charactersIn: "”\"’')]»")
        var runs: [[String]] = [], run: [String] = [], midSentence = Set<String>()
        func flush() { if !run.isEmpty { runs.append(run); run = [] } }
        for line in text.split(whereSeparator: \.isNewline) {
            var sentenceStart = true
            for raw in line.split(whereSeparator: \.isWhitespace) {
                if raw.first.map({ !$0.isLetter }) ?? false { flush(); sentenceStart = true }
                var w = raw.trimmingCharacters(in: CharacterSet.letters.inverted)
                if let a = w.lastIndex(where: { $0 == "'" || $0 == "’" }), w[w.index(after: a)...].allSatisfy(\.isLowercase) {
                    w = String(w[..<a])
                }
                if w.count > 1, w.first!.isUppercase, w.contains(where: \.isLowercase) {
                    run.append(w)
                    if !sentenceStart { midSentence.insert(w) }
                } else { flush() }
                if raw.last.map({ !$0.isLetter }) ?? false { flush() }
                sentenceStart = raw.trimmingCharacters(in: closers).last.map { ".!?…".contains($0) } ?? false
            }
            flush()
        }
        var counts: [String: Int] = [:]
        for r in runs {
            var r = r[...]
            while let f = r.first, ReadText.capitalStopwords.contains(f.lowercased()) || !midSentence.contains(f) { r = r.dropFirst() }
            while let l = r.last, ReadText.capitalStopwords.contains(l.lowercased()) { r = r.dropLast() }
            if !r.isEmpty { counts[r.joined(separator: " "), default: 0] += 1 }
        }
        for w in counts.keys.sorted() where !w.contains(" ") {
            guard let n = counts[w], let p = counts.keys.filter({ $0.split(separator: " ").count > 1 && $0.split(separator: " ").contains(Substring(w)) })
                .max(by: { (counts[$0]!, $0) < (counts[$1]!, $1) }), let pn = counts[p] else { continue }
            if pn > n { counts[p] = pn + n; counts[w] = nil } else { counts[w] = n + pn; counts[p] = nil }
        }
        return counts.filter { $0.value >= 3 }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(limit).map(\.key)
    }

    /// A book of chapters in several scripts: curly quotes and dashes, CRLF, no-break spaces, decomposed accents,
    /// names at chapter starts and ends, a name repeated inside one window.
    static let book: [String] = {
        let pieces = [
            "Master Vaelen spoke to Kael near Thornwick harbor.", "“Kael,” said Wu Qiming, “the lamps are out.”",
            "The lighthouse keeper’s lamps went dark. Lady Isolde watched.", "Sir Bors and Sir Bors’s squire rode on—Kael followed.",
            "Мастер Ваэлен говорил с Каэлем. 日本語のテキスト、ケイル。", "Zoë met José at the café; Zoe\u{301} smiled.",
            "He said: (Kael) and ‘Thornwick’ and Master\u{a0}Vaelen!", "Dr. Vale and Mrs. Vale. Vaelen. The end.\r\nNext line\u{2028}Kael again.",
            "winter rivers flow; the river’s ice, glass, class, bus, buses", "I’m sure O’Brien and Kael’s sword.",
        ]
        return (0..<30).map { c in
            (0..<25).map { p in pieces[(c * 3 + p * 7) % pieces.count] }.joined(separator: p(c)) + (c % 4 == 0 ? " Kael" : "")
        }
    }()
    private static func p(_ c: Int) -> String { c % 3 == 0 ? "\n" : " " }

    @Test func wordsMatch() {
        for s in Self.book + ["", "  ", "Ünïcode ÇA", "ß ǅ ǆ ﬁne ١٢٣ x²", "it's 3rd-place; e\u{301}cole", "1\u{20E3} 😀 a\u{200D}b"] {
            #expect(ReadText.words(s) == Self.referenceWords(s))
        }
    }

    @Test func passagesMatch() {
        for q in ["Why did the lamps go dark?", "Who is Kael near Thornwick?", "winter river", "buses and glass", "Зачем Мастер Ваэлен", "café José", "日本語"] {
            for budget in [300, 2000, 20_000] {
                #expect(ReadText.passages(for: q, in: Self.book, budget: budget) == Self.referencePassages(for: q, in: Self.book, budget: budget), "\(q) \(budget)")
            }
        }
    }

    @Test func mentionsMatch() {
        for name in ["Kael", "kael", "Vaelen", "Zoë", "Zoe", "Sir Bors", "Ваэлен", "日本語", "Nobody", "Isolde", "Wu Qiming", "."] {
            for (f, l, r, b) in [(3, 6, 300, 3000), (2, 3, 20, 10_000), (0, 4, 50, 800), (3, 0, 50, 800), (1, 1, 10, 100), (50, 50, 300, 100_000), (0, 0, 10, 50)] {
                #expect(ReadText.mentions(of: name, in: Self.book, budget: b, first: f, last: l, radius: r)
                        == Self.referenceMentions(of: name, in: Self.book, budget: b, first: f, last: l, radius: r), "\(name) \(f) \(l)")
            }
            #expect(ReadText.mentions(of: name, in: [], budget: 100) == [])
            #expect(ReadText.mentions(of: name, in: [Self.book[0]], budget: 5000) == Self.referenceMentions(of: name, in: [Self.book[0]], budget: 5000))
        }
    }

    @Test func candidateNamesMatch() {
        let text = Self.book.joined(separator: "\n")
        for t in [text, String(text.prefix(5000)), Self.book[1], "", "Kael Kael Kael. Kael\tKael\u{85}Kael “Kael” (Kael)",
                  (0..<200).map { "The lord House\($0) met Captain Name\($0) at City\($0) while House\($0) spoke to Master Name\($0)." }.joined(separator: "\n")] {
            for limit in [1, 6, 40] {
                #expect(ReadText.candidateNames(in: t, limit: limit) == Self.referenceCandidateNames(in: t, limit: limit))
            }
        }
        #expect(!ReadText.candidateNames(in: text).isEmpty)
    }
}
