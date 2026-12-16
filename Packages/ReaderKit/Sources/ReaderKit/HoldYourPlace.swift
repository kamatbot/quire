// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Observation
import SwiftUI

import AppKit

// MARK: - Return Token & Preview Cursor

/// Immutable snapshot of the reader's true held position captured once the page is ready.
struct ReturnToken: Equatable, Sendable {
    let bookId: String
    let spineIndex: Int
    let progression: Double
    let anchor: String?
    let progress: Double
    let chapterTitle: String?
    let chapterCount: Int
    let capturedAt: Date

    init(bookId: String, spineIndex: Int, progression: Double, anchor: String?, progress: Double,
         chapterTitle: String?, chapterCount: Int, capturedAt: Date = .now) {
        self.bookId = bookId
        self.spineIndex = max(0, spineIndex)
        self.progression = progression.isFinite ? min(max(progression, 0), 1) : 0
        self.anchor = anchor
        self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
        self.chapterTitle = chapterTitle
        self.chapterCount = max(1, chapterCount)
        self.capturedAt = capturedAt
    }

    var boundary: PreviewCursor {
        PreviewCursor(spineIndex: spineIndex, progression: progression)
    }

    var heldPercent: Int {
        Int((progress * 100).rounded())
    }
}

/// Separate read-only cursor used exclusively for the look-back preview, strictly clamped `<= token.boundary`.
struct PreviewCursor: Comparable, Hashable, Sendable {
    var spineIndex: Int
    var progression: Double

    init(spineIndex: Int, progression: Double) {
        self.spineIndex = max(0, spineIndex)
        self.progression = progression.isFinite ? min(max(progression, 0), 1) : 0
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.spineIndex != rhs.spineIndex { return lhs.spineIndex < rhs.spineIndex }
        return lhs.progression < rhs.progression
    }

    func clamped(to boundary: PreviewCursor) -> PreviewCursor {
        if spineIndex > boundary.spineIndex { return boundary }
        if spineIndex == boundary.spineIndex && progression > boundary.progression {
            return PreviewCursor(spineIndex: spineIndex, progression: boundary.progression)
        }
        return self
    }

    func clamped(to token: ReturnToken) -> PreviewCursor {
        clamped(to: token.boundary)
    }
}

/// The three synchronized lenses sharing one `PreviewCursor`.
enum LookBackLens: String, CaseIterable, Identifiable, Sendable {
    case story = "Story"
    case people = "People"
    case places = "Places"

    var id: Self { self }
}

// MARK: - Anchor Comparison & Moment Strip

/// Parses and compares `reader.js` DOM text anchors (`<child index path>:<char offset>`) in document order.
enum PreviewAnchor {
    static func parse(_ anchor: String) -> (path: [Int], offset: Int)? {
        let parts = anchor.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let offset = Int(parts[1]), offset >= 0 else { return nil }
        if parts[0].isEmpty { return ([], offset) }
        var path: [Int] = []
        for seg in parts[0].split(separator: "/", omittingEmptySubsequences: false) {
            guard let value = Int(seg), value >= 0 else { return nil }
            path.append(value)
        }
        return (path, offset)
    }

    /// True when `lhs` is at or before `rhs` in source order.
    static func isAtOrBefore(_ lhs: String, _ rhs: String) -> Bool {
        guard let a = parse(lhs), let b = parse(rhs) else { return false }
        if a.path != b.path { return a.path.lexicographicallyPrecedes(b.path) }
        return a.offset <= b.offset
    }
}

/// One meaningful stop along `0...token.boundary` in the look-back scrubber.
struct MomentStop: Identifiable, Equatable, Sendable {
    enum Kind: Int, Comparable, Sendable {
        case start = 0
        case chapter = 1
        case highlight = 2
        case boundary = 3

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let id: String
    let cursor: PreviewCursor
    let overallProgress: Double
    let label: String
    let shortLabel: String
    let detail: String?
    let kind: Kind
    let highlightText: String?
}

enum MomentStopBuilder {
    /// Builds up to `maxStops` (4–6) meaningful stops across `0...token.boundary` from real anchors:
    /// saved highlights/notes/bookmarks, TOC chapter starts, and the `"Held at XX%"` endpoint.
    static func build(
        token: ReturnToken,
        lengths: [Int64],
        tocRows: [TOCRow],
        annotations: [Annotation],
        maxStops: Int = 6
    ) -> [MomentStop] {
        let cap = max(2, maxStops)
        let effectiveLengths = lengths.isEmpty ? Array(repeating: Int64(1), count: token.chapterCount) : lengths
        let boundary = token.boundary

        func progress(for cursor: PreviewCursor) -> Double {
            Progress.overall(lengths: effectiveLengths, spineIndex: cursor.spineIndex, progression: cursor.progression)
        }

        func chapterName(forSpine spine: Int) -> String {
            if let row = tocRows.last(where: { ($0.spineIndex ?? .max) <= spine }), !row.title.isEmpty {
                return row.title
            }
            return "Chapter \(spine + 1)"
        }

        var candidates: [MomentStop] = []

        // 1. Always include the held boundary endpoint.
        let heldLabel = "Held at \(token.heldPercent)%"
        candidates.append(MomentStop(
            id: "boundary",
            cursor: boundary,
            overallProgress: progress(for: boundary),
            label: heldLabel,
            shortLabel: heldLabel,
            detail: token.chapterTitle ?? chapterName(forSpine: token.spineIndex),
            kind: .boundary,
            highlightText: nil
        ))

        // 2. Real TOC chapter starts strictly <= boundary (skipping current spine start if progression <= 0.02).
        var seenSpines = Set<Int>()
        for row in tocRows {
            guard let spine = row.spineIndex, spine >= 0, spine <= token.spineIndex, seenSpines.insert(spine).inserted else {
                continue
            }
            if spine == token.spineIndex && token.progression <= 0.02 { continue }
            let cursor = PreviewCursor(spineIndex: spine, progression: 0).clamped(to: boundary)
            let title = row.title.isEmpty ? "Chapter \(spine + 1)" : row.title
            candidates.append(MomentStop(
                id: "toc-\(spine)",
                cursor: cursor,
                overallProgress: progress(for: cursor),
                label: title,
                shortLabel: title,
                detail: nil,
                kind: .chapter,
                highlightText: nil
            ))
        }

        // 3. Real saved bookmarks strictly <= boundary.
        // Highlights/notes are not stops: their locator has no position inside the chapter, only an anchor, so any
        // progression would be a guess. ponytail: bookmarks only, add them back once a highlight's progression is known.
        for a in annotations {
            switch a.type {
            case "bookmark":
                guard let loc = Locator.decode(a.locator, spineCount: max(token.chapterCount, 1)) else { continue }
                let cursor = PreviewCursor(spineIndex: loc.spineIndex, progression: loc.progression)
                guard cursor <= boundary else { continue }
                if loc.spineIndex == token.spineIndex, let aAnchor = loc.anchor, let bAnchor = token.anchor,
                   !PreviewAnchor.isAtOrBefore(aAnchor, bAnchor) {
                    continue
                }
                let ch = chapterName(forSpine: loc.spineIndex)
                let snippet = cleanSnippet(a.text)
                candidates.append(MomentStop(
                    id: "ann-\(a.id)",
                    cursor: cursor,
                    overallProgress: progress(for: cursor),
                    label: "Bookmark · \(ch)",
                    shortLabel: "Bookmark · \(ch)",
                    detail: snippet,
                    kind: .highlight,
                    highlightText: snippet
                ))
            default:
                continue
            }
        }

        // 4. Anchor the start of the book if we are past the beginning and no stop is already at (0, 0).
        let zero = PreviewCursor(spineIndex: 0, progression: 0)
        if boundary > zero && !candidates.contains(where: { $0.cursor == zero }) {
            let startTitle = chapterName(forSpine: 0)
            candidates.append(MomentStop(
                id: "start-0",
                cursor: zero,
                overallProgress: 0,
                label: startTitle,
                shortLabel: startTitle,
                detail: nil,
                kind: .start,
                highlightText: nil
            ))
        }

        // Sort ascending by source cursor, breaking ties by priority descending.
        candidates.sort {
            if $0.cursor != $1.cursor { return $0.cursor < $1.cursor }
            return $0.kind > $1.kind
        }

        // Deduplicate stops that sit on nearly the same spot (prefer higher kind priority).
        let span = max(progress(for: boundary), 0.05)
        let closeGap = max(0.015, span * 0.03)
        var deduped: [MomentStop] = []
        for stop in candidates {
            if let last = deduped.last,
               (last.cursor == stop.cursor || abs(last.overallProgress - stop.overallProgress) < closeGap) {
                if stop.kind > last.kind {
                    deduped[deduped.count - 1] = stop
                }
            } else {
                deduped.append(stop)
            }
        }

        // Cluster / thin interior stops until count <= cap, always keeping boundary and prioritizing highlights/start.
        while deduped.count > cap {
            guard deduped.count >= 3 else { break }
            var dropIndex = 1
            var worstScore = Double.infinity
            for i in 1..<(deduped.count - 1) {
                let s = deduped[i]
                let leftGap = abs(s.overallProgress - deduped[i - 1].overallProgress)
                let rightGap = abs(deduped[i + 1].overallProgress - s.overallProgress)
                let minGap = min(leftGap, rightGap)
                // Bookmarks carry a large bonus so saved moments survive thinning over plain chapter ticks.
                let kindBonus = Double(s.kind.rawValue) * 0.25
                let score = minGap + kindBonus
                if score < worstScore {
                    worstScore = score
                    dropIndex = i
                }
            }
            deduped.remove(at: dropIndex)
        }

        return deduped
    }

    private static func cleanSnippet(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count > 96 ? String(collapsed.prefix(95)) + "…" : collapsed
    }
}

// MARK: - Verified Lens Data & Pure Filtering

struct VerifiedPerson: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let role: String
    let summary: String
    let lastAction: String
    let portraitURL: URL?
    let isFromCache: Bool
}

struct VerifiedPlace: Identifiable, Equatable, Sendable {
    let id: String
    let place: MapPlace
    let summary: String
    let lastMention: String
    let firstAppearanceOrder: Int
}

struct ChapterSummary: Equatable, Sendable {
    let chapterLabel: String
    let summary: String
}

struct StorySnapshot: Equatable, Sendable {
    let chapterLabel: String
    let excerpt: String
    let peekPassage: String
    let priorChapterSummary: ChapterSummary?
    let isAvailable: Bool
}

struct LookBackSnapshot: Equatable, Sendable {
    let bookId: String
    let requestID: UInt64
    let cursor: PreviewCursor
    let stopLabel: String
    let story: StorySnapshot
    let people: [VerifiedPerson]
    let places: [VerifiedPlace]

    var availableLenses: [LookBackLens] {
        var out: [LookBackLens] = [.story]
        if !people.isEmpty { out.append(.people) }
        if !places.isEmpty { out.append(.places) }
        return out
    }
}

enum LookBackFilter {
    /// Strict `ReadText.readSoFar` slice up to `cursor`. Never returns text past `(cursor.spineIndex, cursor.progression)`.
    static func readUpToCursor(chapters: [String], cursor: PreviewCursor) -> [String] {
        guard !chapters.isEmpty else { return [] }
        let clampedSpine = min(max(cursor.spineIndex, 0), chapters.count - 1)
        let progression = clampedSpine == cursor.spineIndex ? cursor.progression : 1.0
        return ReadText.readSoFar(chapters: chapters, spine: clampedSpine, progression: progression)
    }

    /// Word-boundary-aware check for a character or place name inside `text`.
    static func containsWholeName(_ name: String, in text: String) -> Bool {
        firstWholeNameOffset(of: name, in: text) != nil
    }

    static func firstWholeNameOffset(of name: String, in text: String) -> Int? {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return nil }
        var searchStart = text.startIndex
        while let r = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<text.endIndex) {
            let leftOK = r.lowerBound == text.startIndex || !text[text.index(before: r.lowerBound)].isLetter
            let rightOK = r.upperBound == text.endIndex || !text[r.upperBound].isLetter
            if leftOK && rightOK {
                return text.distance(from: text.startIndex, to: r.lowerBound)
            }
            searchStart = r.upperBound
        }
        return nil
    }

    static func firstOffset(of name: String, in chapters: [String]) -> Int? {
        var base = 0
        for chapter in chapters {
            if let local = firstWholeNameOffset(of: name, in: chapter) {
                return base + local
            }
            base += chapter.count + 1
        }
        return nil
    }

    static func buildStory(
        read: [String],
        cursor: PreviewCursor,
        chapterLabel: String,
        highlightSnippet: String?,
        priorChapterSummary: (spine: Int, chapterLabel: String, summary: String)?
    ) -> StorySnapshot {
        // Strictly reject any cached chapter summary that isn't strictly before `cursor.spineIndex`.
        let safeSummary: ChapterSummary? = {
            guard let s = priorChapterSummary, s.spine < cursor.spineIndex, !s.summary.isEmpty else { return nil }
            return ChapterSummary(chapterLabel: s.chapterLabel, summary: s.summary)
        }()

        let joined = read.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !joined.isEmpty else {
            return StorySnapshot(
                chapterLabel: chapterLabel,
                excerpt: "This passage isn’t available here.",
                peekPassage: "This passage isn’t available here.",
                priorChapterSummary: safeSummary,
                isAvailable: false
            )
        }

        let excerpt: String
        if let highlight = highlightSnippet, !highlight.isEmpty,
           let matched = focusedPassage(around: highlight, in: read, maxChars: 650) {
            excerpt = matched
        } else {
            excerpt = boundedTail(read, maxChars: 650)
        }
        let peek = boundedTail(read, maxChars: 1800)

        return StorySnapshot(
            chapterLabel: chapterLabel,
            excerpt: excerpt,
            peekPassage: peek,
            priorChapterSummary: safeSummary,
            isAvailable: true
        )
    }

    /// People seen so far. Cached X-Ray cards are used only when generated for a chapter strictly before the cursor's
    /// (a card cached at or past it may hold later material); otherwise names come from the read text alone.
    static func filterPeople(
        read: [String],
        cachedCards: (spine: Int, cards: [XRayCard])?,
        cursor: PreviewCursor,
        portraits: [String: URL],
        excludedPlaceNames: Set<String>
    ) -> [VerifiedPerson] {
        let readJoined = read.joined(separator: "\n")
        guard !readJoined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        var people: [VerifiedPerson] = []
        var seen = Set<String>()

        if let cached = cachedCards, cached.spine < cursor.spineIndex {
            for card in cached.cards where Companion.isPerson(card) {
                guard containsWholeName(card.name, in: readJoined), seen.insert(card.name.lowercased()).inserted else {
                    continue
                }
                let mentions = ReadText.mentions(of: card.name, in: read, budget: 480, first: 1, last: 1, radius: 140)
                people.append(VerifiedPerson(
                    id: card.name,
                    name: card.name,
                    role: card.role,
                    summary: card.summary,
                    lastAction: mentions.last ?? "",
                    portraitURL: portraits[card.name],
                    isFromCache: true
                ))
            }
        }

        if people.isEmpty {
            let excludedLower = Set(excludedPlaceNames.map { $0.lowercased() })
            for name in ReadText.candidateNames(in: readJoined, limit: 12) {
                let lower = name.lowercased()
                guard !excludedLower.contains(lower), seen.insert(lower).inserted else { continue }
                let mentions = ReadText.mentions(of: name, in: read, budget: 480, first: 1, last: 1, radius: 140)
                let lastAction = mentions.last ?? ""
                people.append(VerifiedPerson(
                    id: name,
                    name: name,
                    role: "Seen so far",
                    summary: mentions.first ?? lastAction,
                    lastAction: lastAction,
                    portraitURL: nil,
                    isFromCache: false
                ))
                if people.count >= 8 { break }
            }
        }

        return people
    }

    /// Places seen so far, from a Map cache generated for a chapter strictly before the cursor's; none otherwise.
    static func filterPlaces(
        read: [String],
        cachedPlaces: (spine: Int, places: [MapPlace])?,
        cursor: PreviewCursor
    ) -> [VerifiedPlace] {
        guard let cached = cachedPlaces, cached.spine < cursor.spineIndex, !cached.places.isEmpty else { return [] }
        let matching = cached.places.compactMap { place -> (place: MapPlace, order: Int)? in
            guard let order = firstOffset(of: place.name, in: read) else { return nil }
            return (place, order)
        }
        .sorted { $0.order < $1.order }

        let verifiedNames = Set(matching.map { $0.place.name })

        return matching.map { item in
            var p = item.place
            if !verifiedNames.contains(p.near) { p = MapPlace(name: p.name, kind: p.kind, summary: p.summary, near: "", direction: "") }
            return VerifiedPlace(
                id: p.name,
                place: p,
                summary: p.summary,
                lastMention: ReadText.mentions(of: p.name, in: read, budget: 320, first: 1, last: 1, radius: 120).last ?? "",
                firstAppearanceOrder: item.order
            )
        }
    }

    private static func focusedPassage(around needle: String, in chapters: [String], maxChars: Int) -> String? {
        let probe = String(needle.prefix(48))
        guard !probe.isEmpty else { return nil }
        for ch in chapters.reversed() {
            if let r = ch.range(of: probe, options: [.caseInsensitive, .diacriticInsensitive]) {
                let half = maxChars / 2
                var lo = ch.index(r.lowerBound, offsetBy: -half, limitedBy: ch.startIndex) ?? ch.startIndex
                var hi = ch.index(r.upperBound, offsetBy: half, limitedBy: ch.endIndex) ?? ch.endIndex
                if lo > ch.startIndex, let ws = ch[lo...].firstIndex(where: \.isWhitespace), ws < r.lowerBound { lo = ws }
                if hi < ch.endIndex, let ws = ch[..<hi].lastIndex(where: \.isWhitespace), ws > r.upperBound { hi = ws }
                let text = ch[lo..<hi].trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        return nil
    }

    private static func boundedTail(_ read: [String], maxChars: Int) -> String {
        let raw = ReadText.tail(read, chars: maxChars)
        var s = Substring(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        // Trim partial leading word if we sliced into the middle of a chapter.
        if raw.count >= maxChars, let firstSpace = s.firstIndex(where: \.isWhitespace) {
            s = String(s[firstSpace...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }
}

// MARK: - Asynchronous Look-Back Model

@MainActor @Observable
final class LookBackModel {
    typealias Loader = @Sendable (
        _ bookId: String,
        _ requestID: UInt64,
        _ stop: MomentStop,
        _ cursor: PreviewCursor
    ) async throws -> LookBackSnapshot

    let token: ReturnToken
    let bookTitle: String
    let coverData: Data?
    let stops: [MomentStop]
    var selectedStopID: String
    var selectedLens: LookBackLens = .story
    var selectedPersonID: String?
    var isPeeking = false
    private(set) var snapshot: LookBackSnapshot?
    private(set) var isLoading = false
    private(set) var requestID: UInt64 = 0

    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    var selectedStop: MomentStop {
        stops.first(where: { $0.id == selectedStopID }) ?? stops.last ?? MomentStop(
            id: "boundary",
            cursor: token.boundary,
            overallProgress: token.progress,
            label: "Held at \(token.heldPercent)%",
            shortLabel: "Held at \(token.heldPercent)%",
            detail: token.chapterTitle,
            kind: .boundary,
            highlightText: nil
        )
    }

    var selectedIndex: Int {
        stops.firstIndex(where: { $0.id == selectedStop.id }) ?? max(0, stops.count - 1)
    }

    var canStepPrevious: Bool { selectedIndex > 0 }
    var canStepNext: Bool { selectedIndex + 1 < stops.count }

    /// Creates a look-back session backed by live reader chapters and read-only Companion caches.
    convenience init(reader: EPUBReaderModel, token: ReturnToken) {
        let stops = MomentStopBuilder.build(
            token: token,
            lengths: reader.lengths,
            tocRows: reader.tocRows,
            annotations: reader.annotations
        )
        let tocRows = reader.tocRows
        let companion = Companion(bookId: token.bookId)

        self.init(
            token: token,
            bookTitle: reader.title,
            coverData: reader.coverData,
            stops: stops,
            loader: { bookId, reqID, stop, cursor in
                let chapters = await reader.chapterTexts()
                return try await Self.computeSnapshot(
                    bookId: bookId,
                    requestID: reqID,
                    stop: stop,
                    cursor: cursor,
                    chapters: chapters,
                    tocRows: tocRows,
                    companion: companion
                )
            }
        )
    }

    init(
        token: ReturnToken,
        bookTitle: String,
        coverData: Data? = nil,
        stops: [MomentStop],
        loader: @escaping Loader
    ) {
        self.token = token
        self.bookTitle = bookTitle
        self.coverData = coverData
        let initialStops = stops.isEmpty ? [
            MomentStop(
                id: "boundary",
                cursor: token.boundary,
                overallProgress: token.progress,
                label: "Held at \(token.heldPercent)%",
                shortLabel: "Held at \(token.heldPercent)%",
                detail: token.chapterTitle,
                kind: .boundary,
                highlightText: nil
            )
        ] : stops
        self.stops = initialStops
        // Start on the most recent meaningful stop before the held location if one exists, else the boundary.
        let defaultStop = initialStops.count > 1 ? initialStops[initialStops.count - 2] : initialStops[0]
        self.selectedStopID = defaultStop.id
        self.loader = loader
        refresh()
    }

    func selectStop(id: String) {
        guard stops.contains(where: { $0.id == id }), id != selectedStopID else { return }
        selectedStopID = id
        isPeeking = false
        refresh()
    }

    func stepPrevious() {
        let idx = selectedIndex
        guard idx > 0 else { return }
        selectStop(id: stops[idx - 1].id)
    }

    func stepNext() {
        let idx = selectedIndex
        guard idx + 1 < stops.count else { return }
        selectStop(id: stops[idx + 1].id)
    }

    func cancel() {
        loadTask?.cancel()
        loadTask = nil
        requestID &+= 1
        isLoading = false
        isPeeking = false
    }

    func refresh() {
        loadTask?.cancel()
        requestID &+= 1
        let myRequestID = requestID
        let myBookId = token.bookId
        let stop = selectedStop
        let clampedCursor = stop.cursor.clamped(to: token)
        isLoading = true
        // Never leave later material on screen while an earlier stop loads.
        if let shown = snapshot, clampedCursor < shown.cursor { snapshot = nil }

        let loader = self.loader
        loadTask = Task { @MainActor [weak self] in
            guard let result = try? await loader(myBookId, myRequestID, stop, clampedCursor),
                  let self,
                  self.requestID == result.requestID else {
                return // Cancelled, or a stale / out-of-order result.
            }
            self.snapshot = result
            self.isLoading = false
            if let pid = self.selectedPersonID, !result.people.contains(where: { $0.id == pid }) {
                self.selectedPersonID = nil
            }
            if !result.availableLenses.contains(self.selectedLens) {
                self.selectedLens = .story
            }
        }
    }

    /// Companion caches are read only for chapters strictly before the cursor's: a cache for the cursor's chapter or
    /// later may hold material the reader hasn't reached. Everything else is derived from the read text.
    nonisolated static func computeSnapshot(
        bookId: String,
        requestID: UInt64,
        stop: MomentStop,
        cursor: PreviewCursor,
        chapters: [String],
        tocRows: [TOCRow],
        companion: Companion
    ) async throws -> LookBackSnapshot {
        let read = LookBackFilter.readUpToCursor(chapters: chapters, cursor: cursor)
        func title(upTo spine: Int) -> String? {
            tocRows.last(where: { ($0.spineIndex ?? .max) <= spine && !$0.title.isEmpty })?.title
        }
        let chapterLabel = title(upTo: cursor.spineIndex) ?? "Chapter \(cursor.spineIndex + 1)"
        try Task.checkCancellation()

        let safeSpine = cursor.spineIndex - 1
        let prior = await companion.latestCachedChapterSummary(strictlyBefore: cursor.spineIndex).map {
            (spine: $0.spine, chapterLabel: title(upTo: $0.spine) ?? "Chapter \($0.spine + 1)", summary: $0.summary)
        }
        let story = LookBackFilter.buildStory(
            read: read,
            cursor: cursor,
            chapterLabel: chapterLabel,
            highlightSnippet: stop.highlightText,
            priorChapterSummary: prior
        )
        try Task.checkCancellation()

        let mapSnapshot = await companion.cachedMapSnapshot(upTo: safeSpine)
        let xraySnapshot = await companion.cachedXRaySnapshot(upTo: safeSpine)
        try Task.checkCancellation()

        let places = LookBackFilter.filterPlaces(read: read, cachedPlaces: mapSnapshot, cursor: cursor)
        let portraitNames = xraySnapshot?.cards.map(\.name) ?? []
        let portraits = portraitNames.isEmpty ? [:] : await companion.portraits(portraitNames)
        try Task.checkCancellation()
        let people = LookBackFilter.filterPeople(
            read: read,
            cachedCards: xraySnapshot,
            cursor: cursor,
            portraits: portraits,
            excludedPlaceNames: Set(places.map(\.place.name))
        )

        return LookBackSnapshot(
            bookId: bookId,
            requestID: requestID,
            cursor: cursor,
            stopLabel: stop.shortLabel,
            story: story,
            people: people,
            places: places
        )
    }
}

// MARK: - Copper Ribbon Icon

/// Copper bookmark ribbon icon used in the bottom reader dock and PDF chrome bar.
struct LookBackRibbonGlyph: View {
    static let copper = Color(hex: "#E88C46")

    var body: some View {
        LookBackRibbonShape()
            .fill(Self.copper)
            .overlay {
                LookBackRibbonShape()
                    .stroke(Color.white.opacity(0.35), lineWidth: 0.75)
            }
            .frame(width: 12, height: 18)
    }
}

private struct LookBackRibbonShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.midX, y: r.maxY - r.width * 0.48))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Look-Back Panel UI

extension View {
    /// Where the floating reader panels sit: the look-back panel and the Reading Companion share it, so swapping
    /// one for the other keeps the same card in the same place. Right side on the Mac, bottom on iPad (thumb reach).
    /// A Spacer, not a full-size frame: the reader's ZStack is wider than the window, and a Spacer stays inside it.
    func floatingPanelFrame() -> some View {
        HStack { Spacer(minLength: 0); frame(width: 430).frame(maxHeight: .infinity).padding(16) }
    }
}

struct LookBackPanel: View {
    @Bindable var lookBack: LookBackModel
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface
    let onOpenCompanion: (() -> Void)?
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var paperSurface: Color {
        Color(hex: ReaderSettings.Palette.mix(palette.background, palette.foreground, palette.isDark ? 0.12 : 0.06))
    }

    private var hairline: Color {
        palette.ink.opacity(palette.isDark ? 0.16 : 0.12)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(palette.isDark ? 0.42 : 0.24)
                .ignoresSafeArea()
                .onTapGesture {
                    if lookBack.isPeeking {
                        withPeekTransition { lookBack.isPeeking = false }
                    } else {
                        onDismiss()
                    }
                }
                .accessibilityHidden(true)

            panelContainer.floatingPanelFrame()
        }
        .overlay {
            Button("Close look back") {
                if lookBack.isPeeking {
                    withPeekTransition { lookBack.isPeeking = false }
                } else {
                    onDismiss()
                }
            }
            .keyboardShortcut(.escape, modifiers: [])
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }

    private var panelContainer: some View {
        ZStack {
            panelBody
                .offset(x: lookBack.isPeeking ? (reduceMotion ? 0 : -24) : 0)
                .opacity(lookBack.isPeeking ? 0 : 1)
                .allowsHitTesting(!lookBack.isPeeking)

            if lookBack.isPeeking, let snapshot = lookBack.snapshot {
                peekOverlay(snapshot)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
        .background(palette.color)
        .foregroundStyle(palette.ink)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(hairline, lineWidth: 1)
        )
        .shadow(color: .black.opacity(palette.isDark ? 0.5 : 0.2), radius: 24, y: 10)
    }

    private var panelBody: some View {
        VStack(spacing: 0) {
            pinnedHeader
            Divider().overlay(hairline)
            momentStrip
            Divider().overlay(hairline)
            lensBar
            ScrollView {
                lensContent
                    .padding(18)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: lookBack.snapshot?.requestID)
            }
            .scrollIndicators(.hidden)
            Divider().overlay(hairline)
            bottomActions
        }
    }

    // MARK: Pinned Header

    private var pinnedHeader: some View {
        HStack(spacing: 12) {
            coverThumbnail
            VStack(alignment: .leading, spacing: 3) {
                Text(lookBack.bookTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    LookBackRibbonGlyph()
                        .scaleEffect(0.75)
                        .accessibilityHidden(true)
                    Text("Place held at \(lookBack.token.heldPercent)%")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(LookBackRibbonGlyph.copper)
                    if let ch = lookBack.token.chapterTitle, !ch.isEmpty {
                        Text("· \(ch)")
                            .font(.caption)
                            .foregroundStyle(palette.ink.opacity(0.68))
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .background(paperSurface, in: .circle)
            .accessibilityLabel("Close look back")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var coverThumbnail: some View {
        if let data = lookBack.coverData, let img = platformImage(from: data) {
            img.resizable()
                .scaledToFill()
                .frame(width: 34, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(hairline, lineWidth: 0.5))
                .accessibilityHidden(true)
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(paperSurface)
                .frame(width: 34, height: 48)
                .overlay {
                    Image(systemName: "book.closed")
                        .font(.caption)
                        .foregroundStyle(palette.ink.opacity(0.5))
                }
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(hairline, lineWidth: 0.5))
                .accessibilityHidden(true)
        }
    }

    // MARK: Moment Strip

    private var momentStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button { lookBack.stepPrevious() } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .background(paperSurface, in: .circle)
                .disabled(!lookBack.canStepPrevious)
                .opacity(lookBack.canStepPrevious ? 1 : 0.35)
                .accessibilityLabel("Previous moment")

                VStack(alignment: .leading, spacing: 1) {
                    Text("As of \(lookBack.selectedStop.shortLabel)")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if let detail = lookBack.selectedStop.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(palette.ink.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button { lookBack.stepNext() } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .background(paperSurface, in: .circle)
                .disabled(!lookBack.canStepNext)
                .opacity(lookBack.canStepNext ? 1 : 0.35)
                .accessibilityLabel("Next moment")
            }

            HStack(spacing: 6) {
                ForEach(lookBack.stops) { stop in
                    let isSelected = stop.id == lookBack.selectedStop.id
                    Button { lookBack.selectStop(id: stop.id) } label: {
                        VStack(spacing: 4) {
                            Capsule()
                                .fill(isSelected ? LookBackRibbonGlyph.copper : (stop.kind == .boundary ? palette.ink.opacity(0.45) : palette.ink.opacity(0.2)))
                                .frame(height: isSelected ? 6 : 4)
                            Text(stop.kind == .boundary ? "\(lookBack.token.heldPercent)%" : stopLabelCompact(stop))
                                .font(.caption2)
                                .monospacedDigit()
                                .lineLimit(1)
                                .foregroundStyle(isSelected ? palette.ink : palette.ink.opacity(0.62))
                        }
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(stop.label)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Look-back moments")
            .accessibilityValue(lookBack.selectedStop.label)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: lookBack.stepNext()
                case .decrement: lookBack.stepPrevious()
                @unknown default: break
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(paperSurface.opacity(0.55))
    }

    private func stopLabelCompact(_ stop: MomentStop) -> String {
        switch stop.kind {
        case .highlight: return "Mark"
        case .start: return "Start"
        case .boundary: return "\(lookBack.token.heldPercent)%"
        case .chapter:
            return stop.shortLabel.replacingOccurrences(of: "Chapter ", with: "Ch ")
        }
    }

    // MARK: Lens Picker & Content

    private var lensBar: some View {
        let lenses = lookBack.snapshot?.availableLenses ?? [.story]
        return HStack(spacing: 6) {
            ForEach(lenses) { lens in
                let active = lookBack.selectedLens == lens
                Button {
                    lookBack.selectedLens = lens
                } label: {
                    Text(lens.rawValue)
                        .font(.subheadline.weight(active ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .foregroundStyle(active ? palette.ink : palette.ink.opacity(0.65))
                        .background(active ? paperSurface : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(active ? LookBackRibbonGlyph.copper.opacity(0.65) : .clear, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var lensContent: some View {
        if let snapshot = lookBack.snapshot {
            switch lookBack.selectedLens {
            case .story:
                storyLens(snapshot.story, stopLabel: snapshot.stopLabel)
            case .people:
                peopleLens(snapshot.people, stopLabel: snapshot.stopLabel)
            case .places:
                placesLens(snapshot.places, stopLabel: snapshot.stopLabel)
            }
        } else if lookBack.isLoading {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading up to \(lookBack.selectedStop.shortLabel)…")
                    .font(.subheadline)
                    .foregroundStyle(palette.ink.opacity(0.7))
            }
            .frame(maxWidth: .infinity, minHeight: 140)
        }
    }

    private func storyLens(_ story: StorySnapshot, stopLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(story.chapterLabel)
                    .font(.headline)
                Text("As of \(stopLabel) · Read-only excerpt")
                    .font(.caption)
                    .foregroundStyle(palette.ink.opacity(0.62))
            }

            if let prior = story.priorChapterSummary {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Earlier · \(prior.chapterLabel)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LookBackRibbonGlyph.copper)
                    Text(prior.summary)
                        .font(typeface.font(size: 14))
                        .lineSpacing(4)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(paperSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Text(story.excerpt)
                .font(typeface.font(size: 16))
                .lineSpacing(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(paperSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            if story.isAvailable {
                Button {
                    withPeekTransition { lookBack.isPeeking = true }
                } label: {
                    Label("Peek at page", systemImage: "book.pages")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
                .background(paperSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(hairline, lineWidth: 1)
                )
            }
        }
    }

    private func peopleLens(_ people: [VerifiedPerson], stopLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Characters seen as of \(stopLabel)")
                .font(.caption)
                .foregroundStyle(palette.ink.opacity(0.62))

            ForEach(people) { person in
                let isSelected = lookBack.selectedPersonID == person.id
                Button {
                    lookBack.selectedPersonID = isSelected ? nil : person.id
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            personAvatar(person)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(person.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(person.role)
                                    .font(.caption)
                                    .foregroundStyle(palette.ink.opacity(0.65))
                            }
                            Spacer()
                            Image(systemName: isSelected ? "chevron.up" : "chevron.down")
                                .font(.caption2)
                                .foregroundStyle(palette.ink.opacity(0.5))
                        }
                        if isSelected {
                            if !person.summary.isEmpty && person.summary != person.lastAction {
                                Text(person.summary)
                                    .font(typeface.font(size: 14))
                                    .lineSpacing(4)
                            }
                            if !person.lastAction.isEmpty {
                                Text("Latest up to here: “\(person.lastAction)”")
                                    .font(.caption)
                                    .foregroundStyle(palette.ink.opacity(0.75))
                                    .lineSpacing(3)
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(paperSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isSelected ? LookBackRibbonGlyph.copper.opacity(0.6) : hairline, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func personAvatar(_ person: VerifiedPerson) -> some View {
        if let url = person.portraitURL {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                personInitials(person.name)
            }
            .frame(width: 34, height: 34)
            .clipShape(.circle)
        } else {
            personInitials(person.name)
        }
    }

    private func personInitials(_ name: String) -> some View {
        let initial = String(name.prefix(1)).uppercased()
        return Circle()
            .fill(LookBackRibbonGlyph.copper.opacity(0.2))
            .frame(width: 34, height: 34)
            .overlay {
                Text(initial).font(.caption.weight(.semibold)).foregroundStyle(LookBackRibbonGlyph.copper)
            }
    }

    private func placesLens(_ places: [VerifiedPlace], stopLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Route as of \(stopLabel)")
                .font(.caption)
                .foregroundStyle(palette.ink.opacity(0.62))

            MiniRouteCanvas(
                places: places,
                bookId: lookBack.token.bookId,
                palette: palette,
                paperSurface: paperSurface
            )
            .frame(height: 150)

            ForEach(Array(places.enumerated()), id: \.element.id) { idx, item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("\(idx + 1).")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(LookBackRibbonGlyph.copper)
                        Text(item.place.name)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(item.place.kind.capitalized)
                            .font(.caption2)
                            .foregroundStyle(palette.ink.opacity(0.6))
                    }
                    if !item.summary.isEmpty && item.summary.lowercased() != item.place.kind.lowercased() {
                        Text(item.summary)
                            .font(typeface.font(size: 13))
                            .foregroundStyle(palette.ink.opacity(0.85))
                    } else if !item.lastMention.isEmpty {
                        Text("“\(item.lastMention)”")
                            .font(.caption)
                            .foregroundStyle(palette.ink.opacity(0.75))
                            .lineLimit(3)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(paperSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    // MARK: Peek Overlay (max 1 depth)

    private func peekOverlay(_ snapshot: LookBackSnapshot) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    withPeekTransition { lookBack.isPeeking = false }
                } label: {
                    Label("Back to stops", systemImage: "chevron.left")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.plain)
                Spacer()
                Text("Read-only peek")
                    .font(.caption)
                    .foregroundStyle(palette.ink.opacity(0.65))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider().overlay(hairline)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(snapshot.story.chapterLabel)
                        .font(.title3.weight(.semibold))
                    Text("As of \(snapshot.stopLabel) · Place still held at \(lookBack.token.heldPercent)%")
                        .font(.caption)
                        .foregroundStyle(LookBackRibbonGlyph.copper)
                    Text(snapshot.story.peekPassage)
                        .font(typeface.font(size: 17))
                        .lineSpacing(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(20)
            }

            Divider().overlay(hairline)

            Button {
                withPeekTransition { lookBack.isPeeking = false }
            } label: {
                Text("Return to my place")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.plain)
            .background(LookBackRibbonGlyph.copper, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(.white)
            .padding(16)
        }
    }

    // MARK: Bottom Actions

    private var bottomActions: some View {
        VStack(spacing: 8) {
            if let onOpenCompanion, Companion.unavailableReason == nil {
                Button(action: onOpenCompanion) {
                    Label("Open Reading Companion", systemImage: "sparkles")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.plain)
                .background(paperSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            Button(action: onDismiss) {
                Text("Back to my place")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.plain)
            .background(LookBackRibbonGlyph.copper, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func withPeekTransition(_ updates: () -> Void) {
        if reduceMotion {
            updates()
        } else {
            withAnimation(.easeInOut(duration: 0.24)) { updates() }
        }
    }

    private func platformImage(from data: Data) -> Image? {
        NSImage(data: data).map(Image.init(nsImage:))
    }
}

// MARK: - Safe Mini Route Plot

/// Renders ONLY the verified places up to `cursor` (never the unfiltered world map).
private struct MiniRouteCanvas: View {
    let places: [VerifiedPlace]
    let bookId: String
    let palette: ReaderSettings.Palette
    let paperSurface: Color

    var body: some View {
        let rawPlaces = places.map(\.place)
        let positions = MapLayout.positions(rawPlaces, seed: MapLayout.seed(bookId))
        let routeLabel = places.map(\.place.name).joined(separator: " → ")

        Canvas { ctx, size in
            let inset: CGFloat = 24
            let w = max(1, size.width - inset * 2)
            let h = max(1, size.height - inset * 2)

            func point(for name: String) -> CGPoint? {
                guard let p = positions[name] else { return nil }
                return CGPoint(x: inset + p.x * w, y: inset + p.y * h)
            }

            let orderedPoints = places.compactMap { point(for: $0.place.name) }
            if orderedPoints.count >= 2 {
                var path = Path()
                path.move(to: orderedPoints[0])
                for pt in orderedPoints.dropFirst() { path.addLine(to: pt) }
                ctx.stroke(
                    path,
                    with: .color(LookBackRibbonGlyph.copper.opacity(0.65)),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: [5, 4])
                )
            }

            for (idx, item) in places.enumerated() {
                guard let pt = point(for: item.place.name) else { continue }
                let isLatest = idx == places.count - 1
                let radius: CGFloat = isLatest ? 6 : 4.5
                let dot = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
                ctx.fill(Path(ellipseIn: dot), with: .color(isLatest ? LookBackRibbonGlyph.copper : palette.ink.opacity(0.7)))

                let label = Text(item.place.name)
                    .font(.caption2.weight(isLatest ? .semibold : .regular))
                    .foregroundStyle(palette.ink)
                ctx.draw(label, at: CGPoint(x: pt.x, y: pt.y - 12), anchor: .bottom)
            }
        }
        .background(paperSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Route through \(places.count) places: \(routeLabel)")
    }
}
