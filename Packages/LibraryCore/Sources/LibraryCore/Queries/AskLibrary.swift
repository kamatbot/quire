// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

/// Built-in structured and free-form query presets for local library Q&A.
public enum AskPresetKind: String, Sendable, Codable, Hashable, CaseIterable {
    case shortUnfinished
    case estimatedReadingTime
    case whatsNext
    case characterReminder
    case noteFromYearAgo
    case compareTwoBooks
}

/// Provenance tag distinguishing verbatim book passages, user notes, and library metadata.
public enum AskEvidenceSourceKind: String, Sendable, Codable, Hashable {
    case bookPassage
    case personalNote
    case libraryMetadata
}

/// Grounded citation backing an Ask Library answer.
public struct AskEvidenceCitation: Sendable, Codable, Hashable {
    public var bookId: String
    public var bookTitle: String
    public var authors: String
    public var chapterTitle: String?
    public var locator: String?
    public var progress: Double?
    public var excerpt: String
    public var sourceKind: AskEvidenceSourceKind

    public init(
        bookId: String,
        bookTitle: String,
        authors: String,
        chapterTitle: String? = nil,
        locator: String? = nil,
        progress: Double? = nil,
        excerpt: String,
        sourceKind: AskEvidenceSourceKind
    ) {
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.authors = authors
        self.chapterTitle = chapterTitle
        self.locator = locator
        self.progress = progress
        self.excerpt = excerpt
        self.sourceKind = sourceKind
    }
}

/// Answer returned by local-only structured or read-so-far library queries.
public struct AskLibraryAnswer: Sendable, Codable, Equatable {
    public var found: Bool
    public var headline: String
    public var body: String
    public var citations: [AskEvidenceCitation]
    public var metadataOnly: Bool

    public init(
        found: Bool,
        headline: String,
        body: String,
        citations: [AskEvidenceCitation],
        metadataOnly: Bool = false
    ) {
        self.found = found
        self.headline = headline
        self.body = body
        self.citations = citations
        self.metadataOnly = metadataOnly
    }

    public static let notFound = AskLibraryAnswer(
        found: false,
        headline: "I couldn’t find that",
        body: "I couldn’t find that in what you’ve read so far or in your notes.",
        citations: [],
        metadataOnly: false
    )
}

extension Library {
    private struct StoredLocator: Decodable {
        var spineIndex: Int
        var progression: Double
    }

    /// Runs deterministic, 100%-local structured presets without any network or AI calls.
    public func runStructuredAsk(
        _ preset: AskPresetKind,
        bookIds: [String] = [],
        queryText: String = "",
        now: Date = .now,
        calendar: Calendar = .current
    ) async throws -> AskLibraryAnswer {
        switch preset {
        case .shortUnfinished:
            let question = queryText.lowercased()
            let bucket: RescueTimeBucket = question.contains("15 min") ? .fifteenMinutes
                : question.contains("under an hour") ? .oneHour : .all
            return try await askShortUnfinished(bucket: bucket, now: now, calendar: calendar)
        case .estimatedReadingTime:
            return try await askEstimatedReadingTime(bookIds: bookIds, now: now, calendar: calendar)
        case .whatsNext:
            return try await askWhatsNext(now: now, calendar: calendar)
        case .noteFromYearAgo:
            return try await askNoteFromYearAgo(bookIds: bookIds, now: now, calendar: calendar)
        case .characterReminder:
            return try await searchReadSoFarAndNotes(question: queryText, bookIds: bookIds.isEmpty ? nil : bookIds)
        case .compareTwoBooks:
            return try await askCompareTwoBooks(bookIds: bookIds, queryText: queryText)
        }
    }

    /// Answers a natural-language question strictly from structured local metadata, read-so-far text, and separate user notes.
    /// Zero network calls and zero unread-chapter spoilers.
    public func askLibrary(
        question: String,
        bookIds: [String]? = nil,
        now: Date = .now,
        calendar: Calendar = .current
    ) async throws -> AskLibraryAnswer {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .notFound }

        if let preset = detectStructuredIntent(for: trimmed, bookIds: bookIds) {
            return try await runStructuredAsk(
                preset,
                bookIds: bookIds ?? [],
                queryText: trimmed,
                now: now,
                calendar: calendar
            )
        }

        return try await searchReadSoFarAndNotes(question: trimmed, bookIds: bookIds)
    }

    // MARK: - Structured Intent Detection

    private func detectStructuredIntent(for question: String, bookIds: [String]?) -> AskPresetKind? {
        let lower = question.lowercased()
        if let bookIds, bookIds.count == 2,
           lower.contains("compare") || lower.contains("difference") || lower.contains("versus") || lower.contains(" vs ") {
            return .compareTwoBooks
        }
        if lower.contains("year ago") || lower.contains("last year") || lower.contains("12 months ago") {
            return .noteFromYearAgo
        }
        if lower.contains("what's next") || lower.contains("whats next")
            || lower.contains("read next") || lower.contains("up next") || lower.contains("next book") {
            return .whatsNext
        }
        if lower.contains("how long") || lower.contains("reading time") || lower.contains("time left")
            || lower.contains("minutes left") || lower.contains("hours left") || lower.contains("finish this") {
            return .estimatedReadingTime
        }
        if lower.contains("short unfinished") || lower.contains("quick read") || lower.contains("short book")
            || lower.contains("15 min") || lower.contains("under an hour") {
            return .shortUnfinished
        }
        return nil
    }

    // MARK: - Structured Presets

    private func askShortUnfinished(bucket: RescueTimeBucket, now: Date, calendar: Calendar) async throws -> AskLibraryAnswer {
        let candidates = try await unfinishedRescueCandidates(bucket: bucket, now: now, limit: 20, calendar: calendar)
        guard !candidates.isEmpty else { return .notFound }

        let confident = candidates.filter { $0.confidence == .confident && $0.remainingMinutes != nil }
        let chosen: [RescueBookCandidate]
        if !confident.isEmpty {
            chosen = Array(confident.sorted { ($0.remainingMinutes ?? .max) < ($1.remainingMinutes ?? .max) }.prefix(5))
        } else {
            // Rank by lowest remaining progress/pages if pace data is unavailable, without fabricating minutes.
            chosen = Array(candidates.sorted { ($0.book.progress ?? 0) > ($1.book.progress ?? 0) }.prefix(5))
        }

        let citations = chosen.map { c in
            let pct = Int(((c.book.progress ?? 0) * 100).rounded())
            let timeText = c.remainingMinutes.map { "~\($0) min left" } ?? "reading pace unavailable"
            return AskEvidenceCitation(
                bookId: c.book.id,
                bookTitle: c.book.title,
                authors: c.book.authors,
                progress: c.book.progress,
                excerpt: "\(pct)% read · \(timeText)",
                sourceKind: .libraryMetadata
            )
        }
        let summaryLines = chosen.map { c in
            if let mins = c.remainingMinutes {
                return "\(c.book.title) (~\(mins) min left)"
            }
            return "\(c.book.title) (\(c.reasonLabel))"
        }
        return AskLibraryAnswer(
            found: true,
            headline: "Short unfinished books",
            body: summaryLines.joined(separator: "; "),
            citations: citations,
            metadataOnly: true
        )
    }

    private func askEstimatedReadingTime(bookIds: [String], now: Date, calendar: Calendar) async throws -> AskLibraryAnswer {
        let candidates = try await unfinishedRescueCandidates(bucket: .all, now: now, limit: .max, calendar: calendar)
        let target: RescueBookCandidate?
        if let firstId = bookIds.first {
            target = candidates.first { $0.book.id == firstId }
        } else {
            let snap = try await dailyPageSnapshot(now: now, calendar: calendar)
            if let current = snap.currentBook {
                target = candidates.first { $0.book.id == current.id } ?? RescueBookCandidate(
                    book: current,
                    remainingMinutes: snap.estimatedRemainingMinutes,
                    remainingPages: nil,
                    confidence: snap.estimatedRemainingMinutes == nil ? .insufficientEvidence : .confident,
                    daysSinceLastOpened: 0,
                    reasonLabel: "Current book"
                )
            } else {
                target = candidates.first
            }
        }

        guard let target else { return .notFound }

        let pct = Int(((target.book.progress ?? 0) * 100).rounded())
        let citation: AskEvidenceCitation
        let headline: String
        let body: String
        if target.confidence == .confident, let mins = target.remainingMinutes {
            headline = "About \(mins) minutes remaining in \(target.book.title)"
            if let pages = target.remainingPages {
                body = "Based on your reading sessions, \(target.book.title) (\(pct)% read) has about \(mins) minutes (\(pages) pages) remaining."
            } else {
                body = "Based on your reading sessions, \(target.book.title) (\(pct)% read) has about \(mins) minutes remaining."
            }
            citation = AskEvidenceCitation(
                bookId: target.book.id,
                bookTitle: target.book.title,
                authors: target.book.authors,
                progress: target.book.progress,
                excerpt: "\(pct)% read · ~\(mins) min left",
                sourceKind: .libraryMetadata
            )
        } else {
            headline = "Reading time estimate unavailable"
            body = "Not enough reading session data yet to estimate your pace reliably for \(target.book.title) (\(pct)% read)."
            citation = AskEvidenceCitation(
                bookId: target.book.id,
                bookTitle: target.book.title,
                authors: target.book.authors,
                progress: target.book.progress,
                excerpt: "\(pct)% read · insufficient reading pace evidence",
                sourceKind: .libraryMetadata
            )
        }

        return AskLibraryAnswer(
            found: true,
            headline: headline,
            body: body,
            citations: [citation],
            metadataOnly: true
        )
    }

    private func askWhatsNext(now: Date, calendar: Calendar) async throws -> AskLibraryAnswer {
        let upNextSeries = try await pool.read { db in
            try BookQuery(filter: .upNext, sort: .series).fetch(db, limit: 5)
        }
        let rescue = try await unfinishedRescueCandidates(bucket: .all, now: now, limit: 5, calendar: calendar)

        var seenIds = Set<String>()
        var citations: [AskEvidenceCitation] = []
        var parts: [String] = []

        for book in upNextSeries where seenIds.insert(book.id).inserted {
            let seriesLabel = book.series.map { "Next in \($0)" } ?? "Next in series"
            citations.append(AskEvidenceCitation(
                bookId: book.id,
                bookTitle: book.title,
                authors: book.authors,
                progress: book.progress,
                excerpt: seriesLabel,
                sourceKind: .libraryMetadata
            ))
            parts.append("\(book.title) (\(seriesLabel))")
        }

        for candidate in rescue where seenIds.insert(candidate.book.id).inserted {
            citations.append(AskEvidenceCitation(
                bookId: candidate.book.id,
                bookTitle: candidate.book.title,
                authors: candidate.book.authors,
                progress: candidate.book.progress,
                excerpt: candidate.reasonLabel,
                sourceKind: .libraryMetadata
            ))
            parts.append("\(candidate.book.title) (\(candidate.reasonLabel))")
        }

        guard !citations.isEmpty else { return .notFound }
        return AskLibraryAnswer(
            found: true,
            headline: "Up next in your library",
            body: parts.prefix(5).joined(separator: "; "),
            citations: Array(citations.prefix(5)),
            metadataOnly: true
        )
    }

    private func askNoteFromYearAgo(bookIds: [String], now: Date, calendar: Calendar) async throws -> AskLibraryAnswer {
        guard let oneYearAgo = calendar.date(byAdding: .year, value: -1, to: now) else {
            return .notFound
        }
        let targetTS = oneYearAgo.timeIntervalSince1970
        let windowRadius: Double = 60 * 86_400
        let minTS = targetTS - windowRadius
        let maxTS = targetTS + windowRadius

        let citations = try await pool.read { db -> [AskEvidenceCitation] in
            var clauses = [
                "a.deleted = 0",
                "b.deleted = 0",
                "a.type IN ('highlight', 'note')",
                "a.createdAt >= ?",
                "a.createdAt <= ?",
            ]
            var args: StatementArguments = [minTS, maxTS]
            if !bookIds.isEmpty {
                let marks = databaseQuestionMarks(count: bookIds.count)
                clauses.append("a.bookId IN (\(marks))")
                args += StatementArguments(bookIds)
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT a.id, a.bookId, b.title, b.authors, a.locator, a.text, a.note, a.createdAt
                FROM annotation a
                JOIN book b ON b.id = a.bookId
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY abs(a.createdAt - ?) ASC, a.id ASC
                LIMIT 5
                """, arguments: args + [targetTS])
            return rows.compactMap { row -> AskEvidenceCitation? in
                let bookId: String = row[1]
                let title: String = row[2]
                let authors: String = row[3]
                let locator: String = row[4]
                let quote: String? = row[5]
                let note: String? = row[6]
                let excerpt = [note, quote].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " — ")
                guard !excerpt.isEmpty else { return nil }
                return AskEvidenceCitation(
                    bookId: bookId,
                    bookTitle: title,
                    authors: authors,
                    locator: locator,
                    excerpt: excerpt,
                    sourceKind: .personalNote
                )
            }
        }

        guard !citations.isEmpty else { return .notFound }
        return AskLibraryAnswer(
            found: true,
            headline: "From your notes about a year ago",
            body: citations.map { "\($0.bookTitle): \($0.excerpt)" }.joined(separator: "\n"),
            citations: citations,
            metadataOnly: false
        )
    }

    // MARK: - Cross-Book Comparison & Read-So-Far Search

    private func askCompareTwoBooks(bookIds: [String], queryText: String) async throws -> AskLibraryAnswer {
        let distinctIds = Array(NSOrderedSet(array: bookIds).compactMap { $0 as? String })
        guard distinctIds.count == 2 else { return .notFound }

        let books = try await loadTargetBooks(bookIds: distinctIds)
        guard books.count == 2 else { return .notFound }

        let terms = Self.extractSearchTerms(from: queryText, extraIgnored: ["compare", "comparison", "between", "difference", "differences", "versus", "vs"])
        var passageCitations: [AskEvidenceCitation] = []
        var noteCitations: [AskEvidenceCitation] = []

        for book in books {
            if !terms.isEmpty {
                let hits = try await searchBookReadSoFar(book, terms: terms, limit: 2)
                passageCitations.append(contentsOf: hits)
                let notes = try await searchPersonalNotes(bookIds: [book.id], terms: terms, limit: 2)
                noteCitations.append(contentsOf: notes)
            } else {
                let pct = Int((book.progress * 100).rounded())
                let summaryExcerpt: String
                if book.progress <= 0 {
                    summaryExcerpt = "Unread (0% read)"
                } else {
                    let readChapters = try await readSoFarChapters(for: book)
                    let totalChars = readChapters.reduce(0) { $0 + $1.count }
                    summaryExcerpt = "\(pct)% read (\(totalChars) characters read so far)"
                }
                passageCitations.append(AskEvidenceCitation(
                    bookId: book.id,
                    bookTitle: book.title,
                    authors: book.authors,
                    progress: book.progress,
                    excerpt: summaryExcerpt,
                    sourceKind: .bookPassage
                ))
                let notes = try await searchPersonalNotes(bookIds: [book.id], terms: [], limit: 2)
                noteCitations.append(contentsOf: notes)
            }
        }

        if !terms.isEmpty, passageCitations.isEmpty, noteCitations.isEmpty {
            return .notFound
        }

        var sections: [String] = []
        if !passageCitations.isEmpty {
            let lines = passageCitations.map { "\($0.bookTitle): \($0.excerpt)" }.joined(separator: "\n")
            sections.append("From what you’ve read so far:\n\(lines)")
        }
        if !noteCitations.isEmpty {
            let lines = noteCitations.map { "\($0.bookTitle): \($0.excerpt)" }.joined(separator: "\n")
            sections.append("From your notes:\n\(lines)")
        }
        return AskLibraryAnswer(
            found: true,
            headline: "Comparing \(books[0].title) and \(books[1].title)",
            body: sections.joined(separator: "\n\n"),
            citations: passageCitations + noteCitations,
            metadataOnly: false
        )
    }

    private struct TargetBook {
        var id: String
        var title: String
        var authors: String
        var locator: String?
        var progress: Double
    }

    // ponytail: an unscoped question reads only the 40 most recently read books (each one unzips its chapters);
    // an FTS index built at import would lift the cap.
    private func loadTargetBooks(bookIds: [String]?) async throws -> [TargetBook] {
        try await pool.read { db in
            var clauses = ["b.deleted = 0"]
            var args: StatementArguments = []
            if let bookIds {
                guard !bookIds.isEmpty else { return [] }
                let marks = databaseQuestionMarks(count: bookIds.count)
                clauses.append("b.id IN (\(marks))")
                args += StatementArguments(bookIds)
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT b.id, b.title, b.authors, rs.locator, coalesce(rs.progress, 0)
                FROM book b
                LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY coalesce(rs.updatedAt, 0) DESC, b.id ASC
                \(bookIds == nil ? "LIMIT 40" : "")
                """, arguments: args)
            return rows.map {
                TargetBook(
                    id: $0[0],
                    title: $0[1],
                    authors: $0[2],
                    locator: $0[3],
                    progress: $0[4]
                )
            }
        }
    }

    private func searchReadSoFarAndNotes(question: String, bookIds: [String]?) async throws -> AskLibraryAnswer {
        let terms = Self.extractSearchTerms(from: question)
        guard !terms.isEmpty else { return .notFound }

        let targetBooks = try await loadTargetBooks(bookIds: bookIds)
        var passageCitations: [AskEvidenceCitation] = []
        for book in targetBooks {
            try Task.checkCancellation()
            // One unavailable or corrupt local copy must not hide evidence from other books.
            let hits = (try? await searchBookReadSoFar(book, terms: terms, limit: 3)) ?? []
            passageCitations.append(contentsOf: hits)
        }

        let noteCitations = try await searchPersonalNotes(bookIds: bookIds, terms: terms, limit: 5)
        let allCitations = passageCitations + noteCitations
        guard !allCitations.isEmpty else { return .notFound }

        var sections: [String] = []
        if !passageCitations.isEmpty {
            let text = passageCitations.map { c in
                let loc = c.chapterTitle.map { " (\($0))" } ?? ""
                return "\(c.bookTitle)\(loc): \(c.excerpt)"
            }.joined(separator: "\n")
            sections.append("From what you’ve read so far:\n\(text)")
        }
        if !noteCitations.isEmpty {
            let text = noteCitations.map { "\($0.bookTitle): \($0.excerpt)" }.joined(separator: "\n")
            sections.append("From your notes:\n\(text)")
        }

        return AskLibraryAnswer(
            found: true,
            headline: "Found in your library",
            body: sections.joined(separator: "\n\n"),
            citations: allCitations,
            metadataOnly: false
        )
    }

    /// Strictly clamps a book's text to what the user has read so far (`0..<spine` plus read prefix of `spine`).
    private func readSoFarChapters(for book: TargetBook) async throws -> [String] {
        guard book.progress > 0 else { return [] }
        let chapters = try await chapterTexts(of: book.id)
        guard !chapters.isEmpty else { return [] }

        if book.progress >= 1.0 {
            return chapters
        }

        // A broken or stale locator cannot establish a safe chapter boundary.
        // Clamping it to the last chapter revealed nearly the entire book.
        guard let json = book.locator, json.utf8.count < 4096,
              let decoded = try? JSONDecoder().decode(StoredLocator.self, from: Data(json.utf8)),
              chapters.indices.contains(decoded.spineIndex),
              (0...1).contains(decoded.progression) else { return [] }
        return Self.sliceReadSoFar(chapters: chapters, spine: decoded.spineIndex, progression: decoded.progression)
    }

    private func searchBookReadSoFar(_ book: TargetBook, terms: [String], limit: Int) async throws -> [AskEvidenceCitation] {
        let readChapters = try await readSoFarChapters(for: book)
        guard !readChapters.isEmpty else { return [] }

        let manifest = try await manifest(of: book.id)
        let tocTitles = Self.tocTitlesBySpine(manifest: manifest)

        struct ScoredHit {
            var score: Int
            var spineIndex: Int
            var snippet: String
        }
        var scored: [ScoredHit] = []

        for (spineIdx, chapter) in readChapters.enumerated() where !chapter.isEmpty {
            let normalizedChapter = Self.fold(chapter)
            // Find the best paragraph or sentence match in this chapter.
            let paragraphs = chapter.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if paragraphs.isEmpty {
                let count = terms.filter { normalizedChapter.contains($0) }.count
                if count > 0 {
                    scored.append(ScoredHit(score: count, spineIndex: spineIdx, snippet: String(chapter.prefix(240))))
                }
                continue
            }
            for para in paragraphs {
                let normPara = Self.fold(para)
                let matchedTerms = terms.filter { normPara.contains($0) }.count
                guard matchedTerms > 0 else { continue }
                let snippet = Self.excerpt(around: terms, in: para, maxLength: 240)
                scored.append(ScoredHit(score: matchedTerms, spineIndex: spineIdx, snippet: snippet))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.spineIndex < rhs.spineIndex
        }

        return scored.prefix(limit).map { hit in
            let chapterTitle = tocTitles[hit.spineIndex] ?? "Chapter \(hit.spineIndex + 1)"
            return AskEvidenceCitation(
                bookId: book.id,
                bookTitle: book.title,
                authors: book.authors,
                chapterTitle: chapterTitle,
                locator: "{\"spineIndex\":\(hit.spineIndex)}",
                progress: book.progress,
                excerpt: hit.snippet,
                sourceKind: .bookPassage
            )
        }
    }

    private func searchPersonalNotes(bookIds: [String]?, terms: [String], limit: Int) async throws -> [AskEvidenceCitation] {
        struct NoteRow: Sendable {
            var bookId: String
            var title: String
            var authors: String
            var locator: String
            var quote: String?
            var note: String?
            var progress: Double?
        }

        let rows = try await pool.read { db -> [NoteRow] in
            var clauses = ["a.deleted = 0", "b.deleted = 0", "a.type IN ('highlight', 'note')"]
            var args: StatementArguments = []
            if let bookIds {
                guard !bookIds.isEmpty else { return [] }
                let marks = databaseQuestionMarks(count: bookIds.count)
                clauses.append("a.bookId IN (\(marks))")
                args += StatementArguments(bookIds)
            }
            return try Row.fetchAll(db, sql: """
                SELECT a.bookId, b.title, b.authors, a.locator, a.text, a.note, rs.progress
                FROM annotation a
                JOIN book b ON b.id = a.bookId
                LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY a.createdAt DESC, a.id ASC
                """, arguments: args).map {
                    NoteRow(bookId: $0[0], title: $0[1], authors: $0[2], locator: $0[3], quote: $0[4], note: $0[5], progress: $0[6])
                }
        }

        var matches: [(score: Int, citation: AskEvidenceCitation)] = []
        for row in rows {
            let combined = [row.note, row.quote]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " — ")
            guard !combined.isEmpty else { continue }

            let score: Int
            if terms.isEmpty {
                score = 1
            } else {
                let folded = Self.fold(combined)
                score = terms.filter { folded.contains($0) }.count
                guard score > 0 else { continue }
            }

            matches.append((
                score,
                AskEvidenceCitation(
                    bookId: row.bookId,
                    bookTitle: row.title,
                    authors: row.authors,
                    locator: row.locator,
                    progress: row.progress,
                    excerpt: String(combined.prefix(240)),
                    sourceKind: .personalNote
                )
            ))
        }

        return matches
            .sorted { $0.score > $1.score }
            .prefix(limit)
            .map(\.citation)
    }

    // MARK: - Spoiler-Safe Slicing & Text Helpers

    private static func sliceReadSoFar(chapters: [String], spine: Int, progression: Double) -> [String] {
        guard chapters.indices.contains(spine) else {
            return Array(chapters.prefix(max(0, spine)))
        }
        let current = chapters[spine]
        let p = progression.isFinite ? min(max(progression, 0), 1) : 0
        var end = current.index(current.startIndex, offsetBy: Int(Double(current.count) * p))
        if end < current.endIndex, !current[end].isWhitespace {
            end = current[..<end].lastIndex(where: \.isWhitespace) ?? current.startIndex
        }
        let readPrefix = Array(chapters[..<spine]) + [String(current[..<end])]
        return stripUnreadTOCLines(readPrefix, later: chapters[(spine + 1)...])
    }

    /// Removes short lines that mirror headings in unread later chapters to avoid front-matter spoilers.
    private static func stripUnreadTOCLines(_ read: [String], later: ArraySlice<String>) -> [String] {
        func words<S: StringProtocol>(_ s: S) -> String {
            " " + s.lowercased().split(whereSeparator: { !$0.isLetter }).joined(separator: " ") + " "
        }
        let heads = later.map { words($0.prefix(300)) }
        guard !heads.isEmpty else { return read }
        return read.map { chapter in
            let lines = chapter.split(separator: "\n", omittingEmptySubsequences: false)
            let kept = lines.filter { line in
                let w = words(line)
                return line.count > 120 || w.filter(\.isLetter).count < 8 || !heads.contains { $0.contains(w) }
            }
            return kept.count == lines.count ? chapter : kept.joined(separator: "\n")
        }
    }

    private static func tocTitlesBySpine(manifest: BookManifest?) -> [Int: String] {
        guard let manifest else { return [:] }
        var hrefToSpine: [String: Int] = [:]
        for (i, item) in manifest.spine.enumerated() {
            hrefToSpine[item.href] = i
        }
        var out: [Int: String] = [:]
        func walk(_ entries: [BookManifest.TOCEntry]) {
            for entry in entries {
                let path = entry.href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? entry.href
                if let idx = hrefToSpine[path], !entry.title.isEmpty, out[idx] == nil {
                    out[idx] = entry.title
                }
                walk(entry.children)
            }
        }
        walk(manifest.toc)
        return out
    }

    private static func extractSearchTerms(from question: String, extraIgnored: Set<String> = []) -> [String] {
        let stopWords: Set<String> = [
            "who", "what", "where", "when", "why", "how", "did", "does", "do", "is", "are", "was", "were",
            "the", "a", "an", "in", "on", "at", "to", "of", "for", "and", "or", "with", "about", "from",
            "me", "my", "i", "you", "your", "remind", "remember", "tell", "find", "book", "books",
            "chapter", "note", "notes", "highlight", "highlights", "read", "so", "far", "this", "that",
            "happened", "happen", "say", "said", "character",
        ]
        let ignored = stopWords.union(extraIgnored)
        let folded = fold(question)
        let tokens = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        var unique: [String] = []
        var seen: Set<String> = []
        for token in tokens where token.count >= 2 && !ignored.contains(token) {
            if seen.insert(token).inserted {
                unique.append(token)
            }
        }
        return unique
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func excerpt(around terms: [String], in text: String, maxLength: Int) -> String {
        if text.count <= maxLength { return text }
        for term in terms {
            if let range = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                let start = text.index(range.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
                let end = text.index(start, offsetBy: maxLength, limitedBy: text.endIndex) ?? text.endIndex
                let prefix = start > text.startIndex ? "…" : ""
                let suffix = end < text.endIndex ? "…" : ""
                return prefix + text[start..<end].trimmingCharacters(in: .whitespacesAndNewlines) + suffix
            }
        }
        return String(text.prefix(maxLength)) + "…"
    }
}
