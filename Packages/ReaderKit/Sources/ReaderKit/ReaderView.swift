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
    @State private var readingSince: Date?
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
    }

    public var body: some View {
        Group {
            switch phase {
            case .loading: // the page colour, so the library's zoom grows into the page itself
                ReaderSettings.load(from: .standard).effectivePalette(systemDark: colorScheme == .dark).color
                    .ignoresSafeArea()
            case .missing:
                unavailable("Can’t find this book’s file", "exclamationmark.triangle",
                            "The file is missing from Quire’s library folder. Import the book again to read it.")
            case .failed(let reason):
                unavailable("This book can’t be opened", "exclamationmark.triangle", reason)
            case .epub(let model, _):
                EPUBReaderView(model: model, catchUp: catchUp, onClose: onClose)
            case .pdf(let model):
                PDFReaderView(model: model, onClose: onClose)
            }
        }
        // The library's zoom grows this presentation; without it the page sat inset in a white card until it landed.
        .presentationBackground(ReaderSettings.load(from: .standard).effectivePalette(systemDark: colorScheme == .dark).color)
        .sensoryFeedback(.impact(weight: .heavy, intensity: 0.8), trigger: opened) { _, now in now }
        // Reading time for the library's Daily Reading Goal: reader on screen and app active.
        // ponytail: idle time (reader open, nobody turning pages) is counted; add a page-turn timeout if it inflates streaks.
        .onAppear { if scenePhase == .active { readingSince = .now } }
        .onDisappear { flushReadingTime() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { readingSince = readingSince ?? .now } else { flushReadingTime() }
        }
        .task(id: bookId) {
            phase = .loading
            phase = await Self.open(library: library, bookId: bookId, systemDark: colorScheme == .dark)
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

    private func flushReadingTime() {
        guard let start = readingSince else { return }
        readingSince = nil
        ReadingLog.shared.add(seconds: Int(Date.now.timeIntervalSince(start)), on: start)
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
            let title = try await metadata?.title ?? url.deletingPathExtension().lastPathComponent
            if url.pathExtension.lowercased() == "pdf" {
                // ponytail: the document is created here and only used again after this task returns it, so the
                // unchecked hand-off is safe; PDFKit has no Sendable story for PDFDocument.
                struct Opened: @unchecked Sendable { let document: PDFDocument? }
                let opened = await Task.detached { Opened(document: PDFDocument(url: url)) }.value
                return .pdf(PDFReaderModel(library: library, bookId: bookId, document: opened.document, title: title, saved: try await saved))
            }
            // Only EPUBs need these. They start here, not above: `async let` is awaited at scope exit, so a PDF open
            // would have waited for WebKit's content-rule store for nothing.
            async let manifest = library.manifest(of: bookId)
            async let rules = EPUBReaderModel.contentRules()
            guard let manifest = try await manifest, !manifest.spine.isEmpty else { return .failed("The book's index is missing.") }
            let source = try await Task.detached { try BookSource(url: url) }.value
            let model = EPUBReaderModel(library: library, bookId: bookId, title: title, manifest: manifest, source: source,
                                        rules: try await rules, defaults: defaults, systemDark: systemDark)
            return .epub(model, Locator.decode(try await saved, spineCount: manifest.spine.count))
        } catch {
            return .failed(String(describing: error))
        }
    }
}
