// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

public enum ReadingHistorySource: String, Codable, CaseIterable, Sendable {
    case goodreads
    case storygraph

    public var displayName: String {
        switch self {
        case .goodreads: "Goodreads"
        case .storygraph: "The StoryGraph"
        }
    }
}

public enum ReadingHistoryStatus: String, Codable, CaseIterable, Sendable {
    case finished
    case reading
    case toRead
    case dnf
}

public enum ReadingHistoryDatePrecision: String, Codable, CaseIterable, Sendable {
    case day
    case month
    case year
    case none
}

public struct ReadingHistoryCandidateBook: Identifiable, Sendable, Equatable, Codable, Hashable {
    public var id: String
    public var title: String
    public var authors: String
    public var isbn: String?
    public var workKey: String

    public init(id: String, title: String, authors: String, isbn: String?, workKey: String) {
        self.id = id
        self.title = title
        self.authors = authors
        self.isbn = isbn
        self.workKey = workKey
    }
}

public enum ReadingHistoryClassification: Sendable, Equatable {
    case new
    case duplicate
    case matchedLocalBook(ReadingHistoryCandidateBook)
    case ambiguousLocalBook(candidates: [ReadingHistoryCandidateBook])
    case unrecognized(reason: String)
}

public enum ReadingHistoryResolution: Sendable, Equatable, Hashable {
    case useExisting(bookId: String)
    case keepSeparate
    case skip
}

public struct ReadingHistoryPreviewRow: Identifiable, Sendable, Equatable {
    public var id: Int { rowIndex }
    public var rowIndex: Int
    public var source: ReadingHistorySource
    public var sourceKey: String
    public var title: String
    public var normalizedTitle: String
    public var authors: String
    public var normalizedAuthors: String
    public var isbn: String?
    public var workKey: String
    public var status: ReadingHistoryStatus
    public var rating: Double?
    public var ratingScale: Int?
    public var completionDate: String?
    public var datePrecision: ReadingHistoryDatePrecision
    public var readIndex: Int
    public var classification: ReadingHistoryClassification
    public var explanation: String
    public var hasMissingDate: Bool
    public var hasMissingRating: Bool

    public init(
        rowIndex: Int,
        source: ReadingHistorySource,
        sourceKey: String,
        title: String,
        normalizedTitle: String,
        authors: String,
        normalizedAuthors: String,
        isbn: String?,
        workKey: String,
        status: ReadingHistoryStatus,
        rating: Double?,
        ratingScale: Int?,
        completionDate: String?,
        datePrecision: ReadingHistoryDatePrecision,
        readIndex: Int,
        classification: ReadingHistoryClassification,
        explanation: String,
        hasMissingDate: Bool,
        hasMissingRating: Bool
    ) {
        self.rowIndex = rowIndex
        self.source = source
        self.sourceKey = sourceKey
        self.title = title
        self.normalizedTitle = normalizedTitle
        self.authors = authors
        self.normalizedAuthors = normalizedAuthors
        self.isbn = isbn
        self.workKey = workKey
        self.status = status
        self.rating = rating
        self.ratingScale = ratingScale
        self.completionDate = completionDate
        self.datePrecision = datePrecision
        self.readIndex = readIndex
        self.classification = classification
        self.explanation = explanation
        self.hasMissingDate = hasMissingDate
        self.hasMissingRating = hasMissingRating
    }
}

public struct ReadingHistoryPreview: Sendable, Equatable {
    public var fileName: String
    public var detectedSource: ReadingHistorySource?
    public var source: ReadingHistorySource
    public var rows: [ReadingHistoryPreviewRow]
    public var newCount: Int
    public var matchedCount: Int
    public var duplicateCount: Int
    public var ambiguousCount: Int
    public var unrecognizedCount: Int
    public var missingDateCount: Int
    public var missingRatingCount: Int

    public init(
        fileName: String,
        detectedSource: ReadingHistorySource?,
        source: ReadingHistorySource,
        rows: [ReadingHistoryPreviewRow]
    ) {
        self.fileName = fileName
        self.detectedSource = detectedSource
        self.source = source
        self.rows = rows
        var newC = 0
        var matchedC = 0
        var dupC = 0
        var ambigC = 0
        var unrecC = 0
        var missingDateC = 0
        var missingRatingC = 0
        for row in rows {
            if row.hasMissingDate { missingDateC += 1 }
            if row.hasMissingRating { missingRatingC += 1 }
            switch row.classification {
            case .new: newC += 1
            case .matchedLocalBook: matchedC += 1
            case .duplicate: dupC += 1
            case .ambiguousLocalBook: ambigC += 1
            case .unrecognized: unrecC += 1
            }
        }
        self.newCount = newC
        self.matchedCount = matchedC
        self.duplicateCount = dupC
        self.ambiguousCount = ambigC
        self.unrecognizedCount = unrecC
        self.missingDateCount = missingDateC
        self.missingRatingCount = missingRatingC
    }
}

public struct ReadingHistoryBatch: Identifiable, Sendable, Equatable, Codable, Hashable {
    public var id: String
    public var source: ReadingHistorySource
    public var fileName: String
    public var importedAt: Date
    public var addedCount: Int
    public var linkedCount: Int
    public var skippedCount: Int

    public init(
        id: String,
        source: ReadingHistorySource,
        fileName: String,
        importedAt: Date,
        addedCount: Int,
        linkedCount: Int,
        skippedCount: Int
    ) {
        self.id = id
        self.source = source
        self.fileName = fileName
        self.importedAt = importedAt
        self.addedCount = addedCount
        self.linkedCount = linkedCount
        self.skippedCount = skippedCount
    }
}

public struct ReadingHistoryRecord: Identifiable, Sendable, Equatable, Codable, Hashable {
    public var id: String
    public var batchId: String
    public var source: ReadingHistorySource
    public var sourceKey: String
    public var title: String
    public var normalizedTitle: String
    public var authors: String
    public var normalizedAuthors: String
    public var isbn: String?
    public var workKey: String
    public var localBookId: String?
    public var status: ReadingHistoryStatus
    public var rating: Double?
    public var ratingScale: Int?
    public var completionDate: String?
    public var datePrecision: ReadingHistoryDatePrecision
    public var readIndex: Int
    public var importedAt: Date
    public var userEdited: Bool

    public init(
        id: String,
        batchId: String,
        source: ReadingHistorySource,
        sourceKey: String,
        title: String,
        normalizedTitle: String,
        authors: String,
        normalizedAuthors: String,
        isbn: String?,
        workKey: String,
        localBookId: String?,
        status: ReadingHistoryStatus,
        rating: Double?,
        ratingScale: Int?,
        completionDate: String?,
        datePrecision: ReadingHistoryDatePrecision,
        readIndex: Int,
        importedAt: Date,
        userEdited: Bool
    ) {
        self.id = id
        self.batchId = batchId
        self.source = source
        self.sourceKey = sourceKey
        self.title = title
        self.normalizedTitle = normalizedTitle
        self.authors = authors
        self.normalizedAuthors = normalizedAuthors
        self.isbn = isbn
        self.workKey = workKey
        self.localBookId = localBookId
        self.status = status
        self.rating = rating
        self.ratingScale = ratingScale
        self.completionDate = completionDate
        self.datePrecision = datePrecision
        self.readIndex = readIndex
        self.importedAt = importedAt
        self.userEdited = userEdited
    }
}

public struct ReadingHistoryBatchReport: Sendable, Equatable {
    public var batch: ReadingHistoryBatch
    public var addedCount: Int
    public var linkedCount: Int
    public var skippedCount: Int
    public var insertedIds: [String]
    public var rowExplanations: [Int: String]

    public init(
        batch: ReadingHistoryBatch,
        addedCount: Int,
        linkedCount: Int,
        skippedCount: Int,
        insertedIds: [String],
        rowExplanations: [Int: String]
    ) {
        self.batch = batch
        self.addedCount = addedCount
        self.linkedCount = linkedCount
        self.skippedCount = skippedCount
        self.insertedIds = insertedIds
        self.rowExplanations = rowExplanations
    }
}

public enum ReadingHistoryImportError: Error, Sendable, Equatable, LocalizedError {
    case unreadableFile(String)
    case emptyFile
    case missingRequiredHeaders(String)
    case unrecognizedSource
    case recordNotFound
    case bookNotFound

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let msg): "Could not read CSV file: \(msg)"
        case .emptyFile: "The selected CSV file is empty."
        case .missingRequiredHeaders(let detail): "Malformed CSV headers: \(detail)"
        case .unrecognizedSource: "Could not detect Goodreads or StoryGraph CSV headers. Choose the source manually or check the file."
        case .recordNotFound: "Reading history record not found."
        case .bookNotFound: "Local book not found."
        }
    }
}

extension Library {
    public func previewReadingHistoryCSV(
        at url: URL,
        overrideSource: ReadingHistorySource? = nil
    ) async throws -> ReadingHistoryPreview {
        let parsed = try await Self.runOffMainActor {
            try ReadingHistoryParser.parseFile(at: url, overrideSource: overrideSource)
        }

        var snapshot = try await pool.read { db in
            try Self.loadHistoryMatchSnapshot(db)
        }

        var rows: [ReadingHistoryPreviewRow] = []
        rows.reserveCapacity(parsed.rows.count)
        for (i, row) in parsed.rows.enumerated() {
            if i & 255 == 0 {
                try Task.checkCancellation()
            }
            let classified = Self.classifyParsedRow(row, against: snapshot)
            rows.append(classified)
            if row.unrecognizedReason == nil { snapshot.history.insert(classified) }
        }

        return ReadingHistoryPreview(
            fileName: url.lastPathComponent,
            detectedSource: parsed.detectedSource,
            source: parsed.source,
            rows: rows
        )
    }

    public func commitReadingHistoryImport(
        _ preview: ReadingHistoryPreview,
        resolutions: [Int: ReadingHistoryResolution] = [:],
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> ReadingHistoryBatchReport {
        let total = preview.rows.count
        progress?(0, total)

        return try await pool.write { db in
            let batchId = UUID().uuidString
            let nowTS = Date().timeIntervalSince1970
            let fileName = String(preview.fileName.prefix(256))

            // Another window can finish an import while this preview is still on screen.
            var history = try HistoryIdentities(db)
            // Load valid local book IDs once for validating resolutions.
            let validBookIds = Set(try String.fetchAll(db, sql: "SELECT id FROM book WHERE deleted = 0"))

            try db.execute(sql: """
                INSERT INTO readingHistoryBatch (id, source, fileName, importedAt, addedCount, linkedCount, skippedCount)
                VALUES (?, ?, ?, ?, 0, 0, 0)
                """, arguments: [batchId, preview.source.rawValue, fileName, nowTS])

            var addedCount = 0
            var linkedCount = 0
            var skippedCount = 0
            var insertedIds: [String] = []
            var rowExplanations: [Int: String] = [:]

            for (idx, row) in preview.rows.enumerated() {
                if idx & 127 == 0 {
                    try Task.checkCancellation()
                    progress?(idx, total)
                }

                let resolution = resolutions[row.rowIndex]
                var shouldInsert = false
                var localBookId: String?
                var explanation = row.explanation

                switch row.classification {
                case .new:
                    if resolution == .skip {
                        explanation = "Skipped by user."
                    } else if case .useExisting(let bookId) = resolution, validBookIds.contains(bookId) {
                        shouldInsert = true
                        localBookId = bookId
                        explanation = "Linked to existing library book."
                    } else {
                        shouldInsert = true
                    }

                case .matchedLocalBook(let candidate):
                    switch resolution {
                    case .skip:
                        explanation = "Skipped by user."
                    case .keepSeparate:
                        shouldInsert = true
                        localBookId = nil
                        explanation = "Kept as separate history entry."
                    case .useExisting(let bookId):
                        if validBookIds.contains(bookId) {
                            shouldInsert = true
                            localBookId = bookId
                            explanation = "Linked to existing library book."
                        } else {
                            explanation = "Skipped: selected local book no longer exists."
                        }
                    case nil:
                        if validBookIds.contains(candidate.id) {
                            shouldInsert = true
                            localBookId = candidate.id
                        } else {
                            shouldInsert = true
                            localBookId = nil
                        }
                    }

                case .ambiguousLocalBook:
                    switch resolution {
                    case .useExisting(let bookId):
                        if validBookIds.contains(bookId) {
                            shouldInsert = true
                            localBookId = bookId
                            explanation = "Linked to existing library book."
                        } else {
                            explanation = "Skipped: selected local book no longer exists."
                        }
                    case .keepSeparate:
                        shouldInsert = true
                        localBookId = nil
                        explanation = "Kept as separate history entry."
                    case .skip, nil:
                        explanation = "Skipped ambiguous match."
                    }

                case .duplicate:
                    explanation = row.explanation

                case .unrecognized:
                    explanation = row.explanation
                }

                if shouldInsert {
                    if history.contains(row) {
                        shouldInsert = false
                        explanation = "Already imported since this preview was opened."
                    } else {
                        history.insert(row)
                    }
                }
                rowExplanations[row.rowIndex] = explanation

                guard shouldInsert else {
                    skippedCount += 1
                    continue
                }

                let recordId = UUID().uuidString
                try db.run("""
                    INSERT INTO readingHistory (
                        id, batchId, source, sourceKey, title, normalizedTitle,
                        authors, normalizedAuthors, isbn, workKey, localBookId,
                        status, rating, ratingScale, completionDate, datePrecision,
                        readIndex, importedAt, userEdited
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                    """, [
                        recordId, batchId, row.source.rawValue, row.sourceKey,
                        row.title, row.normalizedTitle, row.authors, row.normalizedAuthors,
                        row.isbn, row.workKey, localBookId,
                        row.status.rawValue, row.rating, row.ratingScale,
                        row.completionDate, row.datePrecision.rawValue,
                        row.readIndex, nowTS
                    ])
                addedCount += 1
                if localBookId != nil {
                    linkedCount += 1
                }
                insertedIds.append(recordId)
            }

            try db.execute(sql: """
                UPDATE readingHistoryBatch
                SET addedCount = ?, linkedCount = ?, skippedCount = ?
                WHERE id = ?
                """, arguments: [addedCount, linkedCount, skippedCount, batchId])

            try Task.checkCancellation()
            progress?(total, total)

            let batch = ReadingHistoryBatch(
                id: batchId,
                source: preview.source,
                fileName: fileName,
                importedAt: Date(timeIntervalSince1970: nowTS),
                addedCount: addedCount,
                linkedCount: linkedCount,
                skippedCount: skippedCount
            )
            return ReadingHistoryBatchReport(
                batch: batch,
                addedCount: addedCount,
                linkedCount: linkedCount,
                skippedCount: skippedCount,
                insertedIds: insertedIds,
                rowExplanations: rowExplanations
            )
        }
    }

    /// Deletes ONLY unedited (`userEdited = 0`) rows created by `batchId`. Preserves user-edited rows and removes the batch row if empty.
    @discardableResult
    public func undoReadingHistoryBatch(batchId: String) async throws -> Int {
        try await pool.write { db in
            try db.execute(
                sql: "DELETE FROM readingHistory WHERE batchId = ? AND userEdited = 0",
                arguments: [batchId]
            )
            let deleted = db.changesCount
            let remaining = try Int.fetchOne(
                db,
                sql: "SELECT count(*) FROM readingHistory WHERE batchId = ?",
                arguments: [batchId]
            ) ?? 0
            if remaining == 0 {
                try db.execute(sql: "DELETE FROM readingHistoryBatch WHERE id = ?", arguments: [batchId])
            }
            return deleted
        }
    }

    public func linkHistoryRecord(historyId: String, toBookId bookId: String) async throws {
        try await pool.write { db in
            let bookExists = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS (SELECT 1 FROM book WHERE id = ? AND deleted = 0)",
                arguments: [bookId]
            ) ?? false
            guard bookExists else { throw ReadingHistoryImportError.bookNotFound }

            try db.execute(
                sql: "UPDATE readingHistory SET localBookId = ?, userEdited = 1 WHERE id = ?",
                arguments: [bookId, historyId]
            )
            if db.changesCount == 0 {
                throw ReadingHistoryImportError.recordNotFound
            }
        }
    }

    public func readingHistoryRecords(batchId: String? = nil) async throws -> [ReadingHistoryRecord] {
        try await pool.read { db in
            let rows: [Row]
            if let batchId {
                rows = try Row.fetchAll(db, sql: """
                    SELECT * FROM readingHistory WHERE batchId = ?
                    ORDER BY importedAt DESC, completionDate DESC, title COLLATE NOCASE ASC
                    """, arguments: [batchId])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT * FROM readingHistory
                    ORDER BY importedAt DESC, completionDate DESC, title COLLATE NOCASE ASC
                    """)
            }
            return rows.compactMap { Self.decodeHistoryRecord($0) }
        }
    }

    public func readingHistoryBatches() async throws -> [ReadingHistoryBatch] {
        try await pool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM readingHistoryBatch ORDER BY importedAt DESC")
            return rows.compactMap { row -> ReadingHistoryBatch? in
                guard let source = ReadingHistorySource(rawValue: row["source"]) else { return nil }
                return ReadingHistoryBatch(
                    id: row["id"],
                    source: source,
                    fileName: row["fileName"],
                    importedAt: Date(timeIntervalSince1970: row["importedAt"]),
                    addedCount: row["addedCount"],
                    linkedCount: row["linkedCount"],
                    skippedCount: row["skippedCount"]
                )
            }
        }
    }

    private static func decodeHistoryRecord(_ row: Row) -> ReadingHistoryRecord? {
        guard let source = ReadingHistorySource(rawValue: row["source"]),
              let status = ReadingHistoryStatus(rawValue: row["status"]),
              let precision = ReadingHistoryDatePrecision(rawValue: row["datePrecision"])
        else { return nil }
        return ReadingHistoryRecord(
            id: row["id"],
            batchId: row["batchId"],
            source: source,
            sourceKey: row["sourceKey"],
            title: row["title"],
            normalizedTitle: row["normalizedTitle"],
            authors: row["authors"],
            normalizedAuthors: row["normalizedAuthors"],
            isbn: row["isbn"],
            workKey: row["workKey"],
            localBookId: row["localBookId"],
            status: status,
            rating: row["rating"],
            ratingScale: row["ratingScale"],
            completionDate: row["completionDate"],
            datePrecision: precision,
            readIndex: row["readIndex"],
            importedAt: Date(timeIntervalSince1970: row["importedAt"]),
            userEdited: row["userEdited"]
        )
    }

    private static func runOffMainActor<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility) {
            try work()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Matching

    private struct ExactHistoryKey: Hashable {
        var source: String
        var sourceKey: String
        var readIndex: Int
    }

    private struct ISBNReadKey: Hashable {
        var isbn: String
        var readIndex: Int
    }

    private struct HistoryMatchSnapshot {
        var history: HistoryIdentities
        var localByISBN: [String: [ReadingHistoryCandidateBook]]
        var localByTitleAuthorKey: [String: [ReadingHistoryCandidateBook]]
        var localByNormalizedTitle: [String: [ReadingHistoryCandidateBook]]
    }

    private struct HistoryIdentities {
        var exact = Set<ExactHistoryKey>()
        var isbnReads = Set<ISBNReadKey>()

        init(_ db: Database) throws {
            let cursor = try Row.fetchCursor(db, sql: "SELECT source, sourceKey, readIndex, isbn FROM readingHistory")
            while let row = try cursor.next() {
                insert(source: row[0], key: row[1], index: row[2], isbn: row[3])
            }
        }

        mutating func insert(_ row: ReadingHistoryPreviewRow) {
            insert(source: row.source.rawValue, key: row.sourceKey, index: row.readIndex, isbn: row.isbn)
        }

        private mutating func insert(source: String, key: String, index: Int, isbn: String?) {
            exact.insert(ExactHistoryKey(source: source, sourceKey: key, readIndex: index))
            if let isbn {
                for eq in ReadingHistoryParser.equivalentISBNs(for: isbn) {
                    isbnReads.insert(ISBNReadKey(isbn: eq, readIndex: index))
                }
            }
        }

        func contains(_ row: ReadingHistoryPreviewRow) -> Bool {
            exact.contains(ExactHistoryKey(source: row.source.rawValue, sourceKey: row.sourceKey, readIndex: row.readIndex))
                || row.isbn.map { isbnReads.contains(ISBNReadKey(isbn: $0, readIndex: row.readIndex)) } == true
        }
    }

    private static func loadHistoryMatchSnapshot(_ db: Database) throws -> HistoryMatchSnapshot {
        // Load primary author from bookAuthor(position = 0) when present so workKey matches BookWorkKey.compute.
        let bookRows = try Row.fetchAll(db, sql: """
            SELECT b.id, b.title, b.authors, b.isbn, a.name AS firstAuthor
            FROM book b
            LEFT JOIN bookAuthor ba ON ba.bookId = b.id AND ba.position = 0
            LEFT JOIN author a ON a.id = ba.authorId
            WHERE b.deleted = 0
            """)

        var localByISBN: [String: [ReadingHistoryCandidateBook]] = [:]
        var localByTitleAuthorKey: [String: [ReadingHistoryCandidateBook]] = [:]
        var localByNormalizedTitle: [String: [ReadingHistoryCandidateBook]] = [:]

        for row in bookRows {
            let id: String = row[0]
            let title: String = row[1]
            let authorsDisplay: String = row[2]
            let rawISBN: String? = row[3]
            let firstAuthor: String? = row[4]

            let primaryAuthor = firstAuthor ?? authorsDisplay.components(separatedBy: " & ").first ?? ""
            let authorPeople = primaryAuthor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? []
                : [Person(name: primaryAuthor)]
            let validatedISBN = rawISBN.flatMap(ReadingHistoryParser.validateISBN)
            let workKey = BookWorkKey.compute(isbn: validatedISBN, title: title, authors: authorPeople)
            let candidate = ReadingHistoryCandidateBook(
                id: id,
                title: title,
                authors: authorsDisplay,
                isbn: validatedISBN ?? rawISBN,
                workKey: workKey
            )

            if let validatedISBN {
                for eq in ReadingHistoryParser.equivalentISBNs(for: validatedISBN) {
                    localByISBN[eq, default: []].append(candidate)
                }
            }
            let titleAuthorKey = BookWorkKey.compute(isbn: nil, title: title, authors: authorPeople)
            if titleAuthorKey != "work:" {
                localByTitleAuthorKey[titleAuthorKey, default: []].append(candidate)
            }
            let normTitle = ReadingHistoryParser.fold(title)
            if !normTitle.isEmpty {
                localByNormalizedTitle[normTitle, default: []].append(candidate)
            }
        }

        return HistoryMatchSnapshot(
            history: try HistoryIdentities(db),
            localByISBN: localByISBN,
            localByTitleAuthorKey: localByTitleAuthorKey,
            localByNormalizedTitle: localByNormalizedTitle
        )
    }

    private static func classifyParsedRow(
        _ row: ReadingHistoryParser.ParsedRow,
        against snapshot: HistoryMatchSnapshot
    ) -> ReadingHistoryPreviewRow {
        let classification: ReadingHistoryClassification
        let explanation: String

        if let errorReason = row.unrecognizedReason {
            classification = .unrecognized(reason: errorReason)
            explanation = errorReason
        } else if snapshot.history.exact.contains(
            ExactHistoryKey(source: row.source.rawValue, sourceKey: row.sourceKey, readIndex: row.readIndex)
        ) {
            classification = .duplicate
            explanation = "Already in reading history or repeated in this file."
        } else if let isbn = row.isbn,
                  ReadingHistoryParser.equivalentISBNs(for: isbn).contains(where: {
                      snapshot.history.isbnReads.contains(ISBNReadKey(isbn: $0, readIndex: row.readIndex))
                  }) {
            classification = .duplicate
            explanation = "Duplicate ISBN (\(isbn), read \(row.readIndex)) already in reading history."
        } else {
            // Priority 2: validated ISBN against local books
            var isbnMatches: [ReadingHistoryCandidateBook] = []
            if let isbn = row.isbn {
                var seenIds = Set<String>()
                for eq in ReadingHistoryParser.equivalentISBNs(for: isbn) {
                    for candidate in snapshot.localByISBN[eq] ?? [] where seenIds.insert(candidate.id).inserted {
                        isbnMatches.append(candidate)
                    }
                }
            }

            if isbnMatches.count == 1, let match = isbnMatches.first {
                classification = .matchedLocalBook(match)
                explanation = "Matched local book by ISBN (\(match.title))."
            } else if isbnMatches.count > 1 {
                classification = .ambiguousLocalBook(candidates: isbnMatches)
                explanation = "Multiple local books share ISBN \(row.isbn ?? "")."
            } else {
                // Priority 3: normalized title + author (`BookWorkKey.compute`)
                let titleAuthorMatches = row.hasAuthor
                    ? (snapshot.localByTitleAuthorKey[row.titleAuthorKey] ?? [])
                    : []

                if titleAuthorMatches.count == 1, let match = titleAuthorMatches.first {
                    classification = .matchedLocalBook(match)
                    explanation = "Matched local book by title and author (\(match.title))."
                } else if titleAuthorMatches.count > 1 {
                    classification = .ambiguousLocalBook(candidates: titleAuthorMatches)
                    explanation = "Multiple local books match title and author."
                } else {
                    let titleOnlyMatches = snapshot.localByNormalizedTitle[row.normalizedTitle] ?? []
                    if !titleOnlyMatches.isEmpty {
                        classification = .ambiguousLocalBook(candidates: titleOnlyMatches)
                        explanation = "Title matches local library with differing or missing author."
                    } else {
                        classification = .new
                        explanation = "New reading history entry."
                    }
                }
            }
        }

        return ReadingHistoryPreviewRow(
            rowIndex: row.rowIndex,
            source: row.source,
            sourceKey: row.sourceKey,
            title: row.title,
            normalizedTitle: row.normalizedTitle,
            authors: row.authors,
            normalizedAuthors: row.normalizedAuthors,
            isbn: row.isbn,
            workKey: row.workKey,
            status: row.status,
            rating: row.rating,
            ratingScale: row.ratingScale,
            completionDate: row.completionDate,
            datePrecision: row.datePrecision,
            readIndex: row.readIndex,
            classification: classification,
            explanation: explanation,
            hasMissingDate: row.status == .finished && row.completionDate == nil,
            hasMissingRating: row.rating == nil
        )
    }
}

// MARK: - Streaming CSV Parser & Field Normalization

enum ReadingHistoryParser {
    struct ParsedRow: Sendable {
        var rowIndex: Int
        var source: ReadingHistorySource
        var sourceKey: String
        var title: String
        var normalizedTitle: String
        var authors: String
        var normalizedAuthors: String
        var isbn: String?
        var workKey: String
        var titleAuthorKey: String
        var hasAuthor: Bool
        var status: ReadingHistoryStatus
        var rating: Double?
        var ratingScale: Int?
        var completionDate: String?
        var datePrecision: ReadingHistoryDatePrecision
        var readIndex: Int
        var unrecognizedReason: String?
    }

    struct ParsedFile: Sendable {
        var detectedSource: ReadingHistorySource?
        var source: ReadingHistorySource
        var rows: [ParsedRow]
    }

    private static let utcGregorian: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return c
    }()

    static func parseFile(at url: URL, overrideSource: ReadingHistorySource?) throws -> ParsedFile {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ReadingHistoryImportError.unreadableFile(error.localizedDescription)
        }
        defer { try? handle.close() }

        var headers: [String]?
        var headerIndex: [String: Int] = [:]
        var detectedSource: ReadingHistorySource?
        var activeSource: ReadingHistorySource = overrideSource ?? .goodreads
        var rows: [ParsedRow] = []
        struct Occurrence: Hashable {
            let sourceKey: String
            let readCount: Int
            let completionDate: String?
        }
        var seenOccurrences: [Occurrence: Int] = [:]
        var seenSourceKeyMaxReadIndex: [String: Int] = [:]
        var rowNumber = 0

        try streamCSV(from: handle) { rawFields, malformedReason in
            if rowNumber & 255 == 0 {
                try Task.checkCancellation()
            }

            if headers == nil {
                // Skip leading completely empty lines before header.
                if rawFields.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    return
                }
                let cleaned = rawFields.map {
                    $0.replacingOccurrences(of: "\u{FEFF}", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let normalized = cleaned.map { $0.lowercased() }
                guard normalized.contains("title") else {
                    throw ReadingHistoryImportError.missingRequiredHeaders("Missing required 'Title' column.")
                }
                detectedSource = detectSource(headers: normalized)
                if let overrideSource {
                    activeSource = overrideSource
                } else if let detectedSource {
                    activeSource = detectedSource
                } else {
                    throw ReadingHistoryImportError.unrecognizedSource
                }
                headers = normalized
                for (i, h) in normalized.enumerated() where headerIndex[h] == nil {
                    headerIndex[h] = i
                }
                return
            }

            // Skip completely blank lines in the body.
            if malformedReason == nil && rawFields.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                return
            }

            let expectedCount = headers!.count
            let currentIndex = rowNumber
            rowNumber += 1

            if let malformedReason {
                rows.append(unrecognizedRow(rowIndex: currentIndex, source: activeSource, reason: malformedReason))
                return
            }

            // Extra non-empty columns beyond header count indicate unquoted commas shifted the row.
            if rawFields.count > expectedCount {
                let extra = rawFields[expectedCount...].contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if extra {
                    rows.append(unrecognizedRow(
                        rowIndex: currentIndex,
                        source: activeSource,
                        reason: "Malformed CSV row (expected \(expectedCount) columns, found \(rawFields.count))."
                    ))
                    return
                }
            }

            var parsed = parseDataRow(
                fields: rawFields,
                headerIndex: headerIndex,
                rowIndex: currentIndex,
                source: activeSource
            )
            guard parsed.unrecognizedReason == nil else {
                rows.append(parsed)
                return
            }
            // One StoryGraph row can describe several completed reads. Do not invent
            // dates from an aggregate count or count an open-ended range as a finish.
            var dates: [(date: String?, precision: ReadingHistoryDatePrecision)] = []
            if activeSource == .storygraph {
                let ranges = field("dates read", in: rawFields, headerIndex: headerIndex)
                for range in ranges.split(separator: ",") {
                    let completion = parseCompletionDate(String(range))
                    if completion.date != nil { dates.append(completion) }
                }
            }
            if dates.isEmpty || (parsed.completionDate != nil && !dates.contains(where: { $0.date == parsed.completionDate })) {
                dates.append((parsed.completionDate, parsed.datePrecision))
            }
            if parsed.status != .finished { dates = [(parsed.completionDate, parsed.datePrecision)] }
            dates.sort { ($0.date ?? "") < ($1.date ?? "") }
            let firstIndex = max(1, parsed.readIndex - (dates.count - 1))
            for (offset, completion) in dates.enumerated() {
                let occurrence = Occurrence(sourceKey: parsed.sourceKey, readCount: firstIndex + offset, completionDate: completion.date)
                let previous = seenSourceKeyMaxReadIndex[parsed.sourceKey] ?? 0
                let index = seenOccurrences[occurrence] ?? max(occurrence.readCount, previous + 1)
                seenOccurrences[occurrence] = index
                seenSourceKeyMaxReadIndex[parsed.sourceKey] = max(previous, index)
                parsed.readIndex = index
                parsed.completionDate = completion.date
                parsed.datePrecision = completion.precision
                parsed.rowIndex = rows.count
                rows.append(parsed)
            }
            rowNumber = rows.count
        }

        if headers == nil {
            throw ReadingHistoryImportError.emptyFile
        }

        return ParsedFile(detectedSource: detectedSource, source: activeSource, rows: rows)
    }

    /// Streams RFC-4180 CSV rows from `handle` in 64 KB chunks over raw UTF-8 bytes so multi-byte emoji never split across buffers.
    static func streamCSV(
        from handle: FileHandle,
        onRow: ([String], String?) throws -> Void
    ) throws {
        let chunkSize = 65_536
        enum State {
            case atFieldStart
            case inUnquotedField
            case inQuotedField
            case afterQuoteInQuotedField
        }

        var state: State = .atFieldStart
        var skipNextLF = false
        var stripBOM = true
        var fieldBytes: [UInt8] = []
        fieldBytes.reserveCapacity(256)
        var currentRow: [String] = []
        var rowMalformedReason: String?

        func finishField() {
            currentRow.append(String(decoding: fieldBytes, as: UTF8.self))
            fieldBytes.removeAll(keepingCapacity: true)
        }

        func finishRow() throws {
            try onRow(currentRow, rowMalformedReason)
            currentRow.removeAll(keepingCapacity: true)
            rowMalformedReason = nil
        }

        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }

            var startIndex = chunk.startIndex
            if stripBOM {
                stripBOM = false
                if chunk.count >= 3,
                   chunk[startIndex] == 0xEF,
                   chunk[startIndex + 1] == 0xBB,
                   chunk[startIndex + 2] == 0xBF {
                    startIndex = chunk.index(startIndex, offsetBy: 3)
                }
            }

            for byte in chunk[startIndex...] {
                if skipNextLF {
                    skipNextLF = false
                    if byte == 0x0A {
                        continue
                    }
                }

                switch state {
                case .atFieldStart:
                    switch byte {
                    case 0x22: // "
                        state = .inQuotedField
                    case 0x2C: // ,
                        finishField()
                    case 0x0D: // \r
                        finishField()
                        try finishRow()
                        skipNextLF = true
                    case 0x0A: // \n
                        finishField()
                        try finishRow()
                    default:
                        fieldBytes.append(byte)
                        state = .inUnquotedField
                    }

                case .inUnquotedField:
                    switch byte {
                    case 0x2C: // ,
                        finishField()
                        state = .atFieldStart
                    case 0x0D: // \r
                        finishField()
                        try finishRow()
                        state = .atFieldStart
                        skipNextLF = true
                    case 0x0A: // \n
                        finishField()
                        try finishRow()
                        state = .atFieldStart
                    default:
                        fieldBytes.append(byte)
                    }

                case .inQuotedField:
                    if byte == 0x22 { // "
                        state = .afterQuoteInQuotedField
                    } else {
                        fieldBytes.append(byte)
                    }

                case .afterQuoteInQuotedField:
                    switch byte {
                    case 0x22: // escaped quote ""
                        fieldBytes.append(0x22)
                        state = .inQuotedField
                    case 0x2C: // ,
                        finishField()
                        state = .atFieldStart
                    case 0x0D: // \r
                        finishField()
                        try finishRow()
                        state = .atFieldStart
                        skipNextLF = true
                    case 0x0A: // \n
                        finishField()
                        try finishRow()
                        state = .atFieldStart
                    case 0x20, 0x09:
                        // Tolerate trailing whitespace between closing quote and delimiter.
                        break
                    default:
                        if rowMalformedReason == nil {
                            rowMalformedReason = "Malformed CSV row (unexpected character after closing quote)."
                        }
                        fieldBytes.append(byte)
                        state = .inUnquotedField
                    }
                }
            }
        }

        switch state {
        case .inQuotedField:
            if rowMalformedReason == nil {
                rowMalformedReason = "Malformed CSV row (unclosed quote)."
            }
            finishField()
            try finishRow()
        case .inUnquotedField, .afterQuoteInQuotedField:
            finishField()
            try finishRow()
        case .atFieldStart:
            if !currentRow.isEmpty {
                finishField()
                try finishRow()
            }
        }
    }

    static func detectSource(headers: [String]) -> ReadingHistorySource? {
        let set = Set(headers)
        let goodreadsHits = [
            "book id",
            "exclusive shelf",
            "my rating",
            "date read",
            "author l-f",
            "isbn13",
            "bookshelves",
        ].filter { set.contains($0) }.count

        let storygraphHits = [
            "read status",
            "star rating",
            "isbn/uid",
            "dates read",
            "last date read",
            "authors",
            "moods",
            "pace",
        ].filter { set.contains($0) }.count

        if set.contains("read status") || set.contains("star rating") || set.contains("isbn/uid") || set.contains("dates read") {
            return .storygraph
        }
        if set.contains("book id") && (set.contains("exclusive shelf") || set.contains("my rating") || set.contains("date read")) {
            return .goodreads
        }
        if goodreadsHits > storygraphHits && goodreadsHits >= 2 { return .goodreads }
        if storygraphHits > goodreadsHits && storygraphHits >= 2 { return .storygraph }
        return nil
    }

    private static func unrecognizedRow(rowIndex: Int, source: ReadingHistorySource, reason: String) -> ParsedRow {
        ParsedRow(
            rowIndex: rowIndex,
            source: source,
            sourceKey: "",
            title: "",
            normalizedTitle: "",
            authors: "",
            normalizedAuthors: "",
            isbn: nil,
            workKey: "",
            titleAuthorKey: "",
            hasAuthor: false,
            status: .toRead,
            rating: nil,
            ratingScale: nil,
            completionDate: nil,
            datePrecision: .none,
            readIndex: 1,
            unrecognizedReason: reason
        )
    }

    private static func field(_ name: String, in fields: [String], headerIndex: [String: Int]) -> String {
        guard let idx = headerIndex[name], idx < fields.count else { return "" }
        return fields[idx].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseDataRow(
        fields: [String],
        headerIndex: [String: Int],
        rowIndex: Int,
        source: ReadingHistorySource
    ) -> ParsedRow {
        // Keep literal title/author text intact (even leading '=', '+', '-', '@'); never evaluate expressions.
        let title = field("title", in: fields, headerIndex: headerIndex)
        guard !title.isEmpty else {
            return unrecognizedRow(rowIndex: rowIndex, source: source, reason: "Missing title.")
        }

        let authorPeople: [Person]
        switch source {
        case .goodreads:
            let primary = field("author", in: fields, headerIndex: headerIndex)
            let additional = field("additional authors", in: fields, headerIndex: headerIndex)
            var names: [String] = []
            if !primary.isEmpty { names.append(primary) }
            if !additional.isEmpty {
                for part in additional.split(separator: ",") {
                    let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { names.append(trimmed) }
                }
            }
            authorPeople = names.map { Person(name: $0) }
        case .storygraph:
            let rawAuthors = field("authors", in: fields, headerIndex: headerIndex)
            let fallbackAuthor = rawAuthors.isEmpty ? field("author", in: fields, headerIndex: headerIndex) : rawAuthors
            let names = fallbackAuthor.split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            authorPeople = names.map { Person(name: $0) }
        }

        let authorsDisplay = authorPeople.map(\.name).joined(separator: " & ")

        // ISBN unwrapping (handles Goodreads `="0140449132"`) & strict ISBN-10/ISBN-13 validation.
        let validatedISBN: String?
        let rawUIDForSourceKey: String
        switch source {
        case .goodreads:
            let isbn13 = validateISBN(field("isbn13", in: fields, headerIndex: headerIndex))
            let isbn10 = validateISBN(field("isbn", in: fields, headerIndex: headerIndex))
            validatedISBN = isbn13 ?? isbn10
            rawUIDForSourceKey = ""
        case .storygraph:
            let rawUID = unwrapSpreadsheetString(field("isbn/uid", in: fields, headerIndex: headerIndex))
            let fallback = rawUID.isEmpty ? unwrapSpreadsheetString(field("isbn", in: fields, headerIndex: headerIndex)) : rawUID
            validatedISBN = validateISBN(fallback)
            rawUIDForSourceKey = fallback
        }

        let workKey = BookWorkKey.compute(isbn: validatedISBN, title: title, authors: authorPeople)
        let titleAuthorKey = BookWorkKey.compute(isbn: nil, title: title, authors: authorPeople)

        let status: ReadingHistoryStatus
        switch source {
        case .goodreads:
            let exclusive = field("exclusive shelf", in: fields, headerIndex: headerIndex).lowercased()
            let shelves = field("bookshelves", in: fields, headerIndex: headerIndex)
                .lowercased()
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if exclusive == "dnf" || exclusive == "did-not-finish" ||
                shelves.contains("dnf") || shelves.contains("did-not-finish") {
                status = .dnf
            } else if exclusive == "read" {
                status = .finished
            } else if exclusive == "currently-reading" {
                status = .reading
            } else {
                status = .toRead
            }
        case .storygraph:
            let rawStatus = field("read status", in: fields, headerIndex: headerIndex).lowercased()
            switch rawStatus {
            case "read", "finished": status = .finished
            case "currently-reading", "reading": status = .reading
            case "to-read", "toread": status = .toRead
            case "did-not-finish", "dnf": status = .dnf
            default: status = .toRead
            }
        }

        let rating: Double?
        let ratingScale: Int?
        switch source {
        case .goodreads:
            let raw = field("my rating", in: fields, headerIndex: headerIndex)
            if let value = Double(raw), value > 0, value <= 5 {
                rating = value
                ratingScale = 5
            } else {
                rating = nil
                ratingScale = nil
            }
        case .storygraph:
            let raw = field("star rating", in: fields, headerIndex: headerIndex)
            if let value = Double(raw), value > 0, value <= 5 {
                rating = value
                ratingScale = 5
            } else {
                rating = nil
                ratingScale = nil
            }
        }

        let parsedDate: (date: String?, precision: ReadingHistoryDatePrecision)
        switch source {
        case .goodreads:
            parsedDate = parseCompletionDate(field("date read", in: fields, headerIndex: headerIndex))
        case .storygraph:
            let lastDate = parseCompletionDate(field("last date read", in: fields, headerIndex: headerIndex))
            if lastDate.date != nil {
                parsedDate = lastDate
            } else {
                parsedDate = parseCompletionDate(field("dates read", in: fields, headerIndex: headerIndex))
            }
        }

        let sourceKey: String
        switch source {
        case .goodreads:
            let bookId = unwrapSpreadsheetString(field("book id", in: fields, headerIndex: headerIndex))
            sourceKey = bookId.isEmpty ? workKey : bookId
        case .storygraph:
            if let validatedISBN {
                sourceKey = "isbn:\(validatedISBN)"
            } else if !rawUIDForSourceKey.isEmpty {
                sourceKey = "uid:\(rawUIDForSourceKey)"
            } else {
                sourceKey = workKey
            }
        }

        let count = field("read count", in: fields, headerIndex: headerIndex)
        guard let parsedCount = Int(count.isEmpty ? "1" : count), (0...Int.max / 2).contains(parsedCount) else {
            return unrecognizedRow(rowIndex: rowIndex, source: source, reason: "Invalid read count.")
        }
        let readIndex = max(1, parsedCount)

        return ParsedRow(
            rowIndex: rowIndex,
            source: source,
            sourceKey: sourceKey,
            title: title,
            normalizedTitle: fold(title),
            authors: authorsDisplay,
            normalizedAuthors: fold(authorsDisplay),
            isbn: validatedISBN,
            workKey: workKey,
            titleAuthorKey: titleAuthorKey,
            hasAuthor: !authorPeople.isEmpty,
            status: status,
            rating: rating,
            ratingScale: ratingScale,
            completionDate: parsedDate.date,
            datePrecision: parsedDate.precision,
            readIndex: readIndex,
            unrecognizedReason: nil
        )
    }

    /// Unwraps Goodreads `="0140449132"` wrappers as inert text without evaluating expressions.
    static func unwrapSpreadsheetString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("=\""), trimmed.hasSuffix("\""), trimmed.count >= 3 {
            return String(trimmed.dropFirst(2).dropLast(1)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    /// Validates ISBN-10 and ISBN-13 checksums, preserving leading zeroes.
    static func validateISBN(_ raw: String) -> String? {
        let unwrapped = unwrapSpreadsheetString(raw)
        let compact = unwrapped.filter { $0.isASCII && ($0.isNumber || $0 == "X" || $0 == "x") }.uppercased()
        if compact.count == 10 {
            let chars = Array(compact)
            var sum = 0
            for (i, ch) in chars.enumerated() {
                let value: Int
                if i == 9 && ch == "X" {
                    value = 10
                } else if let d = ch.wholeNumberValue, d >= 0 && d <= 9 {
                    value = d
                } else {
                    return nil
                }
                sum += (10 - i) * value
            }
            return sum % 11 == 0 ? compact : nil
        }
        if compact.count == 13 {
            guard compact.hasPrefix("978") || compact.hasPrefix("979") else { return nil }
            let chars = Array(compact)
            var sum = 0
            for (i, ch) in chars.enumerated() {
                guard let d = ch.wholeNumberValue, d >= 0 && d <= 9 else { return nil }
                sum += (i % 2 == 0 ? 1 : 3) * d
            }
            return sum % 10 == 0 ? compact : nil
        }
        return nil
    }

    static func equivalentISBNs(for isbn: String) -> [String] {
        var out = [isbn]
        if isbn.count == 10 {
            let core = "978" + isbn.dropLast()
            var sum = 0
            for (i, ch) in core.enumerated() {
                if let d = ch.wholeNumberValue {
                    sum += (i % 2 == 0 ? 1 : 3) * d
                }
            }
            let check = (10 - (sum % 10)) % 10
            out.append(core + String(check))
        } else if isbn.count == 13 && isbn.hasPrefix("978") {
            let core = String(isbn.dropFirst(3).dropLast())
            var sum = 0
            for (i, ch) in core.enumerated() {
                if let d = ch.wholeNumberValue {
                    sum += (10 - i) * d
                }
            }
            let rem = (11 - (sum % 11)) % 11
            let check = rem == 10 ? "X" : String(rem)
            out.append(core + check)
        }
        return out
    }

    static func parseCompletionDate(_ raw: String) -> (date: String?, precision: ReadingHistoryDatePrecision) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, .none) }

        // StoryGraph Dates Read can list comma-separated ranges; take the final non-empty segment.
        let candidate: String
        if trimmed.contains(",") {
            let parts = trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            candidate = parts.last ?? trimmed
        } else {
            candidate = trimmed
        }

        if let single = parseSingleDateToken(candidate) {
            return single
        }

        // StoryGraph range e.g. `2024/03/01-2024/03/15`, `2024-03-01 - 2024-03-15`, or `2024/03/01-`.
        if let range = splitDateRange(candidate) {
            if range.end.isEmpty {
                return (nil, .none)
            }
            if let endParsed = parseSingleDateToken(range.end) {
                return endParsed
            }
        }

        return (nil, .none)
    }

    private static func splitDateRange(_ s: String) -> (start: String, end: String)? {
        // Explicit spaced hyphen separates ISO dates cleanly: `2024-03-01 - 2024-03-15` or `2024-03-01 - `
        if let r = s.range(of: " - ") {
            return (
                s[..<r.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines),
                s[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        // Slash dates joined by `-`: `2024/03/01-2024/03/15` or `2024/03/01-`
        if s.contains("/"), let idx = s.firstIndex(of: "-") {
            return (
                s[..<idx].trimmingCharacters(in: .whitespacesAndNewlines),
                s[s.index(after: idx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        // Compact ISO range without spaces: `2024-03-01-2024-03-15` (4 hyphens total)
        let hyphenIndices = s.indices.filter { s[$0] == "-" }
        if hyphenIndices.count == 5 {
            let mid = hyphenIndices[2]
            return (
                s[..<mid].trimmingCharacters(in: .whitespacesAndNewlines),
                s[s.index(after: mid)...].trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return nil
    }

    private static func parseSingleDateToken(_ raw: String) -> (date: String, precision: ReadingHistoryDatePrecision)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        let sep: Character? = s.contains("/") ? "/" : (s.contains("-") ? "-" : nil)
        if let sep {
            let parts = s.split(separator: sep, omittingEmptySubsequences: false)
            if parts.count == 3,
               parts[0].count == 4, (1...2).contains(parts[1].count), (1...2).contains(parts[2].count),
               let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
               (1000...2999).contains(y), (1...12).contains(m), (1...31).contains(d),
               isValidCalendarDate(year: y, month: m, day: d) {
                return (String(format: "%04d-%02d-%02d", y, m, d), .day)
            }
            if parts.count == 2,
               parts[0].count == 4, (1...2).contains(parts[1].count),
               let y = Int(parts[0]), let m = Int(parts[1]),
               (1000...2999).contains(y), (1...12).contains(m) {
                return (String(format: "%04d-%02d", y, m), .month)
            }
            return nil
        }

        if s.count == 4, s.allSatisfy(\.isASCII), let y = Int(s), (1000...2999).contains(y) {
            return (String(format: "%04d", y), .year)
        }
        return nil
    }

    private static func isValidCalendarDate(year: Int, month: Int, day: Int) -> Bool {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        guard let date = utcGregorian.date(from: comps) else { return false }
        let check = utcGregorian.dateComponents([.year, .month, .day], from: date)
        return check.year == year && check.month == month && check.day == day
    }

    static func fold(_ raw: String) -> String {
        let s = raw
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
        let cleaned = s.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(cleaned)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
