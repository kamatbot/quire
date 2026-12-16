// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore

/// Shared `UserDefaults` / `@AppStorage` keys for Milestone C return-visit features and privacy toggles.
enum QuirePreferenceKeys {
    static let hidePersonality = "quire.hidePersonality"
    static let hideRoast = "quire.hideRoast"
    static let hideGarden = "quire.hideGarden"
    static let journalResurfacingEnabled = "quire.journalResurfacingEnabled"
    static let readingRemindersEnabled = "quire.readingRemindersEnabled"

    static func boolValue(forKey key: String, default defaultValue: Bool, in defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: key) == nil { return defaultValue }
        return defaults.bool(forKey: key)
    }
}

/// Parsed incoming `quire://` or file URL routes for `QuireApp`.
enum QuireDeepLink: Equatable, Sendable {
    case continueReading
    case openBook(id: String)
    case file(URL)
    case unsupported

    static func parse(_ url: URL) -> QuireDeepLink {
        if url.isFileURL {
            return .file(url)
        }
        guard url.scheme?.lowercased() == "quire" else {
            return .unsupported
        }
        let host = url.host?.lowercased() ?? ""
        switch host {
        case "continue":
            return .continueReading
        case "open":
            let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if let raw = parts.first?.removingPercentEncoding, !raw.isEmpty {
                return .openBook(id: raw)
            }
            return .unsupported
        default:
            return .unsupported
        }
    }
}

/// Presentation helpers for Finish a Book / Rescue candidates.
enum RescueDisplayHelpers: Sendable {
    static let orderedBuckets: [RescueTimeBucket] = [.fifteenMinutes, .oneHour, .thisWeek, .all]

    static func label(for bucket: RescueTimeBucket) -> String {
        switch bucket {
        case .fifteenMinutes: "15 min"
        case .oneHour: "One hour"
        case .thisWeek: "This week"
        case .all: "All"
        }
    }

    /// Returns a formatted time estimate only when `confidence == .confident` and `remainingMinutes != nil`.
    static func formattedRemainingTime(for candidate: RescueBookCandidate) -> String? {
        guard candidate.confidence == .confident, let minutes = candidate.remainingMinutes, minutes > 0 else {
            return nil
        }
        return formatMinutes(minutes)
    }

    static func formatMinutes(_ minutes: Int) -> String {
        if minutes < 60 {
            return "~\(minutes) min left"
        }
        let hours = minutes / 60
        let rem = minutes % 60
        if rem == 0 {
            return "~\(hours)h left"
        }
        return "~\(hours)h \(rem)m left"
    }

    static func formattedRemainingPages(for candidate: RescueBookCandidate) -> String? {
        guard let pages = candidate.remainingPages, pages > 0 else { return nil }
        return pages == 1 ? "1 page left" : "\(pages) pages left"
    }

    static func shortReadingPlan(for candidate: RescueBookCandidate) -> String {
        if let minutes = candidate.remainingMinutes, candidate.confidence == .confident {
            if minutes <= 15 {
                return "One short 15-minute sitting to finish."
            }
            if minutes <= 45 {
                return "Finish in one focused session."
            }
            if minutes <= 90 {
                return "Two 30-minute sessions will wrap it up."
            }
            let days = max(2, min(7, Int((Double(minutes) / 25.0).rounded(.up))))
            return "About 25 minutes a day for \(days) days."
        }
        if let pages = candidate.remainingPages, pages > 0 {
            if pages <= 20 {
                return "One sitting of \(pages) pages to finish."
            }
            let perDay = max(10, min(30, Int((Double(pages) / 4.0).rounded(.up))))
            return "Read \(perDay) pages a day to finish steadily."
        }
        let pct = Int(((candidate.book.progress ?? 0) * 100).rounded())
        if pct >= 75 {
            return "You’re past the final stretch — pick up for 10 minutes today."
        }
        return "Read one chapter or 10 minutes today to rebuild momentum."
    }
}

/// View mode for the Highlights & Journal surface.
enum HighlightsDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case list
    case journal

    var id: Self { self }

    var label: String {
        switch self {
        case .list: "List"
        case .journal: "Journal"
        }
    }
}

/// State & preview builder for the Journal Markdown export sheet.
struct JournalExportState: Equatable, Sendable {
    var title: String = "Reading Journal"
    var includeNotes: Bool = true
    var includeLocators: Bool = false

    func buildPreview(from groups: [JournalBookGroup]) -> JournalMarkdownExportPreview {
        Library.previewJournalMarkdownExport(
            groups,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Reading Journal" : title,
            includeNotes: includeNotes,
            includeLocators: includeLocators
        )
    }
}

/// Pure presentation & privacy helpers for Ask My Library.
enum AskLibraryHelpers: Sendable {
    struct PresetDescriptor: Identifiable, Hashable, Sendable {
        let kind: AskPresetKind
        let title: String
        let icon: String
        let promptPlaceholder: String
        let requiresTwoBooks: Bool
        let acceptsQueryText: Bool

        var id: AskPresetKind { kind }
    }

    static let presets: [PresetDescriptor] = [
        PresetDescriptor(
            kind: .shortUnfinished,
            title: "Short unfinished books",
            icon: "timer",
            promptPlaceholder: "Filter short unfinished books…",
            requiresTwoBooks: false,
            acceptsQueryText: false
        ),
        PresetDescriptor(
            kind: .estimatedReadingTime,
            title: "Reading time",
            icon: "hourglass",
            promptPlaceholder: "How long to finish…",
            requiresTwoBooks: false,
            acceptsQueryText: false
        ),
        PresetDescriptor(
            kind: .whatsNext,
            title: "What’s next",
            icon: "arrow.right.circle",
            promptPlaceholder: "What should I read next?",
            requiresTwoBooks: false,
            acceptsQueryText: false
        ),
        PresetDescriptor(
            kind: .characterReminder,
            title: "Character reminder",
            icon: "person.text.rectangle",
            promptPlaceholder: "Enter a character or place name…",
            requiresTwoBooks: false,
            acceptsQueryText: true
        ),
        PresetDescriptor(
            kind: .noteFromYearAgo,
            title: "Note from a year ago",
            icon: "calendar.badge.clock",
            promptPlaceholder: "Notes from about a year ago",
            requiresTwoBooks: false,
            acceptsQueryText: false
        ),
        PresetDescriptor(
            kind: .compareTwoBooks,
            title: "Compare two books",
            icon: "books.vertical",
            promptPlaceholder: "Optional topic or keyword to compare…",
            requiresTwoBooks: true,
            acceptsQueryText: true
        ),
    ]

    struct GroupedCitations: Equatable, Sendable {
        var personalNotes: [AskEvidenceCitation]
        var bookPassages: [AskEvidenceCitation]
        var libraryMetadata: [AskEvidenceCitation]

        var isEmpty: Bool {
            personalNotes.isEmpty && bookPassages.isEmpty && libraryMetadata.isEmpty
        }
    }

    static func groupCitations(_ citations: [AskEvidenceCitation]) -> GroupedCitations {
        GroupedCitations(
            personalNotes: citations.filter { $0.sourceKind == .personalNote },
            bookPassages: citations.filter { $0.sourceKind == .bookPassage },
            libraryMetadata: citations.filter { $0.sourceKind == .libraryMetadata }
        )
    }

    static func displayHeadline(for answer: AskLibraryAnswer) -> String {
        answer.found ? answer.headline : "I couldn’t find that."
    }
}

/// Pure privacy metadata summary for the Reading Garden private share card.
struct GardenShareContent: Equatable, Sendable {
    let paletteName: String
    let flowerCount: Int
    let treeCount: Int
    let cottageCount: Int
    let sceneCount: Int
    let landmarkCount: Int
    let summaryLine: String

    init(snapshot: GardenSnapshot) {
        self.paletteName = snapshot.palette.displayName
        self.flowerCount = snapshot.flowerCount
        self.treeCount = snapshot.treeCount
        self.cottageCount = snapshot.cottageCount
        self.sceneCount = snapshot.sceneCount
        self.landmarkCount = snapshot.landmarkCount
        self.summaryLine = snapshot.privateShareSummary
    }
}
