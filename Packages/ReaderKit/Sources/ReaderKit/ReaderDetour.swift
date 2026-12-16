// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Observation

/// A pending navigation target queued for a book before or while its reader opens.
public struct ReaderJumpRequest: Sendable, Equatable {
    public var bookId: String
    public var locatorJSON: String
    public var searchFallback: String?
    public var isDetour: Bool

    public init(bookId: String, locatorJSON: String, searchFallback: String? = nil, isDetour: Bool = true) {
        self.bookId = bookId
        self.locatorJSON = locatorJSON
        self.searchFallback = searchFallback
        self.isDetour = isDetour
    }
}

/// Main-actor handoff queue connecting library/app surfaces (Ask Library, Journal, Deep Links) to `EPUBReaderModel`.
@MainActor @Observable
public final class ReaderNavigationBridge {
    public static let requestNotificationName = Notification.Name("Quire.RequestReaderDetour")

    public static let shared: ReaderNavigationBridge = {
        let bridge = ReaderNavigationBridge()
        bridge.observeNotifications()
        return bridge
    }()

    public private(set) var revision: UInt64 = 0
    @ObservationIgnored private var pending: [String: ReaderJumpRequest] = [:]
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    public init() {}

    isolated deinit {
        observer.map(NotificationCenter.default.removeObserver)
    }

    public func queue(_ request: ReaderJumpRequest) {
        pending[request.bookId] = request
        revision &+= 1
    }

    public func consume(for bookId: String) -> ReaderJumpRequest? {
        pending.removeValue(forKey: bookId)
    }

    func peek(for bookId: String) -> ReaderJumpRequest? {
        pending[bookId]
    }

    func clear() {
        pending.removeAll()
    }

    private func observeNotifications() {
        observer = NotificationCenter.default.addObserver(
            forName: Self.requestNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let bookId = info["bookId"] as? String else { return }
            let locatorJSON = (info["locatorJSON"] as? String)
                ?? (info["locator"] as? String)
                ?? ""
            let searchFallback = info["searchFallback"] as? String
            let isDetour = (info["isDetour"] as? Bool) ?? true
            let request = ReaderJumpRequest(
                bookId: bookId,
                locatorJSON: locatorJSON,
                searchFallback: searchFallback,
                isDetour: isDetour
            )
            MainActor.assumeIsolated {
                self?.queue(request)
            }
        }
    }
}

/// Pure, `Sendable` state machine tracking an in-reader reversible detour so previewing never overwrites `readingState`.
struct ReversibleDetourState: Sendable, Equatable {
    enum Source: String, Sendable, Equatable {
        case externalJump
        case annotation
        case citation
        case companion
    }

    enum ResolvedTarget: Sendable, Equatable {
        case locator(Locator)
        case brokenLocator(searchQuery: String)
    }

    static let brokenLocatorNotice = "Original location couldn’t be matched — searching nearby text"

    private(set) var isActive: Bool = false
    private(set) var returnToken: ReturnToken?
    private(set) var returnLocator: Locator?
    private(set) var source: Source?
    private(set) var label: String?
    private(set) var brokenLocatorFallback: Bool = false
    private(set) var searchFallbackQuery: String?
    private(set) var noticeMessage: String?

    /// While a detour is active, `PositionSaver` must not write preview positions to `readingState`.
    var shouldSuppressProgressWrites: Bool { isActive }

    /// Enters detour mode, preserving the original anchor across chained detours.
    mutating func beginDetour(
        returnLocator: Locator,
        returnToken: ReturnToken? = nil,
        source: Source,
        label: String? = nil,
        brokenLocatorFallback: Bool = false,
        searchFallbackQuery: String? = nil
    ) {
        if !isActive {
            self.returnLocator = returnLocator
            self.returnToken = returnToken
        }
        self.isActive = true
        self.source = source
        self.label = label
        self.brokenLocatorFallback = brokenLocatorFallback
        self.searchFallbackQuery = searchFallbackQuery
        self.noticeMessage = brokenLocatorFallback ? Self.brokenLocatorNotice : nil
    }

    mutating func clearBrokenLocatorFallback() {
        brokenLocatorFallback = false
        noticeMessage = nil
    }

    /// Exits detour mode and returns the original held locator to jump back to.
    @discardableResult
    mutating func restoreSavedPlace() -> Locator? {
        let target = returnLocator
        self = ReversibleDetourState()
        return target
    }

    /// Exits detour mode so the reader can explicitly commit the current location as the new reading place.
    mutating func commitDetourAsNewPlace() {
        self = ReversibleDetourState()
    }

    /// Resolves a jump target strictly against `0..<spineCount`, returning `nil` if the locator is malformed or removed.
    static func resolveLocator(_ json: String?, spineCount: Int) -> Locator? {
        guard let json = json?.trimmingCharacters(in: .whitespacesAndNewlines),
              !json.isEmpty,
              json.utf8.count < 4096,
              spineCount > 0 else { return nil }

        let data = Data(json.utf8)

        // 1. Standard Locator JSON (`{"spineIndex": ..., "progression": ..., "anchor": ...}`)
        if let raw = try? JSONDecoder().decode(RawLocatorPayload.self, from: data),
           let spineIndex = raw.spineIndex,
           (0..<spineCount).contains(spineIndex) {
            let progression = raw.progression.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } ?? 0
            let anchor = sanitizeAnchor(raw.anchor)
            return Locator(spineIndex: spineIndex, progression: progression, anchor: anchor)
        }

        // 2. Highlight/note range locator JSON (`{"spine": ..., "start": ..., "end": ...}`)
        if let raw = try? JSONDecoder().decode(Annotation.Location.self, from: data),
           (0..<spineCount).contains(raw.spine),
           let start = sanitizeAnchor(raw.start) {
            return Locator(spineIndex: raw.spine, progression: 0, anchor: start)
        }

        return nil
    }

    /// Resolves a jump request to either a valid locator or a broken-locator search fallback query.
    static func resolveRequest(_ request: ReaderJumpRequest, spineCount: Int) -> ResolvedTarget {
        if let locator = resolveLocator(request.locatorJSON, spineCount: spineCount) {
            return .locator(locator)
        }
        return .brokenLocator(searchQuery: extractSearchFallbackQuery(from: request.searchFallback))
    }

    /// Extracts trimmed, contiguous excerpt keywords suitable for `BookSearch.search`.
    static func extractSearchFallbackQuery(from raw: String?, maxWords: Int = 6, maxCharacters: Int = 64) -> String {
        guard let raw else { return "" }

        // Prefer the longest continuous segment if an excerpt contains ellipsis breaks (`…` or `...`).
        let normalizedEllipses = raw.replacingOccurrences(of: "...", with: "…")
        let segments = normalizedEllipses
            .split(separator: "…", omittingEmptySubsequences: true)
            .map { collapseAndTrimSegment(String($0)) }
            .filter { !$0.isEmpty }

        guard let best = segments.max(by: { wordCount($0) < wordCount($1) }) ?? {
            let single = collapseAndTrimSegment(raw)
            return single.isEmpty ? nil : single
        }() else {
            return ""
        }

        let words = best.split(separator: " ", omittingEmptySubsequences: true)
        guard !words.isEmpty else { return "" }

        var chosen: [Substring] = []
        var totalLength = 0
        for word in words.prefix(max(1, maxWords)) {
            let sep = chosen.isEmpty ? 0 : 1
            if !chosen.isEmpty && totalLength + sep + word.count > maxCharacters {
                break
            }
            chosen.append(word)
            totalLength += sep + word.count
        }

        var result = chosen.joined(separator: " ")
        if result.count > maxCharacters {
            result = String(result.prefix(maxCharacters))
        }
        let trailingTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:—–\"“”'‘’"))
        return result.trimmingCharacters(in: trailingTrim)
    }

    private struct RawLocatorPayload: Decodable {
        var spineIndex: Int?
        var progression: Double?
        var anchor: String?
    }

    private static func sanitizeAnchor(_ anchor: String?) -> String? {
        guard let anchor, !anchor.isEmpty, anchor.count <= 512,
              anchor.allSatisfy({ "0123456789/:".contains($0) }) else { return nil }
        return anchor
    }

    private static func collapseAndTrimSegment(_ text: String) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”'‘’….,;:—–"))
        return collapsed.trimmingCharacters(in: edges)
    }

    private static func wordCount(_ s: String) -> Int {
        s.split(whereSeparator: \.isWhitespace).count
    }
}
