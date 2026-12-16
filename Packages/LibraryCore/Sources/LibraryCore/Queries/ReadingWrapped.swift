// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

public enum WrappedPeriod: Sendable, Codable, Equatable, Hashable {
    case month(year: Int, month: Int)
    case year(year: Int)

    private static let utcGregorian: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return c
    }()

    public var label: String {
        switch self {
        case .month(let year, let month):
            let clampedMonth = min(max(month, 1), 12)
            let comps = DateComponents(year: year, month: clampedMonth, day: 15)
            guard let date = Self.utcGregorian.date(from: comps) else {
                return String(format: "%04d-%02d", year, clampedMonth)
            }
            let fmt = DateFormatter()
            fmt.calendar = Self.utcGregorian
            fmt.timeZone = Self.utcGregorian.timeZone
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "LLLL yyyy"
            return fmt.string(from: date)
        case .year(let year):
            return String(format: "%04d", year)
        }
    }

    public var startDay: String {
        switch self {
        case .month(let year, let month):
            return String(format: "%04d-%02d-01", year, min(max(month, 1), 12))
        case .year(let year):
            return String(format: "%04d-01-01", year)
        }
    }

    public var endDay: String {
        switch self {
        case .month(let year, let month):
            let clampedMonth = min(max(month, 1), 12)
            let comps = DateComponents(year: year, month: clampedMonth, day: 1)
            let lastDay: Int
            if let date = Self.utcGregorian.date(from: comps),
               let range = Self.utcGregorian.range(of: .day, in: .month, for: date) {
                lastDay = range.count
            } else {
                lastDay = 28
            }
            return String(format: "%04d-%02d-%02d", year, clampedMonth, lastDay)
        case .year(let year):
            return String(format: "%04d-12-31", year)
        }
    }

    func matches(completionDate: String, precision: ReadingHistoryDatePrecision) -> Bool {
        switch (self, precision) {
        case (_, .none):
            return false
        case (_, .day):
            return completionDate >= startDay && completionDate <= endDay
        case (.month(let year, let month), .month):
            let target = String(format: "%04d-%02d", year, min(max(month, 1), 12))
            return completionDate == target
        case (.year(let year), .month):
            return completionDate.hasPrefix(String(format: "%04d-", year))
        case (.month, .year):
            // A year-only date cannot be placed into a single month without inventing data.
            return false
        case (.year(let year), .year):
            return completionDate == String(format: "%04d", year)
        }
    }
}

public struct ReaderPersonality: Sendable, Codable, Equatable, Hashable {
    public var slug: String
    public var title: String
    public var summary: String
    public var reasons: [String]
    public var hasSufficientEvidence: Bool

    public init(
        slug: String,
        title: String,
        summary: String,
        reasons: [String],
        hasSufficientEvidence: Bool
    ) {
        self.slug = slug
        self.title = title
        self.summary = summary
        self.reasons = reasons
        self.hasSufficientEvidence = hasSufficientEvidence
    }

    public static func evaluate(
        readingSessionCount: Int,
        lateNightSessionCount: Int,
        morningSessionCount: Int,
        activeDays: Int,
        daysWithAtLeastTenMinutes: Int,
        finishedCount: Int
    ) -> ReaderPersonality {
        if readingSessionCount >= 5, lateNightSessionCount * 5 >= readingSessionCount * 3 {
            let pct = Int((Double(lateNightSessionCount) / Double(readingSessionCount) * 100.0).rounded())
            return ReaderPersonality(
                slug: "late-night-reader",
                title: "Late-Night Reader",
                summary: "Most of your reading sessions took place late at night.",
                reasons: [
                    "\(lateNightSessionCount) of \(readingSessionCount) reading sessions (\(pct)%) occurred between 10 PM and 5 AM.",
                ],
                hasSufficientEvidence: true
            )
        }

        if readingSessionCount >= 5, morningSessionCount * 5 >= readingSessionCount * 3 {
            let pct = Int((Double(morningSessionCount) / Double(readingSessionCount) * 100.0).rounded())
            return ReaderPersonality(
                slug: "morning-reader",
                title: "Morning Reader",
                summary: "You consistently made time for reading in the morning.",
                reasons: [
                    "\(morningSessionCount) of \(readingSessionCount) reading sessions (\(pct)%) occurred between 5 AM and noon.",
                ],
                hasSufficientEvidence: true
            )
        }

        if activeDays >= 7 || daysWithAtLeastTenMinutes >= 5 {
            var reasons: [String] = []
            if activeDays >= 7 {
                reasons.append("You logged reading activity on \(activeDays) distinct days in this period.")
            }
            if daysWithAtLeastTenMinutes >= 5 {
                reasons.append("You read for 10 minutes or more on \(daysWithAtLeastTenMinutes) days.")
            }
            return ReaderPersonality(
                slug: "steady-reader",
                title: "Steady Reader",
                summary: "Your reading habit stayed consistent across days.",
                reasons: reasons,
                hasSufficientEvidence: true
            )
        }

        if finishedCount >= 3 {
            return ReaderPersonality(
                slug: "deep-finisher",
                title: "Deep Finisher",
                summary: "You carried multiple books all the way to the final page.",
                reasons: [
                    "You finished \(finishedCount) distinct books during this period.",
                ],
                hasSufficientEvidence: true
            )
        }

        return ReaderPersonality(
            slug: "reader-in-progress",
            title: "Reader in Progress",
            summary: "Not enough reading activity in this period yet to identify a clear pattern.",
            reasons: [
                "Need at least 5 reading sessions in one time window, 7 active reading days (or 5 days of 10+ minutes), or 3 finished books.",
            ],
            hasSufficientEvidence: false
        )
    }
}

public enum WrappedBookSource: String, Sendable, Codable, Equatable, Hashable {
    case local
    case history
    case both
}

public struct WrappedFinishedBook: Identifiable, Sendable, Codable, Equatable, Hashable {
    public var id: String
    public var title: String
    public var authors: String
    public var workKey: String
    public var localBookId: String?
    public var coverSHA: String?
    public var completionDate: String?
    public var datePrecision: ReadingHistoryDatePrecision
    public var rating: Double?
    public var source: WrappedBookSource

    public init(
        id: String,
        title: String,
        authors: String,
        workKey: String,
        localBookId: String?,
        coverSHA: String?,
        completionDate: String?,
        datePrecision: ReadingHistoryDatePrecision,
        rating: Double?,
        source: WrappedBookSource
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.workKey = workKey
        self.localBookId = localBookId
        self.coverSHA = coverSHA
        self.completionDate = completionDate
        self.datePrecision = datePrecision
        self.rating = rating
        self.source = source
    }
}

public struct ReadingWrappedReport: Sendable, Codable, Equatable {
    public var period: WrappedPeriod
    public var activeReadingSeconds: Int
    public var activeListeningSeconds: Int
    public var activeReadingMinutes: Int
    public var activeListeningMinutes: Int
    public var activeDays: Int
    public var readingSessionCount: Int
    public var listeningSessionCount: Int
    public var finishedBooks: [WrappedFinishedBook]
    public var finishedCount: Int
    public var personality: ReaderPersonality
    public var hasAnyActivity: Bool

    public init(
        period: WrappedPeriod,
        activeReadingSeconds: Int,
        activeListeningSeconds: Int,
        activeDays: Int,
        readingSessionCount: Int,
        listeningSessionCount: Int,
        finishedBooks: [WrappedFinishedBook],
        personality: ReaderPersonality
    ) {
        self.period = period
        self.activeReadingSeconds = activeReadingSeconds
        self.activeListeningSeconds = activeListeningSeconds
        self.activeReadingMinutes = activeReadingSeconds / 60
        self.activeListeningMinutes = activeListeningSeconds / 60
        self.activeDays = activeDays
        self.readingSessionCount = readingSessionCount
        self.listeningSessionCount = listeningSessionCount
        self.finishedBooks = finishedBooks
        self.finishedCount = finishedBooks.count
        self.personality = personality
        self.hasAnyActivity = activeReadingSeconds > 0 || activeListeningSeconds > 0 || !finishedBooks.isEmpty
    }
}

public struct ShelfRoast: Sendable, Codable, Equatable, Hashable {
    public var headline: String
    public var line: String
    public var booksReferenced: [String]
    public var variant: Int
    public var disclaimer: String

    public init(
        headline: String,
        line: String,
        booksReferenced: [String],
        variant: Int,
        disclaimer: String = "Playful commentary generated locally from your selected titles only."
    ) {
        self.headline = headline
        self.line = line
        self.booksReferenced = booksReferenced
        self.variant = variant
        self.disclaimer = disclaimer
    }
}

public enum ShelfRoastGenerator {
    public static let minItems = 3
    public static let maxItems = 6
    public static let variantCount = 5

    /// Produces a local, deterministic, playful shelf roast strictly from 3–6 user-selected books.
    /// Zero LLM/AI calls and zero personal reading-habit inferences.
    public static func roast(for items: [ShelfWork], variant: Int = 0) -> ShelfRoast? {
        let validItems = items.filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard (minItems...maxItems).contains(validItems.count) else {
            return nil
        }

        let titles = validItems.map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) }
        let first = validItems[0]
        let second = validItems[1]
        let last = validItems[validItems.count - 1]

        let firstTitle = first.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let secondTitle = second.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastTitle = last.title.trimmingCharacters(in: .whitespacesAndNewlines)

        let firstAuthor = first.author.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastAuthor = last.author.trimmingCharacters(in: .whitespacesAndNewlines)

        let bylineNote: String = if !firstAuthor.isEmpty && !lastAuthor.isEmpty && firstAuthor != lastAuthor {
            "\(firstAuthor) and \(lastAuthor)"
        } else if !firstAuthor.isEmpty {
            firstAuthor
        } else {
            "an eclectic lineup"
        }

        let normalizedVariant = ((variant % variantCount) + variantCount) % variantCount
        let seed = titles.reduce(0) { acc, t in
            acc &+ t.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        }
        let templateIndex = (normalizedVariant + abs(seed % variantCount)) % variantCount

        let headline: String
        let line: String
        switch templateIndex {
        case 0:
            headline = "Mood Whiplash on One Ledge"
            line = "Putting \"\(firstTitle)\" next to \"\(lastTitle)\" is a bold literary pairing—\(bylineNote) never expected to share a shelf like this."
        case 1:
            headline = "Zero Chill, Maximum Range"
            line = "A \(validItems.count)-book stack running from \"\(firstTitle)\" through \"\(secondTitle)\" to \"\(lastTitle)\" refuses to pick just one lane."
        case 2:
            headline = "Curated Chaos"
            line = "\"\(firstTitle)\" and \"\(secondTitle)\" look very serious until \"\(lastTitle)\" shows up at the end of the row."
        case 3:
            headline = "The Plot Thickens"
            line = "Anyone picking \(validItems.count) titles that include \"\(firstTitle)\" and \"\(lastTitle)\" clearly treats genres as mild suggestions."
        default:
            headline = "Plot Twist Selection"
            line = "Between \"\(firstTitle)\" and \"\(lastTitle)\" (with \"\(secondTitle)\" holding the middle), this shelf has enough tonal contrast for three book clubs."
        }

        return ShelfRoast(
            headline: headline,
            line: line,
            booksReferenced: titles,
            variant: normalizedVariant
        )
    }
}

extension Library {
    /// Additional years imported from before the recent period picker window.
    public func observeHistoryYears() -> AsyncValueObservation<[Int]> {
        observe { db in
            try Int.fetchAll(db, sql: """
                SELECT DISTINCT CAST(substr(completionDate, 1, 4) AS INTEGER)
                FROM readingHistory WHERE completionDate IS NOT NULL AND status = 'finished'
                """)
        }
    }

    public func readingWrapped(for period: WrappedPeriod, calendar: Calendar = .current) async throws -> ReadingWrappedReport {
        try await pool.read { db in
            try Self.readingWrapped(db, for: period, calendar: calendar)
        }
    }

    static func readingWrapped(_ db: Database, for period: WrappedPeriod, calendar: Calendar = .current) throws -> ReadingWrappedReport {
        let startDay = period.startDay
        let endDay = period.endDay

        // Imports and the period picker use Gregorian dates. The daily ledger stores
        // device-calendar keys (for example, Buddhist year 2569 for 2026).
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        func ledgerKey(_ day: String) -> String {
            guard calendar.identifier != .gregorian else { return day }
            let parts = day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3, let date = gregorian.date(from: DateComponents(
                year: parts[0], month: parts[1], day: parts[2], hour: 12
            )) else { return day }
            return Self.dayKey(for: date, calendar: calendar)
        }
        let ledgerStart = ledgerKey(startDay)
        let ledgerEnd = ledgerKey(endDay)

        // 1. Reading vs listening sessions in period
        var sessionReadingByDay: [String: Int] = [:]
        var sessionListeningByDay: [String: Int] = [:]
        var readingSessionCount = 0
        var listeningSessionCount = 0
        var lateNightSessionCount = 0
        var morningSessionCount = 0

        let sessionRows = try Row.fetchAll(db, sql: """
            SELECT localDate, timeBucket, activeSeconds, isListening
            FROM readingSession
            WHERE localDate >= ? AND localDate <= ?
            """, arguments: [ledgerStart, ledgerEnd])

        for row in sessionRows {
            let day: String = row[0]
            let bucket: String = row[1]
            let secs: Int = row[2]
            let isListening: Bool = row[3]
            guard secs > 0 else { continue }
            if isListening {
                listeningSessionCount += 1
                sessionListeningByDay[day, default: 0] += secs
            } else {
                readingSessionCount += 1
                sessionReadingByDay[day, default: 0] += secs
                if bucket == ReadingTimeBucket.lateNight.rawValue {
                    lateNightSessionCount += 1
                } else if bucket == ReadingTimeBucket.morning.rawValue {
                    morningSessionCount += 1
                }
            }
        }

        // 2. Daily totals from readingDay (cross-device & legacy), keeping listening strictly separate
        var dayTableTotals: [String: Int] = [:]
        let dayRows = try Row.fetchAll(db, sql: """
            SELECT day, CAST(SUM(seconds) AS INTEGER) AS totalSeconds
            FROM readingDay
            WHERE deleted = 0 AND day >= ? AND day <= ?
            GROUP BY day
            """, arguments: [ledgerStart, ledgerEnd])
        for row in dayRows {
            let day: String = row[0]
            let secs: Int = row[1]
            if secs > 0 {
                dayTableTotals[day] = secs
            }
        }

        let allReadingDays = Set(dayTableTotals.keys).union(sessionReadingByDay.keys)
        var activeReadingSeconds = 0
        var activeDays = 0
        var daysWithTenMinutes = 0
        for day in allReadingDays {
            let fromSessions = sessionReadingByDay[day] ?? 0
            let readingSecs = max(fromSessions, dayTableTotals[day] ?? 0)
            if readingSecs > 0 {
                activeReadingSeconds += readingSecs
                activeDays += 1
                if readingSecs >= 600 {
                    daysWithTenMinutes += 1
                }
            }
        }
        let activeListeningSeconds = sessionListeningByDay.values.reduce(0, +)

        // 3. Deduplicated finished books across local finished books & finished readingHistory rows
        var deduped: [WrappedFinishedBook] = []
        var aliases: [Set<String>] = []
        var indexByKey: [String: Int] = [:]

        // Resolve aliases by lookup instead of scanning the entire recap for each imported row.
        // A manually linked entry can bridge previously separate local and ISBN groups.
        func match(_ keys: Set<String>) -> Int? {
            let matches = Set(keys.compactMap { indexByKey[$0] })
            guard let first = matches.min() else {
                for key in keys { indexByKey[key] = deduped.count }
                aliases.append(keys)
                return nil
            }
            for i in matches.sorted() where i != first {
                if deduped[first].rating == nil { deduped[first].rating = deduped[i].rating }
                if deduped[first].source != deduped[i].source { deduped[first].source = .both }
                for key in aliases[i] { indexByKey[key] = first }
                aliases[first].formUnion(aliases[i])
                aliases[i].removeAll()
            }
            for key in keys { indexByKey[key] = first }
            aliases[first].formUnion(keys)
            return first
        }

        func matchingKeys(localBookId: String?, isbn: String?, workKey: String, title: String, primaryAuthor: String) -> Set<String> {
            var keys: Set<String> = []
            if let localBookId, !localBookId.isEmpty {
                keys.insert("book:\(localBookId)")
            }
            if !workKey.isEmpty, workKey != "work:" {
                keys.insert(workKey)
            }
            if let isbn, let validated = ReadingHistoryParser.validateISBN(isbn) {
                for eq in ReadingHistoryParser.equivalentISBNs(for: validated) {
                    keys.insert("isbn:\(eq)")
                }
            }
            let authors = primaryAuthor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? []
                : [Person(name: primaryAuthor)]
            let titleAuthorKey = BookWorkKey.compute(isbn: nil, title: title, authors: authors)
            if titleAuthorKey != "work:" {
                keys.insert(titleAuthorKey)
            }
            return keys
        }

        let localFinishedRows = try Row.fetchAll(db, sql: """
            SELECT b.id, b.title, b.authors, b.isbn, b.coverSHA,
                   COALESCE(rs.finishedAt, rs.updatedAt) AS finishedTS,
                   a.name AS firstAuthor,
                   rev.rating
            FROM readingState rs
            JOIN book b ON b.id = rs.bookId
            LEFT JOIN bookAuthor ba ON ba.bookId = b.id AND ba.position = 0
            LEFT JOIN author a ON a.id = ba.authorId
            LEFT JOIN review rev ON rev.bookId = b.id AND rev.deleted = 0
            WHERE rs.deleted = 0 AND b.deleted = 0 AND rs.progress >= 1
            """)

        for row in localFinishedRows {
            let bookId: String = row[0]
            let title: String = row[1]
            let authors: String = row[2]
            let rawISBN: String? = row[3]
            let coverSHA: String? = row[4]
            let finishedTS: Double = row[5]
            let firstAuthor: String? = row[6]
            let reviewRating: Int? = row[7]

            let finishDay = Self.dayKey(for: Date(timeIntervalSince1970: finishedTS), calendar: gregorian)
            guard finishDay >= startDay && finishDay <= endDay else { continue }

            let primary = firstAuthor ?? authors.components(separatedBy: " & ").first ?? ""
            let validatedISBN = rawISBN.flatMap(ReadingHistoryParser.validateISBN)
            let workKey = BookWorkKey.compute(
                isbn: validatedISBN,
                title: title,
                authors: primary.isEmpty ? [] : [Person(name: primary)]
            )
            let keys = matchingKeys(localBookId: bookId, isbn: validatedISBN, workKey: workKey, title: title, primaryAuthor: primary)
            let rating: Double? = reviewRating.flatMap { $0 > 0 ? Double($0) : nil }

            if match(keys) == nil {
                deduped.append(WrappedFinishedBook(
                    id: "local:\(bookId)",
                    title: title,
                    authors: authors,
                    workKey: workKey,
                    localBookId: bookId,
                    coverSHA: coverSHA,
                    completionDate: finishDay,
                    datePrecision: .day,
                    rating: rating,
                    source: .local
                ))
            }
        }

        let historyRows = try Row.fetchAll(db, sql: """
            SELECT id, title, authors, isbn, workKey, localBookId, rating, completionDate, datePrecision
            FROM readingHistory
            WHERE status = 'finished' AND completionDate IS NOT NULL
                AND completionDate >= ? AND completionDate <= ?
            ORDER BY completionDate DESC, id
            """, arguments: [String(startDay.prefix(4)), endDay])

        for row in historyRows {
            let historyId: String = row[0]
            let title: String = row[1]
            let authors: String = row[2]
            let isbn: String? = row[3]
            let workKey: String = row[4]
            let localBookId: String? = row[5]
            let rating: Double? = row[6]
            let completionDate: String = row[7]
            let precisionRaw: String = row[8]
            guard let precision = ReadingHistoryDatePrecision(rawValue: precisionRaw),
                  period.matches(completionDate: completionDate, precision: precision)
            else { continue }

            let primary = authors.components(separatedBy: " & ").first ?? ""
            let keys = matchingKeys(localBookId: localBookId, isbn: isbn, workKey: workKey, title: title, primaryAuthor: primary)

            if let idx = match(keys) {
                if deduped[idx].source == .local {
                    deduped[idx].source = .both
                }
                if deduped[idx].rating == nil, let rating {
                    deduped[idx].rating = rating
                }
            } else {
                deduped.append(WrappedFinishedBook(
                    id: "history:\(historyId)",
                    title: title,
                    authors: authors,
                    workKey: workKey,
                    localBookId: localBookId,
                    coverSHA: nil,
                    completionDate: completionDate,
                    datePrecision: precision,
                    rating: rating,
                    source: .history
                ))
            }
        }

        deduped = deduped.indices.compactMap { aliases[$0].isEmpty ? nil : deduped[$0] }
        deduped.sort { lhs, rhs in
            let lDate = lhs.completionDate ?? ""
            let rDate = rhs.completionDate ?? ""
            if lDate != rDate { return lDate > rDate }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }

        let personality = ReaderPersonality.evaluate(
            readingSessionCount: readingSessionCount,
            lateNightSessionCount: lateNightSessionCount,
            morningSessionCount: morningSessionCount,
            activeDays: activeDays,
            daysWithAtLeastTenMinutes: daysWithTenMinutes,
            finishedCount: deduped.count
        )

        return ReadingWrappedReport(
            period: period,
            activeReadingSeconds: activeReadingSeconds,
            activeListeningSeconds: activeListeningSeconds,
            activeDays: activeDays,
            readingSessionCount: readingSessionCount,
            listeningSessionCount: listeningSessionCount,
            finishedBooks: deduped,
            personality: personality
        )
    }
}

public struct ShelfWork: Codable, Sendable, Equatable, Hashable {
    public var workKey: String
    public var title: String
    public var author: String

    public init(workKey: String? = nil, isbn: String? = nil, title: String, author: String = "") {
        let trimmedKey = workKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedKey.isEmpty {
            self.workKey = trimmedKey
        } else {
            let trimmedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
            let authors = trimmedAuthor.isEmpty ? [] : [Person(name: trimmedAuthor)]
            self.workKey = BookWorkKey.compute(isbn: isbn, title: title, authors: authors)
        }
        self.title = title
        self.author = author
    }
    public init(_ book: BookSummary, isbn: String? = nil) {
        let firstAuthor = book.authors.split(separator: ",").first.map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? ""
        self.init(isbn: isbn, title: book.title, author: firstAuthor)
    }
}


/// Edition-independent work identifier, so different files of the same book match.
public enum BookWorkKey {
    public static func compute(isbn: String?, title: String, authors: [Person]) -> String {
        if let isbn {
            let digits = isbn.filter { $0.isNumber || $0 == "X" || $0 == "x" }.uppercased()
            if digits.count == 10 || digits.count == 13 {
                return "isbn:\(digits)"
            }
        }
        let foldedTitle = fold(title)
        let foldedAuthor = fold(authors.first?.name ?? "")
        if foldedAuthor.isEmpty { return "work:\(foldedTitle)" }
        return "work:\(foldedTitle)|\(foldedAuthor)"
    }

    private static func fold(_ raw: String) -> String {
        let s = raw
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
        let cleaned = s.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(cleaned)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
