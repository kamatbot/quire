// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreSpotlight
import Foundation
import LibraryCore
import UniformTypeIdentifiers

enum SpotlightIndexer {
    static let domainIdentifier = "app.quire.books"
    static let itemPrefix = "quire-book:"
    private static let signatureKey = "Quire.spotlightSignature"

    static func bookId(from userActivity: NSUserActivity) -> String? {
        guard userActivity.activityType == CSSearchableItemActionType,
              let id = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              id.hasPrefix(itemPrefix) else { return nil }
        let bookId = String(id.dropFirst(itemPrefix.count))
        return bookId.isEmpty ? nil : bookId
    }

    static func sync(_ library: Library) async {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        let limit = 10_000
        // ponytail: this signature still misses metadata-only edits; use a revision when available.
        guard let summary = try? await library.recentBookSummary(limit: limit),
              UserDefaults.standard.string(forKey: signatureKey) != "\(summary.count)|\(Int(summary.newest))",
              let books = try? await library.books(BookQuery(sort: .dateAdded), limit: limit) else { return }
        // Record the snapshot actually indexed in case an import landed between the two reads.
        let signature = "\(books.count)|\(Int(books.first?.addedAt ?? 0))"

        let index = CSSearchableIndex.default()
        do {
            try await index.deleteSearchableItems(withDomainIdentifiers: [domainIdentifier])
            for start in stride(from: 0, to: books.count, by: 200) {
                let slice = books[start..<min(start + 200, books.count)]
                let items: [CSSearchableItem] = slice.map { book in
                    let attrs = CSSearchableItemAttributeSet(contentType: .content)
                    attrs.title = book.title
                    attrs.displayName = book.title
                    if !book.authors.isEmpty {
                        attrs.authorNames = [book.authors]
                    }
                    attrs.contentDescription = [book.series, book.authors, book.format.rawValue.uppercased()]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                    if let sha = book.coverSHA {
                        attrs.thumbnailURL = library.existingCoverURL(sha: sha, size: .grid)
                    }
                    return CSSearchableItem(
                        uniqueIdentifier: itemPrefix + book.id,
                        domainIdentifier: domainIdentifier,
                        attributeSet: attrs
                    )
                }
                try await index.indexSearchableItems(items)
            }
            UserDefaults.standard.set(signature, forKey: signatureKey)
        } catch {}
    }
}
