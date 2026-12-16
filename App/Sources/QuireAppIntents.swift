// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AppIntents
import Foundation
import LibraryCore

struct BookEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Book")
    static let defaultQuery = BookEntityQuery()

    let id: String
    let title: String
    let authors: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: LocalizedStringResource(stringLiteral: title),
            subtitle: authors.isEmpty ? nil : LocalizedStringResource(stringLiteral: authors)
        )
    }
}

struct BookEntityQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [BookEntity] {
        let library = try await LibraryAccessor.shared.resolve()
        var out: [BookEntity] = []
        for id in identifiers {
            if let meta = try? await library.metadata(of: id) {
                out.append(BookEntity(
                    id: id,
                    title: meta.title,
                    authors: meta.authors.map(\.name).joined(separator: ", ")
                ))
            }
        }
        return out
    }

    func entities(matching string: String) async throws -> [BookEntity] {
        let library = try await LibraryAccessor.shared.resolve()
        let rows = try await library.books(BookQuery(filter: .all, sort: .recentlyRead, search: string), limit: 20)
        return rows.map { BookEntity(id: $0.id, title: $0.title, authors: $0.authors) }
    }

    func suggestedEntities() async throws -> [BookEntity] {
        let library = try await LibraryAccessor.shared.resolve()
        let reading = try await library.books(BookQuery(filter: .status(.reading), sort: .recentlyRead), limit: 8)
        let rows = reading.isEmpty ? try await library.books(BookQuery(filter: .all, sort: .dateAdded), limit: 8) : reading
        return rows.map { BookEntity(id: $0.id, title: $0.title, authors: $0.authors) }
    }
}

struct ContinueReadingIntent: AppIntent {
    static let title: LocalizedStringResource = "Continue Reading"
    static let description = IntentDescription("Opens your most recently read book in Quire.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        let library = try LibraryAccessor.shared.resolve()
        _ = try await QuireIntentRouter.shared.openMostRecentBook(in: library)
        return .result()
    }
}

struct OpenBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Book"
    static let description = IntentDescription("Opens a specific book from your Quire library.")
    static let openAppWhenRun = true

    @Parameter(title: "Book")
    var book: BookEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        QuireIntentRouter.shared.openBook(id: book.id, catchUp: false)
        return .result()
    }
}

struct CatchUpBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Catch Me Up"
    static let description = IntentDescription("Opens a book in Quire with its Reading Companion recap ready.")
    static let openAppWhenRun = true

    @Parameter(title: "Book")
    var book: BookEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        QuireIntentRouter.shared.openBook(id: book.id, catchUp: true)
        return .result()
    }
}

struct QuireShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ContinueReadingIntent(),
            phrases: [
                "Continue reading in \(.applicationName)",
                "Resume my book in \(.applicationName)",
            ],
            shortTitle: "Continue Reading",
            systemImageName: "book.fill"
        )
        AppShortcut(
            intent: CatchUpBookIntent(),
            phrases: [
                "Catch me up on \(\.$book) in \(.applicationName)",
            ],
            shortTitle: "Catch Me Up",
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: OpenBookIntent(),
            phrases: [
                "Open \(\.$book) in \(.applicationName)",
            ],
            shortTitle: "Open Book",
            systemImageName: "books.vertical"
        )
    }
}
