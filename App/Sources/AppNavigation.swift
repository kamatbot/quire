// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Observation

@MainActor @Observable
public final class QuireIntentRouter {
    public struct OpenRequest: Equatable, Identifiable {
        public let id = UUID()
        public let bookId: String
        public let catchUp: Bool
    }

    public static let shared = QuireIntentRouter()
    public var pendingRequest: OpenRequest?

    private init() {}

    public func openBook(id: String, catchUp: Bool = false) {
        pendingRequest = OpenRequest(bookId: id, catchUp: catchUp)
    }

    public func consume() -> OpenRequest? {
        defer { pendingRequest = nil }
        return pendingRequest
    }

    /// Resolves and queues the user's most recently read book (falling back to newest added book).
    @discardableResult
    public func openMostRecentBook(in library: Library) async throws -> String? {
        let reading = try await library.books(BookQuery(filter: .status(.reading), sort: .recentlyRead), limit: 1)
        let fallback = try await library.books(BookQuery(filter: .all, sort: .dateAdded), limit: 1)
        guard let book = reading.first ?? fallback.first else { return nil }
        openBook(id: book.id, catchUp: false)
        return book.id
    }
}

public struct ReaderDetourRequest: Equatable, Sendable {
    public let bookId: String
    public let locatorJSON: String?
    public let searchFallback: String?
    public let isDetour: Bool

    public init(bookId: String, locatorJSON: String? = nil, searchFallback: String? = nil, isDetour: Bool = true) {
        self.bookId = bookId
        self.locatorJSON = locatorJSON
        self.searchFallback = searchFallback
        self.isDetour = isDetour
    }
}

/// Reversible reader jump bridge; `QuireApp` or coordinator attaches `onQueueDetour` to `ReaderNavigationBridge.shared.queue`.
@MainActor @Observable
public final class ReaderDetourBridge {
    public static let shared = ReaderDetourBridge()
    public static let requestNotification = Notification.Name("Quire.RequestReaderDetour")

    public private(set) var pendingDetour: ReaderDetourRequest?
    public var onQueueDetour: (@MainActor (ReaderDetourRequest) -> Void)?

    private init() {}

    public func queue(bookId: String, locatorJSON: String? = nil, searchFallback: String? = nil, isDetour: Bool = true) {
        let req = ReaderDetourRequest(bookId: bookId, locatorJSON: locatorJSON, searchFallback: searchFallback, isDetour: isDetour)
        pendingDetour = req
        if let onQueueDetour {
            onQueueDetour(req)
            return
        }
        var info: [String: Any] = ["bookId": bookId, "isDetour": isDetour]
        if let locatorJSON, !locatorJSON.isEmpty { info["locator"] = locatorJSON }
        if let searchFallback, !searchFallback.isEmpty { info["searchFallback"] = searchFallback }
        NotificationCenter.default.post(name: Self.requestNotification, object: nil, userInfo: info)
    }

    public func consume() -> ReaderDetourRequest? {
        defer { pendingDetour = nil }
        return pendingDetour
    }
}

@MainActor
final class LibraryAccessor {
    static let shared = LibraryAccessor()
    weak var activeLibrary: Library?

    private init() {}

    func resolve() throws -> Library {
        if let activeLibrary { return activeLibrary }
        let root = URL.applicationSupportDirectory.appending(path: "Quire/Library")
        return try Library(root: root)
    }
}
