// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import PDFKit
import SwiftUI

/// The reader for one book. This signature is the contract between the app and ReaderKit — do not change it.
public struct ReaderView: View {
    let library: Library
    let bookId: String
    /// Opened from the library's Catch Me Up: show the companion and run it once the book is ready.
    let catchUp: Bool
    let onClose: () -> Void

    @State private var phase = Phase.loading
    @State private var readingClock = ReadingActivityClock()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    public init(library: Library, bookId: String, catchUp: Bool = false, onClose: @escaping () -> Void) {
        self.library = library
        self.bookId = bookId
        self.catchUp = catchUp
        self.onClose = onClose
    }

    enum Phase {
        case loading
        case missing
        case failed(String)
        case epub(EPUBReaderModel, Locator?)
        case pdf(PDFReaderModel)
        case comic(ComicReaderModel)
    }

    public var body: some View {
        Group {
            switch phase {
            case .loading: // the page colour, so the library's zoom grows into the page itself
                ReaderSettings.load(from: .standard).effectivePalette(systemDark: colorScheme == .dark).color
                    .ignoresSafeArea()
            case .missing:
                unavailable("This book isn’t on this device", "icloud.and.arrow.down",
                            "Open it again from your library to copy it from your Mac on the same Wi‑Fi.")
            case .failed(let reason):
                unavailable("This book can’t be opened", "exclamationmark.triangle", reason)
            case .epub(let model, _):
                EPUBReaderView(model: model, catchUp: catchUp, onClose: onClose)
            case .pdf(let model):
                PDFReaderView(model: model, onClose: onClose)
            case .comic(let model):
                ComicReaderView(model: model, onClose: onClose)
            }
        }
        // The library's zoom grows this presentation; without it the page sat inset in a white card until it landed.
        .presentationBackground(ReaderSettings.load(from: .standard).effectivePalette(systemDark: colorScheme == .dark).color)
        .sensoryFeedback(.impact(weight: .heavy, intensity: 0.8), trigger: opened) { _, now in now }
        .onChange(of: activity, initial: true) { _, next in updateReadingTime(next) }
        .onDisappear { updateReadingTime(nil) }
        .task(id: readingClock.idleDeadline) {
            guard let deadline = readingClock.idleDeadline else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            guard !Task.isCancelled, readingClock.idleDeadline == deadline else { return }
            updateReadingTime(nil)
        }
        .task(id: bookId) {
            phase = .loading
            let result = await Self.open(library: library, bookId: bookId, systemDark: colorScheme == .dark)
            guard !Task.isCancelled else { return }
            phase = result
            if case .epub(let model, let locator) = phase { await model.open(at: locator) }
        }
    }

    /// The first page is on screen (or there's nothing to wait for).
    private var opened: Bool {
        switch phase {
        case .loading: false
        case .epub(let model, _): model.isReady
        default: true
        }
    }

    private var activity: ReadingActivityClock.Activity? {
        // Listening keeps counting on the lock screen; everything else needs the reader in front.
        if case .epub(let model, _) = phase, model.isReady, !model.showingEnd, model.bookId == bookId,
           let audio = model.readAloud, audio.isActive, !audio.isPaused {
            return .init(bookId: bookId, listening: true)
        }
        guard scenePhase == .active else { return nil }
        switch phase {
        case .epub(let model, _):
            guard model.isReady, !model.showingEnd, model.bookId == bookId else { return nil }
            return .init(bookId: bookId, chapter: model.spineIndex, page: model.position.progression)
        case .comic(let model):
            guard model.bookId == bookId, model.pageImages[model.pageIndex] != nil else { return nil }
            return .init(bookId: bookId, chapter: model.pageIndex, page: Double(model.preference.panelIndex))
        case .pdf(let model):
            guard model.pageCount > 0, model.bookId == bookId else { return nil }
            return .init(bookId: bookId, page: Double(model.pageIndex))
        default: return nil
        }
    }

    private func updateReadingTime(_ next: ReadingActivityClock.Activity?) {
        guard let session = readingClock.update(next, at: .now) else { return }
        Task { [library] in
            try? await library.recordReadingSeconds(session.seconds, on: session.start,
                                                   bookId: session.bookId, isListening: session.listening)
        }
    }

    private func unavailable(_ title: String, _ image: String, _ message: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: image)
        } description: {
            Text(message)
        } actions: {
            Button("Close", action: onClose).buttonStyle(.borderedProminent)
        }
    }

    /// Everything before the first page: DB reads in parallel, open the zip off the main actor, build the web view.
    static func open(library: Library, bookId: String, defaults: UserDefaults = .standard, systemDark: Bool) async -> Phase {
        do {
            async let fileURL = library.fileURL(of: bookId)
            async let metadata = library.metadata(of: bookId)
            async let saved = library.readingLocator(of: bookId)

            guard let url = try await fileURL, FileManager.default.fileExists(atPath: url.path) else { return .missing }
            let meta = try await metadata
            let title = meta?.title ?? url.deletingPathExtension().lastPathComponent
            let authors = meta.map { $0.authors.map(\.name).joined(separator: ", ") }
            if url.pathExtension.lowercased() == "pdf" {
                // ponytail: the document is created here and only used again after this task returns it, so the
                // unchecked hand-off is safe; PDFKit has no Sendable story for PDFDocument.
                struct Opened: @unchecked Sendable { let document: PDFDocument? }
                let opened = await Task.detached { Opened(document: PDFDocument(url: url)) }.value
                return .pdf(PDFReaderModel(library: library, bookId: bookId, document: opened.document, title: title, saved: try await saved))
            }
            if url.pathExtension.lowercased() == "cbz" {
                let source = try await Task.detached { try ComicPageSource(url: url) }.value
                let pref = try await library.comicPreference(for: bookId)
                let locator = Locator.decode(try await saved, spineCount: source.pageCount)
                return .comic(ComicReaderModel(
                    library: library,
                    bookId: bookId,
                    source: source,
                    title: title,
                    savedLocator: locator,
                    preference: pref
                ))
            }
            // Only EPUBs need these. They start here, not above: `async let` is awaited at scope exit, so a PDF open
            // would have waited for WebKit's content-rule store for nothing.
            async let coverData = library.coverData(of: bookId, size: .detail)
            async let manifest = library.manifest(of: bookId)
            async let rules = EPUBReaderModel.contentRules()
            guard let manifest = try await manifest, !manifest.spine.isEmpty else { return .failed("The book's index is missing.") }
            let source = try await Task.detached { try BookSource(url: url) }.value
            let model = EPUBReaderModel(library: library, bookId: bookId, title: title, authors: authors, coverData: await coverData,
                                        manifest: manifest, source: source, rules: try await rules, defaults: defaults,
                                        systemDark: systemDark)
            model.bookLanguage = meta?.language
            return .epub(model, Locator.decode(try await saved, spineCount: manifest.spine.count))
        } catch {
            return .failed(String(describing: error))
        }
    }
}

/// Page movement renews the idle deadline without turning each page into a new session.
struct ReadingActivityClock {
    struct Activity: Equatable {
        let bookId: String
        var listening = false
        var chapter = 0
        var page = 0.0
    }
    struct Session {
        let bookId: String
        let listening: Bool
        let start: Date
        let seconds: Int
    }
    private var current: (activity: Activity, start: Date)?
    private(set) var idleDeadline: Date?

    mutating func update(_ next: Activity?, at now: Date) -> Session? {
        var start = now
        defer {
            current = next.map { ($0, start) }
            idleDeadline = next?.listening == false ? now.addingTimeInterval(300) : nil
        }
        guard let previous = current else { return nil }
        let end = min(now, idleDeadline ?? now)
        if next?.bookId == previous.activity.bookId, next?.listening == previous.activity.listening,
           now == end, now >= previous.start {
            start = previous.start
            return nil
        }
        let seconds = Int(min(end.timeIntervalSince(previous.start), 86_400))
        guard seconds > 0 else { return nil }
        return Session(bookId: previous.activity.bookId, listening: previous.activity.listening,
                       start: previous.start, seconds: seconds)
    }
}
