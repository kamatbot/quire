// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI

/// Local-only "Ask My Library" Q&A surface with structured presets, two-book comparison,
/// separate Personal Note vs Book Passage citations, and clickable jump-back to passage locators.
struct AskLibraryView: View {
    let library: Library
    let openBook: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var presetFilter = ""
    @State private var selectedPreset: AskPresetKind?
    @State private var questionText = ""
    @State private var books: [BookSummary] = []
    @State private var bookSearch = ""
    @State private var matchingBooks: [BookSummary] = []
    @State private var compareFirstBookId: String?
    @State private var compareSecondBookId: String?
    @State private var answer: AskLibraryAnswer?
    @State private var running = false
    @State private var errorMessage: String?

    private var filteredPresets: [AskLibraryHelpers.PresetDescriptor] {
        let q = presetFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return AskLibraryHelpers.presets }
        return AskLibraryHelpers.presets.filter { $0.title.localizedStandardContains(q) }
    }

    private var selectedPresetDescriptor: AskLibraryHelpers.PresetDescriptor? {
        guard let selectedPreset else { return nil }
        return AskLibraryHelpers.presets.first { $0.kind == selectedPreset }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    presetSection
                    querySection
                    if selectedPreset == .compareTwoBooks {
                        compareBooksSection
                    }
                    if running {
                        ProgressView("Searching locally…")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                    } else if let errorMessage {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    } else if let answer {
                        answerSection(answer)
                    }
                }
                .padding(20)
            }
            .background(Nocturne.obsidian)
            .navigationTitle("Ask My Library")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: bookSearch) {
                await loadBooks()
            }
        }
        .frame(minWidth: 580, idealWidth: 680, minHeight: 560, idealHeight: 660)
    }

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("STRUCTURED QUESTIONS")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.4)
                .foregroundStyle(Nocturne.goldText)

            TextField("Filter presets…", text: $presetFilter)
                .textFieldStyle(.roundedBorder)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(filteredPresets) { preset in
                        let active = selectedPreset == preset.kind
                        Button {
                            selectedPreset = preset.kind
                            if !preset.acceptsQueryText && !preset.requiresTwoBooks {
                                Task { await runPreset(preset.kind) }
                            }
                        } label: {
                            Label(preset.title, systemImage: preset.icon)
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .tint(active ? Nocturne.gold : .gray)
                    }
                }
            }
        }
        .padding(16)
        .askCard()
    }

    private var querySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ASK FROM WHAT YOU’VE READ SO FAR")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.4)
                .foregroundStyle(Nocturne.goldText)

            HStack(spacing: 10) {
                TextField(
                    selectedPresetDescriptor?.promptPlaceholder ?? "Ask a question about your books or notes…",
                    text: $questionText
                )
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    Task { await submitQuestion() }
                }

                Button("Ask") {
                    Task { await submitQuestion() }
                }
                .buttonStyle(.borderedProminent)
                .tint(Nocturne.gold)
                .disabled(running || !canSubmit)
            }

            Text("100% local search over metadata, read-so-far chapters, and your notes. Zero background AI calls.")
                .font(.caption)
                .foregroundStyle(Nocturne.textSecondary)
        }
        .padding(16)
        .askCard()
    }

    private var compareBooksSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("COMPARE TWO BOOKS")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.4)
                .foregroundStyle(Nocturne.goldText)

            if books.count < 2 {
                Text("Import at least two books to compare them.")
                    .font(.subheadline)
                    .foregroundStyle(Nocturne.textSecondary)
            } else {
                TextField("Search the full library by title or author", text: $bookSearch)
                    .textFieldStyle(.roundedBorder)
                if !bookSearch.isEmpty && matchingBooks.isEmpty {
                    Text("No matches. Try another title or author.")
                        .font(.caption)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        bookPicker("First Book", selection: $compareFirstBookId)
                        bookPicker("Second Book", selection: $compareSecondBookId)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        bookPicker("First Book", selection: $compareFirstBookId)
                        bookPicker("Second Book", selection: $compareSecondBookId)
                    }
                }

                Button {
                    Task { await runPreset(.compareTwoBooks) }
                } label: {
                    Label("Compare Selected Books", systemImage: "books.vertical")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Nocturne.gold)
                .disabled(running || compareFirstBookId == nil || compareSecondBookId == nil || compareFirstBookId == compareSecondBookId)
            }
        }
        .padding(16)
        .askCard()
    }

    private func bookPicker(_ label: String, selection: Binding<String?>) -> some View {
        Picker(label, selection: selection) {
            Text("Select…").tag(String?.none)
            if let selected = books.first(where: { $0.id == selection.wrappedValue }),
               !matchingBooks.contains(where: { $0.id == selected.id }) {
                Text(selected.title).tag(Optional(selected.id))
            }
            ForEach(matchingBooks) { book in
                Text(book.authors.isEmpty ? book.title : "\(book.title) · \(book.authors)").tag(Optional(book.id))
            }
        }
        .pickerStyle(.menu)
        .onChange(of: selection.wrappedValue) { _, id in
            if let chosen = matchingBooks.first(where: { $0.id == id }),
               !books.contains(where: { $0.id == id }) { books.append(chosen) }
            answer = nil
        }
    }

    @ViewBuilder
    private func answerSection(_ answer: AskLibraryAnswer) -> some View {
        let grouped = AskLibraryHelpers.groupCitations(answer.citations)
        VStack(alignment: .leading, spacing: 14) {
            Text(AskLibraryHelpers.displayHeadline(for: answer))
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundStyle(Nocturne.textPrimary)

            Text(answer.found ? answer.body : "I couldn’t find that.")
                .font(.body)
                .foregroundStyle(Nocturne.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if !grouped.personalNotes.isEmpty {
                citationGroup(title: "Personal Note", icon: "note.text", citations: grouped.personalNotes)
            }

            if !grouped.bookPassages.isEmpty {
                citationGroup(title: "Book Passage", icon: "book.pages", citations: grouped.bookPassages)
            }

            if !grouped.libraryMetadata.isEmpty {
                citationGroup(title: "Library Metadata", icon: "books.vertical", citations: grouped.libraryMetadata)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .askCard()
    }

    private func citationGroup(title: String, icon: String, citations: [AskEvidenceCitation]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.bold))
                .foregroundStyle(Nocturne.goldText)

            ForEach(Array(citations.enumerated()), id: \.offset) { _, citation in
                Button {
                    if citation.sourceKind != .libraryMetadata {
                        ReaderDetourBridge.shared.queue(
                            bookId: citation.bookId,
                            locatorJSON: citation.locator,
                            searchFallback: citation.excerpt,
                            isDetour: true
                        )
                    }
                    openBook(citation.bookId)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(citation.bookTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Nocturne.textPrimary)
                                .lineLimit(1)
                            if let chapter = citation.chapterTitle, !chapter.isEmpty {
                                Text("· \(chapter)")
                                    .font(.caption)
                                    .foregroundStyle(Nocturne.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption)
                                .foregroundStyle(Nocturne.goldText)
                        }
                        Text(citation.excerpt)
                            .font(.callout)
                            .foregroundStyle(Nocturne.textPrimary.opacity(0.9))
                            .multilineTextAlignment(.leading)
                            .lineLimit(4)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Nocturne.wash.opacity(0.05), in: .rect(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var canSubmit: Bool {
        if selectedPreset == .compareTwoBooks {
            return compareFirstBookId != nil && compareSecondBookId != nil && compareFirstBookId != compareSecondBookId
        }
        if selectedPresetDescriptor?.acceptsQueryText == false {
            return true
        }
        return !questionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func loadBooks() async {
        do {
            let term = bookSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            if !term.isEmpty { try await Task.sleep(for: .milliseconds(160)) }
            let loaded = try await library.books(BookQuery(sort: .recentlyRead, search: term), limit: 200)
            guard !Task.isCancelled else { return }
            matchingBooks = loaded
            if books.isEmpty && term.isEmpty {
                books = Array(loaded.prefix(2))
                compareFirstBookId = books.first?.id
                compareSecondBookId = books.dropFirst().first?.id
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func runPreset(_ kind: AskPresetKind) async {
        running = true
        errorMessage = nil
        defer { running = false }
        do {
            let ids: [String] = if kind == .compareTwoBooks, let a = compareFirstBookId, let b = compareSecondBookId {
                [a, b]
            } else {
                []
            }
            answer = try await library.runStructuredAsk(kind, bookIds: ids, queryText: questionText)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func submitQuestion() async {
        if let selectedPreset, selectedPreset == .compareTwoBooks || !(selectedPresetDescriptor?.acceptsQueryText ?? true) {
            await runPreset(selectedPreset)
            return
        }
        if selectedPreset == .characterReminder {
            await runPreset(.characterReminder)
            return
        }
        running = true
        errorMessage = nil
        defer { running = false }
        do {
            answer = try await library.askLibrary(question: questionText)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private extension View {
    func askCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return background(Nocturne.panel.opacity(0.72), in: shape)
            .overlay(shape.strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }
}
