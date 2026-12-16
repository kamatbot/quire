// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI

/// Only quoted text and attribution cross the boundary into the preview. A note is never a fallback.
struct CardPassage: Identifiable, Equatable {
    let id: String
    let bookId: String
    let title: String
    let authors: String?
    let text: String

    init?(id: String, bookId: String, title: String, authors: String?, text: String?) {
        guard let clean = text?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
        self.id = id
        self.bookId = bookId
        self.title = title
        self.authors = authors
        self.text = clean.count <= 280 ? clean : String(clean.prefix(279)) + "…"
    }

    init?(highlight: LibraryAnnotation) {
        guard highlight.type == "highlight" else { return nil }
        self.init(id: highlight.id, bookId: highlight.bookId, title: highlight.bookTitle,
                  authors: highlight.bookAuthors, text: highlight.text)
    }

    static func lines(in page: String) -> [String] {
        var result = [String]()
        for paragraph in page.split(separator: "\n") {
            let line = paragraph.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            line.enumerateSubstrings(in: line.startIndex..., options: .bySentences) { sentence, _, _, _ in
                if let text = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { result.append(text) }
            }
        }
        return result
    }
}

public struct QuoteCardPreview: View {
    let library: Library
    let passage: CardPassage?
    @State private var presentation: QuoteCardPresentation?
    @State private var failed = false

    public init(library: Library, line: DailySavedLine) {
        self.init(library: library, passage: CardPassage(id: line.id, bookId: line.bookId,
            title: line.bookTitle, authors: line.bookAuthors, text: line.quoteText))
    }

    init(library: Library, passage: CardPassage?) {
        self.library = library
        self.passage = passage
    }

    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        if let presentation {
            ShareCardPreviewSheet(title: presentation.title, pngData: presentation.pngData)
        } else if failed {
            VStack {
                Text("Couldn’t make this card.")
                Button("Close") { dismiss() }
            }.padding()
        } else {
            ProgressView("Making your card…").padding().task {
                guard let passage else { failed = true; return }
                let cover = await library.coverData(of: passage.bookId)
                guard !Task.isCancelled else { return }
                presentation = QuoteShareSupport.quoteCardPresentation(
                    quote: passage.text, bookTitle: passage.title, authors: passage.authors,
                    coverData: cover
                )
                failed = presentation == nil
            }
        }
    }
}

public struct QuoteCardPicker: View {
    private let library: Library
    private let model: EPUBReaderModel?
    private let bookId: String?
    private let filteredHighlights: [LibraryAnnotation]?
    @Environment(\.dismiss) private var dismiss
    @State private var page: [CardPassage] = []
    @State private var saved: [CardPassage] = []
    @State private var showSaved = false
    @State private var loaded = false
    @State private var loadFailed = false
    @State private var selected: CardPassage?
    @State private var height: CGFloat = 320

    public init(library: Library, bookId: String? = nil, highlights: [LibraryAnnotation]? = nil) {
        self.filteredHighlights = highlights
        self.library = library
        self.bookId = bookId
        self.model = nil
    }

    init(model: EPUBReaderModel) {
        self.filteredHighlights = nil
        self.library = model.library
        self.bookId = model.bookId
        self.model = model
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !loaded {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if saved.isEmpty && page.isEmpty {
                        empty
                    } else {
                        if !saved.isEmpty && !page.isEmpty {
                            Picker("Choose from", selection: $showSaved) {
                                Text("This Page").tag(false)
                                Text("Highlights").tag(true)
                            }.pickerStyle(.segmented)
                        }
                        Text(showSaved ? "Choose a highlight to preview. Your notes stay private." :
                             "Pick a line from this page to preview your card. Nothing is shared yet.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        LazyVStack(spacing: 0) {
                            ForEach(showSaved ? saved : page) { passage in
                                Divider()
                                Button { selected = passage } label: {
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(passage.text).font(.system(.body, design: .serif))
                                            if bookId == nil {
                                                Text(passage.title).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }.multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 12).frame(minHeight: 44).contentShape(.rect)
                                }.buttonStyle(.plain)
                            }
                        }.id(showSaved)
                    }
                }
                .padding()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if loaded { height = $0 } }
            }
            .navigationTitle("Make a Quote Card")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .frame(width: 480, height: min(540, height + 64))
        .task { await load() }
        .sheet(item: $selected) { QuoteCardPreview(library: library, passage: $0) }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: "text.quote").font(.largeTitle).foregroundStyle(.secondary)
            if loadFailed {
                Text("Couldn’t load your highlights. Try again in a moment.")
            } else if model != nil {
                Text("No lines on this page. Try a page with text or select a passage as you read.")
            } else {
                Text("Turn a favorite line into a card").font(.headline)
                Text("Open a book and tap the page. Choose Make a Quote Card in Read Together or More. Your saved highlights will also appear here.")
                    .foregroundStyle(.secondary)
            }
        }.multilineTextAlignment(.center).padding().frame(maxWidth: .infinity)
    }

    private func load() async {
        guard !loaded else { return }
        if let model, let text = await model.call("return Reader.quoteText()") {
            page = CardPassage.lines(in: text).enumerated().compactMap { index, sentence in
                CardPassage(id: "page-\(index)", bookId: model.bookId, title: model.title,
                            authors: model.authors, text: sentence)
            }
        }
        if let filteredHighlights {
            saved = filteredHighlights.compactMap(CardPassage.init(highlight:))
        } else {
            do {
                let annotations = try await library.allAnnotations(bookId: bookId, type: .highlight)
                saved = annotations.compactMap(CardPassage.init(highlight:))
            } catch { loadFailed = true }
        }
        showSaved = page.isEmpty
        loaded = true
    }
}
