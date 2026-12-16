// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import LibraryCore

/// Result of ending a copper ribbon pull gesture.
struct RibbonPullEndResult: Sendable, Equatable {
    let shouldOpen: Bool
    let suppressTap: Bool
}

/// Pure gesture math for `CopperRibbon` pull, arming hysteresis, and cancellation.
struct RibbonPullState: Sendable, Equatable {
    enum Phase: Sendable, Equatable {
        case idle
        case pulling
        case cancelled
    }

    static let minimumDistance: CGFloat = 7
    static let verticalDominanceRatio: CGFloat = 1.35
    static let followScale: CGFloat = 0.48
    static let visibleResistanceStart: CGFloat = 35
    static let resistanceFactor: CGFloat = 0.28
    static let maxStretch: CGFloat = 1.4
    static let stretchDivisor: CGFloat = 210
    static let armThreshold: CGFloat = 36
    static let disarmThreshold: CGFloat = 30

    private(set) var phase: Phase = .idle
    private(set) var isArmed = false
    private(set) var visibleOffset: CGFloat = 0
    private(set) var stretch: CGFloat = 1
    private(set) var armTriggerCount = 0

    mutating func update(translation: CGSize) {
        let dx = translation.width
        let dy = translation.height

        switch phase {
        case .cancelled:
            return
        case .idle:
            guard hypot(dx, dy) >= Self.minimumDistance else { return }
            if dy > 0 && dy >= abs(dx) * Self.verticalDominanceRatio {
                phase = .pulling
            } else {
                cancel()
                return
            }
        case .pulling:
            if dy < 0 || (abs(dx) >= Self.minimumDistance && dy < abs(dx) * Self.verticalDominanceRatio) {
                cancel()
                return
            }
        }

        let rawVisible = max(0, dy) * Self.followScale
        if rawVisible <= Self.visibleResistanceStart {
            visibleOffset = rawVisible
        } else {
            visibleOffset = Self.visibleResistanceStart + (rawVisible - Self.visibleResistanceStart) * Self.resistanceFactor
        }
        stretch = min(Self.maxStretch, 1 + max(0, dy) / Self.stretchDivisor)

        if !isArmed && dy >= Self.armThreshold {
            isArmed = true
            armTriggerCount += 1
        } else if isArmed && dy < Self.disarmThreshold {
            isArmed = false
        }
    }

    mutating func end(translation: CGSize? = nil) -> RibbonPullEndResult {
        if let translation {
            update(translation: translation)
        }
        let hadDrag = phase != .idle
        let shouldOpen = phase == .pulling && isArmed
        reset()
        return RibbonPullEndResult(shouldOpen: shouldOpen, suppressTap: hadDrag)
    }

    mutating func cancel() {
        phase = .cancelled
        isArmed = false
        visibleOffset = 0
        stretch = 1
    }

    private mutating func reset() {
        phase = .idle
        isArmed = false
        visibleOffset = 0
        stretch = 1
    }
}

/// Selection state for the Reading tab's featured book ("Select below, open above").
struct ReadingFeatureSelection: Sendable, Equatable {
    private(set) var selectedBook: BookSummary?
    var selectedID: String? { selectedBook?.id }

    mutating func select(_ book: BookSummary) { selectedBook = book }

    mutating func reset() { selectedBook = nil }

    /// Applies an observed `BookSummary` for `id`, ignoring stale callbacks for older selections
    /// and clearing selection if the book is deleted or no longer in progress.
    mutating func sync(summary: BookSummary?, for id: String) {
        guard selectedID == id else { return }
        if let summary, let progress = summary.progress, progress > 0, progress < 1 {
            selectedBook = summary
        } else {
            reset()
        }
    }
}

/// Resolves the current chapter label from `BookManifest` and saved locator JSON.
enum ChapterLabelResolver: Sendable {
    private struct SavedLocator: Decodable {
        var spineIndex: Int
    }

    static func chapterLabel(manifest: BookManifest?, locatorJSON: String?, format: BookFormat) -> String? {
        let savedSpine: Int? = locatorJSON.flatMap { json in
            guard json.utf8.count < 4096 else { return nil }
            return (try? JSONDecoder().decode(SavedLocator.self, from: Data(json.utf8)))?.spineIndex
        }

        if let manifest, !manifest.spine.isEmpty {
            let spineIndex = min(max(savedSpine ?? 0, 0), manifest.spine.count - 1)
            let spineByHref = Dictionary(manifest.spine.enumerated().map { ($1.href, $0) }) { first, _ in first }
            var matchedTitle: String?
            var matchedSpine = -1

            func walk(_ entries: [BookManifest.TOCEntry]) {
                for entry in entries {
                    let path = entry.href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
                    if let entrySpine = spineByHref[path], entrySpine <= spineIndex, entrySpine >= matchedSpine {
                        let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            matchedTitle = trimmed
                            matchedSpine = entrySpine
                        }
                    }
                    walk(entry.children)
                }
            }

            walk(manifest.toc)
            return matchedTitle
        }

        if format == .pdf, let savedSpine, savedSpine >= 0 {
            return "Page \(savedSpine + 1)"
        }

        return nil
    }
}
