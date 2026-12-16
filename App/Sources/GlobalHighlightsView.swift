// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import ReaderKit
import SwiftUI
import UniformTypeIdentifiers
import AppKit

struct GlobalHighlightsView: View {
    let library: Library
    let openBook: (String) -> Void

    private enum TypeFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case highlights = "Highlights"
        case notes = "Notes"

        var id: Self { self }

        var annotationType: AnnotationType? {
            switch self {
            case .all: nil
            case .highlights: .highlight
            case .notes: .note
            }
        }
    }

    private enum HighlightPalette: String, CaseIterable, Identifiable {
        case yellow, green, blue, pink, purple

        var id: String { rawValue }
        var label: String { rawValue.capitalized }

        var color: Color {
            switch self {
            case .yellow: .yellow
            case .green: .green
            case .blue: .blue
            case .pink: .pink
            case .purple: .purple
            }
        }

        init(stored: String?) {
            self = stored.flatMap(Self.init(rawValue:)) ?? .yellow
        }
    }

    private struct QueryKey: Equatable {
        var search: String
        var bookId: String?
        var color: String?
        var type: AnnotationType?
    }

    private struct BookOption: Identifiable, Hashable {
        let id: String
        let title: String
    }

    @State private var search = ""
    @State private var debouncedSearch = ""
    @State private var displayMode = HighlightsDisplayMode.list
    @State private var selectedBookId: String?
    @State private var selectedColor: HighlightPalette?
    @State private var typeFilter = TypeFilter.all
    @State private var visibleRows: [LibraryAnnotation] = []
    @State private var journalGroups: [JournalBookGroup] = []
    @State private var bookOptions: [BookOption] = []
    @State private var loaded = false

    @State private var editingEntry: JournalEntryItem?
    @State private var editingNoteText = ""
    @State private var showJournalExportPreview = false

    @State private var exportDocument: HighlightExportDocument?
    @State private var exportContentType = UTType.plainText
    @State private var exportFilename = "Quire-Highlights.md"
    @State private var showingExporter = false
    @State private var exportError: String?
    @State private var showQuotePicker = false
    @State private var quoteShareDraft: QuoteShareSheetSeed?

    private var hasActiveFilters: Bool {
        selectedBookId != nil || selectedColor != nil || typeFilter != .all || !search.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            macHeader
            filterBar
            Divider().overlay(Nocturne.glassBorder)
            content
        }
        .background(Nocturne.obsidian)
        .toolbar(removing: .title)
        .modifier(ColumnTitle(title: "Highlights", subtitle: subtitleText, root: true))
        .searchable(text: $search, prompt: "Search highlights, notes, or books…")
        .toolbar {
            if displayMode == .list && visibleRows.contains(where: { $0.type == "highlight" && $0.text?.isEmpty == false }) {
                ToolbarItem(placement: .primaryAction) {
                    Button("Quote Card") { showQuotePicker = true }
                        .help("Make a card from these highlights")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                exportMenu
            }
        }
        .task(id: search) {
            if search.isEmpty {
                debouncedSearch = ""
                return
            }
            try? await Task.sleep(for: .milliseconds(80))
            if !Task.isCancelled { debouncedSearch = search }
        }
        .task(id: QueryKey(search: debouncedSearch, bookId: selectedBookId, color: selectedColor?.rawValue, type: typeFilter.annotationType)) {
            let key = QueryKey(search: debouncedSearch, bookId: selectedBookId, color: selectedColor?.rawValue, type: typeFilter.annotationType)
            do {
                for try await next in library.observeAllAnnotations(
                    search: key.search,
                    bookId: key.bookId,
                    color: key.color,
                    type: key.type
                ) {
                    visibleRows = next.filter { $0.type == "highlight" || $0.type == "note" }
                    if key.search.isEmpty && key.bookId == nil && key.color == nil && key.type == nil {
                        refreshBookOptions(from: next)
                    } else if bookOptions.isEmpty {
                        await loadBookOptions()
                    }
                    await refreshJournalGroups()
                    loaded = true
                }
            } catch {}
        }
        .task(id: JournalQueryKey(search: debouncedSearch, bookId: selectedBookId, mode: displayMode)) {
            if displayMode == .journal {
                await refreshJournalGroups()
            }
        }
        .sheet(isPresented: $showJournalExportPreview) {
            JournalExportSheet(groups: journalGroups) { markdown in
                exportDocument = HighlightExportDocument(data: Data(markdown.utf8))
                exportContentType = UTType(filenameExtension: "md") ?? .plainText
                exportFilename = "Quire-Journal.md"
                showingExporter = true
            }
        }
        .sheet(item: $editingEntry) { entry in
            NavigationStack {
                Form {
                    if let quote = entry.quoteText?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
                        Section("Passage") {
                            Text("“\(quote)”")
                                .font(.system(.callout, design: .serif))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section("Private Note") {
                        TextEditor(text: $editingNoteText)
                            .frame(minHeight: 120)
                    }
                }
                .navigationTitle("Edit Note")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { editingEntry = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            let noteToSave = editingNoteText
                            editingEntry = nil
                            Task {
                                try? await library.updateAnnotation(entry.id, note: noteToSave, color: entry.color)
                                await refreshJournalGroups()
                            }
                        }
                    }
                }
            }
            .frame(minWidth: 420, idealWidth: 460, minHeight: 320)
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: exportContentType,
            defaultFilename: exportFilename
        ) { result in
            if case .failure(let error) = result {
                exportError = error.localizedDescription
            }
        }
        .alert("Export Failed", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        .sheet(isPresented: $showQuotePicker) { QuoteCardPicker(library: library, highlights: visibleRows) }
        .sheet(item: $quoteShareDraft) { seed in
            ShareCardPreviewSheet(title: "Quote Card", pngData: seed.pngData)
        }
    }

    private var macHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Highlights")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Nocturne.textPrimary)
            if loaded {
                Text(" · \(subtitleText)")
                    .font(.system(size: 22))
                    .foregroundStyle(Nocturne.textSecondary)
            }
            Spacer()
        }
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .padding(.bottom, 8)
    }

    private var subtitleText: String {
        if displayMode == .journal {
            let entries = journalGroups.reduce(0) { $0 + $1.entryCount }
            return "\(journalGroups.count.formatted()) \(journalGroups.count == 1 ? "book" : "books") · \(entries.formatted()) \(entries == 1 ? "entry" : "entries")"
        }
        let count = visibleRows.count
        return "\(count.formatted()) \(count == 1 ? "highlight" : "highlights")"
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                Picker("Mode", selection: $displayMode) {
                    ForEach(HighlightsDisplayMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)

                Divider().frame(height: 18)

                if displayMode == .list {
                    ForEach(TypeFilter.allCases) { tf in
                        let active = typeFilter == tf
                        Button(tf.rawValue) { typeFilter = tf }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .tint(active ? Nocturne.gold : .gray)
                            .accessibilityAddTraits(active ? .isSelected : [])
                    }

                    Divider().frame(height: 18)
                }

                bookFilterMenu

                if displayMode == .list {
                    Divider().frame(height: 18)

                    colorPills
                }

                if hasActiveFilters {
                    Button("Clear") {
                        search = ""
                        selectedBookId = nil
                        selectedColor = nil
                        typeFilter = .all
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Nocturne.goldText)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    private var bookFilterMenu: some View {
        let selectedTitle = bookOptions.first(where: { $0.id == selectedBookId })?.title ?? "All Books"
        return Menu {
            Button {
                selectedBookId = nil
            } label: {
                if selectedBookId == nil {
                    Label("All Books", systemImage: "checkmark")
                } else {
                    Text("All Books")
                }
            }
            if !bookOptions.isEmpty {
                Divider()
                ForEach(bookOptions) { option in
                    Button {
                        selectedBookId = option.id
                    } label: {
                        if selectedBookId == option.id {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
            }
        } label: {
            Label(selectedTitle, systemImage: "book.closed")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(selectedBookId != nil ? Nocturne.gold : .gray)
    }

    private var colorPills: some View {
        HStack(spacing: 8) {
            ForEach(HighlightPalette.allCases) { palette in
                let selected = selectedColor == palette
                Button {
                    selectedColor = selected ? nil : palette
                } label: {
                    Circle()
                        .fill(palette.color)
                        .frame(width: 20, height: 20)
                        .overlay {
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .overlay(
                            Circle()
                                .strokeBorder(selected ? Nocturne.textPrimary : Nocturne.wash.opacity(0.25), lineWidth: selected ? 2 : 1)
                        )
                        .frame(width: 28, height: 28)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .help("\(palette.label) highlights")
                .accessibilityLabel("\(palette.label) color filter")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private var exportMenu: some View {
        Menu {
            Button {
                showJournalExportPreview = true
            } label: {
                Label("Preview Journal Markdown…", systemImage: "doc.plaintext")
            }
            .disabled(journalGroups.isEmpty)

            Divider()

            ForEach(HighlightExportFormat.allCases) { format in
                Button {
                    Task { await triggerExport(format: format) }
                } label: {
                    Label("Save as \(format.label)…", systemImage: "doc.text")
                }
            }
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        .disabled(visibleRows.isEmpty && journalGroups.isEmpty)
    }

    @ViewBuilder
    private var content: some View {
        if displayMode == .journal {
            journalContent
        } else if loaded && visibleRows.isEmpty {
            if hasActiveFilters {
                ContentUnavailableView {
                    Label("No Matching Highlights", systemImage: "magnifyingglass")
                } description: {
                    Text("Try adjusting your search or filter pills.")
                } actions: {
                    Button("Clear Filters") {
                        search = ""
                        selectedBookId = nil
                        selectedColor = nil
                        typeFilter = .all
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("No Highlights Yet", systemImage: "highlighter")
                } description: {
                    Text("Select text while reading any book to save highlights and notes here.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            List {
                ForEach(visibleRows) { annotation in
                    Button {
                        ReaderDetourBridge.shared.queue(
                            bookId: annotation.bookId,
                            locatorJSON: annotation.locator,
                            searchFallback: annotation.text,
                            isDetour: true
                        )
                        openBook(annotation.bookId)
                    } label: {
                        HighlightRow(annotation: annotation)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(Nocturne.glassBorder)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            Task { try? await library.deleteAnnotation(annotation.id) }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button {
                            openBook(annotation.bookId)
                        } label: {
                            Label("Open Book", systemImage: "book")
                        }
                        if let text = annotation.text, !text.isEmpty {
                            Button {
                                copyToPasteboard(text)
                            } label: {
                                Label("Copy Quote", systemImage: "doc.on.doc")
                            }
                            Button {
                                renderQuoteCard(for: annotation)
                            } label: {
                                Label("Share Quote Card", systemImage: "rectangle.portrait.on.rectangle.angled")
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            Task { try? await library.deleteAnnotation(annotation.id) }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    private struct JournalQueryKey: Equatable {
        var search: String
        var bookId: String?
        var mode: HighlightsDisplayMode
    }

    @ViewBuilder
    private var journalContent: some View {
        if loaded && journalGroups.isEmpty {
            if !search.isEmpty || selectedBookId != nil {
                ContentUnavailableView {
                    Label("No Matching Journal Entries", systemImage: "magnifyingglass")
                } description: {
                    Text("Try adjusting your search or book filter.")
                } actions: {
                    Button("Clear Filters") {
                        search = ""
                        selectedBookId = nil
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("No Journal Entries Yet", systemImage: "book.pages")
                } description: {
                    Text("Highlights and notes you save while reading are grouped here by book and date.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(journalGroups) { group in
                        journalBookSection(group)
                    }
                }
                .padding(20)
            }
        }
    }

    private func journalBookSection(_ group: JournalBookGroup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    journalBookHeader(group)
                    Spacer(minLength: 8)
                    Toggle("Exclude from Daily Resurfacing", isOn: Binding(
                        get: { !group.resurfacingEnabled },
                        set: { excluded in
                            Task {
                                try? await library.setJournalResurfacingEnabled(!excluded, bookId: group.bookId)
                                await refreshJournalGroups()
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .font(.caption)
                    .foregroundStyle(Nocturne.textSecondary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    journalBookHeader(group)
                    Toggle("Exclude from Daily Resurfacing", isOn: Binding(
                        get: { !group.resurfacingEnabled },
                        set: { excluded in
                            Task {
                                try? await library.setJournalResurfacingEnabled(!excluded, bookId: group.bookId)
                                await refreshJournalGroups()
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .font(.caption)
                    .foregroundStyle(Nocturne.textSecondary)
                }
            }

            Divider().overlay(Nocturne.glassBorder)

            ForEach(group.dateGroups) { dateGroup in
                VStack(alignment: .leading, spacing: 8) {
                    Text(dateGroup.dateKey)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Nocturne.goldText)

                    ForEach(dateGroup.entries) { entry in
                        journalEntryCard(entry, group: group)
                    }
                }
            }
        }
        .padding(16)
        .background(Nocturne.panel.opacity(0.72), in: .rect(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }

    private func journalBookHeader(_ group: JournalBookGroup) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(group.bookTitle)
                .font(.system(.headline, design: .serif, weight: .semibold))
                .foregroundStyle(Nocturne.textPrimary)
            HStack(spacing: 6) {
                if !group.bookAuthors.isEmpty {
                    Text(group.bookAuthors)
                }
                Text("· \(group.entryCount) \(group.entryCount == 1 ? "entry" : "entries")")
            }
            .font(.caption)
            .foregroundStyle(Nocturne.textSecondary)
        }
    }

    private func journalEntryCard(_ entry: JournalEntryItem, group: JournalBookGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let quote = entry.quoteText?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
                Text("“\(quote)”")
                    .font(.system(.body, design: .serif))
                    .foregroundStyle(Nocturne.textPrimary.opacity(0.94))
            }

            if let note = entry.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                Label(note, systemImage: "note.text")
                    .font(.callout)
                    .foregroundStyle(Nocturne.goldText)
            }

            HStack(spacing: 12) {
                Button {
                    ReaderDetourBridge.shared.queue(
                        bookId: entry.bookId,
                        locatorJSON: entry.locator,
                        searchFallback: entry.quoteText,
                        isDetour: true
                    )
                    openBook(entry.bookId)
                } label: {
                    Label("Revisit Passage", systemImage: "book")
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .font(.caption)

                Button {
                    editingNoteText = entry.note ?? ""
                    editingEntry = entry
                } label: {
                    Label(entry.note?.isEmpty == false ? "Edit Note" : "Add Note", systemImage: "pencil")
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .font(.caption)

                if let quote = entry.quoteText?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
                    Button {
                        renderQuoteCard(
                            quote: quote,
                            bookId: entry.bookId,
                            bookTitle: group.bookTitle,
                            bookAuthors: group.bookAuthors,
                            bookCoverSHA: group.bookCoverSHA
                        )
                    } label: {
                        Label("Share Quote", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .font(.caption)
                }

                Spacer()
            }
        }
        .padding(12)
        .background(Nocturne.wash.opacity(0.04), in: .rect(cornerRadius: 12, style: .continuous))
    }

    private func refreshJournalGroups() async {
        do {
            let next = try await library.journalGroups(search: debouncedSearch, bookId: selectedBookId)
            if !Task.isCancelled {
                journalGroups = next
            }
        } catch {}
    }

    private func refreshBookOptions(from annotations: [LibraryAnnotation]) {
        var seen: Set<String> = []
        var options: [BookOption] = []
        for a in annotations where (a.type == "highlight" || a.type == "note") && seen.insert(a.bookId).inserted {
            options.append(BookOption(id: a.bookId, title: a.bookTitle))
        }
        bookOptions = options.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func loadBookOptions() async {
        if let all = try? await library.allAnnotations() {
            refreshBookOptions(from: all)
        }
    }

    private func triggerExport(format: HighlightExportFormat) async {
        let items = visibleRows
        guard !items.isEmpty else { return }
        do {
            let tags: [String: [String]]
            if format == .obsidian {
                tags = try await library.bookTags(for: Set(items.map(\.bookId)))
            } else {
                tags = [:]
            }
            let data = try HighlightExporter.export(items, format: format, tagsByBookId: tags)
            exportDocument = HighlightExportDocument(data: data)
            exportContentType = contentType(for: format)
            exportFilename = "Quire-Highlights.\(format.fileExtension)"
            showingExporter = true
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func contentType(for format: HighlightExportFormat) -> UTType {
        switch format {
        case .markdown, .obsidian:
            UTType(filenameExtension: "md") ?? .plainText
        case .json:
            .json
        case .csv:
            .commaSeparatedText
        }
    }

    private func renderQuoteCard(for annotation: LibraryAnnotation) {
        let quote = annotation.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        renderQuoteCard(
            quote: quote,
            bookId: annotation.bookId,
            bookTitle: annotation.bookTitle,
            bookAuthors: annotation.bookAuthors,
            bookCoverSHA: annotation.bookCoverSHA
        )
    }

    private func renderQuoteCard(
        quote: String,
        bookId: String,
        bookTitle: String,
        bookAuthors: String,
        bookCoverSHA: String?
    ) {
        let trimmed = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let coverData = bookCoverSHA.flatMap { try? Data(contentsOf: library.existingCoverURL(sha: $0, size: .detail)) }
        guard let pngData = ShareCardRenderer.renderPNG(
            QuoteShareCard(
                quote: trimmed,
                bookTitle: bookTitle,
                authors: bookAuthors,
                note: nil,
                coverData: coverData
            )
        ) else { return }
        quoteShareDraft = QuoteShareSheetSeed(pngData: pngData)
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private struct HighlightRow: View {
        let annotation: LibraryAnnotation

        var body: some View {
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(HighlightPalette(stored: annotation.color).color)
                    .frame(width: 4)
                    .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(annotation.bookTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Nocturne.textPrimary)
                            .lineLimit(1)
                        if !annotation.bookAuthors.isEmpty {
                            Text(annotation.bookAuthors)
                                .font(.caption)
                                .foregroundStyle(Nocturne.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text(Date(timeIntervalSince1970: annotation.createdAt).formatted(date: .abbreviated, time: .omitted))
                            .font(.caption2)
                            .foregroundStyle(Nocturne.textTertiary)
                    }

                    if let text = annotation.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        Text(text)
                            .font(.body)
                            .foregroundStyle(Nocturne.textPrimary.opacity(0.92))
                            .lineLimit(4)
                    }

                    if let note = annotation.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                        Label(note, systemImage: "note.text")
                            .font(.callout)
                            .foregroundStyle(Nocturne.goldText)
                            .lineLimit(3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
    }
}

private struct HighlightExportDocument: FileDocument, Sendable {
    static var readableContentTypes: [UTType] {
        [UTType(filenameExtension: "md"), .plainText, .json, .commaSeparatedText].compactMap { $0 }
    }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct QuoteShareSheetSeed: Identifiable {
    let id = UUID()
    let pngData: Data
}
