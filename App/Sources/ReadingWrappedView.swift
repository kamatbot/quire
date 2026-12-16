// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import ReaderKit
import SwiftUI
import UniformTypeIdentifiers
import AppKit

/// Monthly & Annual Reading Wrapped 4-step interactive story and PNG card exporter.
struct ReadingWrappedSheet: View {
    let library: Library
    let initialPeriod: WrappedPeriod

    enum Step: Int, CaseIterable, Identifiable {
        case activeTime = 0
        case booksFinished = 1
        case favoriteQuote = 2
        case readerType = 3
        case share = 4

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .activeTime: "Time & Days"
            case .booksFinished: "Finished"
            case .favoriteQuote: "Quote"
            case .readerType: "Reader Type"
            case .share: "Export & Share"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("quire.hidePersonality") private var hidePersonality = false

    @State private var step: Step = .activeTime
    @State private var report: ReadingWrappedReport?
    @State private var loadError: String?
    @State private var highlights: [LibraryAnnotation] = []

    // Step 3: Optional Favorite Quote (OFF by default, zero private notes)
    @State private var quoteSelection = WrappedQuoteSelection()

    // PNG Export (book titles, names, and quotes OFF by default)
    @State private var exportFormat: WrappedCardFormat = .story
    @State private var exportIncludeBookTitles = false
    @State private var exportIncludeByline = false
    @State private var exportByline = ""
    @State private var exportIncludePersonality = false
    @State private var exportedPNG: Data?
    @State private var exportedTitle = "Reading Recap"

    private var selectedHighlight: LibraryAnnotation? {
        quoteSelection.passage(in: highlights)
    }

    private var selectedQuoteText: String? {
        guard let raw = selectedHighlight?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return WrappedQuoteSelection.excerpt(raw)
    }

    private var selectedQuoteAttribution: String? {
        guard let h = selectedHighlight else { return nil }
        let source = h.bookAuthors.isEmpty ? h.bookTitle : "\(h.bookTitle) — \(h.bookAuthors)"
        return WrappedQuoteSelection.excerpt(source, limit: 120)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                stepBar
                Divider().overlay(Nocturne.glassBorder)
                mainBody
                Divider().overlay(Nocturne.glassBorder)
                bottomNavigationBar
            }
            .background(Nocturne.obsidian)
            .navigationTitle(initialPeriod.label)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .frame(minHeight: 44)
                }
            }
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 620, idealHeight: 720)
        .task { await loadData() }
        .sheet(isPresented: Binding(get: { exportedPNG != nil }, set: { if !$0 { exportedPNG = nil } })) {
            if let exportedPNG {
                ShareCardPreviewSheet(title: exportedTitle, pngData: exportedPNG)
            }
        }
    }

    // MARK: - Step Bar & Navigation

    private var stepBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Step.allCases) { s in
                    let active = step == s
                    Button {
                        navigate(to: s)
                    } label: {
                        Text(s.rawValue < 4 ? "\(s.rawValue + 1). \(s.title)" : s.title)
                            .font(.caption.weight(active ? .semibold : .medium))
                            .foregroundStyle(active ? Nocturne.silverInk : Nocturne.textSecondary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(active ? AnyShapeStyle(Nocturne.silver) : AnyShapeStyle(Nocturne.wash.opacity(0.06)), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private var mainBody: some View {
        if let loadError {
            ContentUnavailableView(
                "Could not load recap",
                systemImage: "exclamationmark.triangle",
                description: Text(loadError)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let report {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch step {
                    case .activeTime:
                        activeTimeStep(report)
                    case .booksFinished:
                        booksFinishedStep(report)
                    case .favoriteQuote:
                        favoriteQuoteStep()
                    case .readerType:
                        readerTypeStep(report)
                    case .share:
                        shareAndExportStep(report)
                    }
                }
                .padding(22)
                .frame(maxWidth: 700, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        } else {
            ProgressView("Building \(initialPeriod.label) recap…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var bottomNavigationBar: some View {
        HStack(spacing: 12) {
            if step != .activeTime {
                Button("Back") {
                    if let prev = Step(rawValue: step.rawValue - 1) {
                        navigate(to: prev)
                    }
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
            }

            Spacer()

            if step.rawValue < Step.share.rawValue {
                Button("Skip") {
                    if step == .favoriteQuote { quoteSelection.enabled = false }
                    navigate(to: .share)
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)

                Button("Next") {
                    if let next = Step(rawValue: step.rawValue + 1) {
                        navigate(to: next)
                    }
                }
                .buttonStyle(.borderedProminent)
                .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func navigate(to target: Step) {
        if reduceMotion {
            step = target
        } else {
            withAnimation(.snappy(duration: 0.22)) {
                step = target
            }
        }
    }

    // MARK: - Step 1: Active Time & Days

    private func activeTimeStep(_ report: ReadingWrappedReport) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeader(
                eyebrow: "STEP 1 OF 4 · ACTIVE TIME & DAYS",
                title: report.period.label,
                subtitle: report.hasAnyActivity
                    ? "Your reading activity recorded locally during this period."
                    : "No reading or listening activity has been logged for this period yet."
            )

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 14)], spacing: 14) {
                metricBox(
                    title: "Reading Time",
                    value: formattedMinutes(report.activeReadingMinutes),
                    detail: "\(report.activeReadingMinutes) active minutes",
                    icon: "book.fill"
                )
                metricBox(
                    title: "Active Days",
                    value: "\(report.activeDays)",
                    detail: report.activeDays == 1 ? "1 day with reading" : "\(report.activeDays) days with reading",
                    icon: "calendar"
                )
                metricBox(
                    title: "Reading Sessions",
                    value: "\(report.readingSessionCount)",
                    detail: "Recorded in-app sessions",
                    icon: "clock.fill"
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("Listening (Read Aloud) — Tracked Separately", systemImage: "headphones")
                    .font(.headline)
                    .foregroundStyle(Nocturne.textPrimary)
                HStack(spacing: 24) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(formattedMinutes(report.activeListeningMinutes))
                            .font(.title2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Nocturne.goldText)
                        Text("Listening time")
                            .font(.caption)
                            .foregroundStyle(Nocturne.textSecondary)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(report.listeningSessionCount)")
                            .font(.title2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Nocturne.textPrimary)
                        Text(report.listeningSessionCount == 1 ? "Listening session" : "Listening sessions")
                            .font(.caption)
                            .foregroundStyle(Nocturne.textSecondary)
                    }
                }
                Text("Reading pauses after five minutes on the same page. Read Aloud time is tracked separately on this device while Quire is active.")
                    .font(.caption)
                    .foregroundStyle(Nocturne.textSecondary)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .wrappedCard()
        }
    }

    // MARK: - Step 2: Books Finished

    private func booksFinishedStep(_ report: ReadingWrappedReport) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeader(
                eyebrow: "STEP 2 OF 4 · BOOKS FINISHED",
                title: "\(report.finishedCount) \(report.finishedCount == 1 ? "Book" : "Books") Finished",
                subtitle: "Deduplicated across your local library and imported reading history."
            )

            if report.finishedBooks.isEmpty {
                ContentUnavailableView(
                    "No finished books in \(report.period.label)",
                    systemImage: "books.vertical",
                    description: Text("Books you finish in Quire or import with a completion date in this period appear here.")
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .wrappedCard()
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(report.finishedBooks) { book in
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(book.title)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Nocturne.textPrimary)
                                if !book.authors.isEmpty {
                                    Text(book.authors)
                                        .font(.subheadline)
                                        .foregroundStyle(Nocturne.textSecondary)
                                }
                                HStack(spacing: 8) {
                                    if let date = book.completionDate {
                                        Text(date)
                                            .font(.caption)
                                            .foregroundStyle(Nocturne.textTertiary)
                                    }
                                    if let rating = book.rating {
                                        Text("· ★ \(String(format: "%.2g", rating))")
                                            .font(.caption)
                                            .foregroundStyle(Nocturne.goldText)
                                    }
                                }
                            }
                            Spacer()
                            Text(bookSourceLabel(book.source))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Nocturne.textSecondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Nocturne.wash.opacity(0.08), in: .capsule)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .wrappedCard()
                    }
                }
            }
        }
    }

    // MARK: - Step 3: Optional Favorite Quote

    private func favoriteQuoteStep() -> some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeader(
                eyebrow: "STEP 3 OF 4 · FAVORITE QUOTE (OPTIONAL)",
                title: "Choose a Highlight",
                subtitle: "Quotes are off by default. Private margin notes are never shown or exported."
            )

            Toggle(isOn: $quoteSelection.enabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Include a favorite quote in this recap")
                        .font(.body.weight(.medium))
                    Text("Only the passage and book attribution are used. Longer passages are shortened to fit the 280-character limit.")
                        .font(.caption)
                        .foregroundStyle(Nocturne.textSecondary)
                }
            }
            .frame(minHeight: 44)
            .padding(16)
            .wrappedCard()

            if quoteSelection.enabled {
                if highlights.isEmpty {
                    ContentUnavailableView(
                        "No library highlights yet",
                        systemImage: "highlighter",
                        description: Text("Highlight a passage while reading a book to make it available here.")
                    )
                    .padding(16)
                    .wrappedCard()
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        Text("Select a passage (\(highlights.count) available)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Nocturne.textPrimary)

                        ForEach(highlights) { item in
                            let quote = WrappedQuoteSelection.excerpt(item.text ?? "")
                            let isSelected = quoteSelection.selectedID == item.id
                            Button {
                                quoteSelection.selectedID = isSelected ? nil : item.id
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isSelected ? Nocturne.gold : Nocturne.textTertiary)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("“\(quote)”")
                                            .font(.system(.subheadline, design: .serif))
                                            .foregroundStyle(Nocturne.textPrimary)
                                            .lineLimit(isSelected ? nil : 3)
                                            .multilineTextAlignment(.leading)
                                        Text(item.bookAuthors.isEmpty ? item.bookTitle : "\(item.bookTitle) · \(item.bookAuthors)")
                                            .font(.caption)
                                            .foregroundStyle(Nocturne.textSecondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    isSelected ? Nocturne.gold.opacity(0.12) : Nocturne.wash.opacity(0.04),
                                    in: .rect(cornerRadius: 12)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .strokeBorder(isSelected ? Nocturne.gold : Nocturne.glassBorder, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(16)
                    .wrappedCard()
                }
            }
        }
    }

    // MARK: - Step 4: Reader Type

    private func readerTypeStep(_ report: ReadingWrappedReport) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeader(
                eyebrow: "STEP 4 OF 4 · READER TYPE",
                title: hidePersonality ? "Reader Type Hidden" : report.personality.title,
                subtitle: hidePersonality
                    ? "You chose to hide personality summaries."
                    : report.personality.summary
            )

            Toggle(isOn: $hidePersonality) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Hide personality")
                        .font(.body.weight(.medium))
                    Text("Turns off Reader Type across Reading Stats and recaps.")
                        .font(.caption)
                        .foregroundStyle(Nocturne.textSecondary)
                }
            }
            .frame(minHeight: 44)
            .padding(16)
            .wrappedCard()
            .onChange(of: hidePersonality) { _, hidden in
                if hidden {
                    exportIncludePersonality = false
                }
            }

            if !hidePersonality {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Why this fits", systemImage: "sparkles")
                            .font(.headline)
                            .foregroundStyle(Nocturne.goldText)
                        Spacer()
                        if !report.personality.hasSufficientEvidence {
                            Text("Neutral fallback")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Nocturne.textSecondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Nocturne.wash.opacity(0.08), in: .capsule)
                        }
                    }

                    ForEach(Array(report.personality.reasons.enumerated()), id: \.offset) { _, reason in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(Nocturne.gold)
                                .padding(.top, 2)
                            Text(reason)
                                .font(.subheadline)
                                .foregroundStyle(Nocturne.textPrimary)
                        }
                    }

                    Divider().overlay(Nocturne.glassBorder)

                    Button {
                        let card = PortraitShareCard(
                            personality: report.personality,
                            periodLabel: report.period.label,
                            byline: nil
                        )
                        exportedTitle = "Reader Portrait"
                        exportedPNG = ShareCardRenderer.renderPNG(card, scale: 2.0)
                    } label: {
                        Label("Export Portrait PNG…", systemImage: "photo")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(18)
                .wrappedCard()
            }
        }
    }

    // MARK: - Step 5: Export

    private func shareAndExportStep(_ report: ReadingWrappedReport) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            stepHeader(
                eyebrow: "EXPORT & SHARE",
                title: "Save or Share",
                subtitle: "Export PNG image cards."
            )

            offlineExportSection(report)
        }
    }

    private func offlineExportSection(_ report: ReadingWrappedReport) -> some View {
        let effectiveQuote = (quoteSelection.enabled && quoteSelection.includeInImage) ? selectedQuoteText : nil
        let effectiveAttr = effectiveQuote != nil ? selectedQuoteAttribution : nil
        let effectiveByline = exportIncludeByline ? exportByline : nil
        let effectivePersonality = !hidePersonality && exportIncludePersonality

        return VStack(alignment: .leading, spacing: 14) {
            Text("Save Image Cards (Offline)")
                .font(.headline)
                .foregroundStyle(Nocturne.textPrimary)

            Picker("Card aspect ratio", selection: $exportFormat) {
                ForEach(WrappedCardFormat.allCases) { fmt in
                    Text(fmt.label).tag(fmt)
                }
            }
            .pickerStyle(.segmented)

            Toggle("Include finished book titles", isOn: $exportIncludeBookTitles)
                .frame(minHeight: 44)
            Toggle("Include first name", isOn: $exportIncludeByline)
                .frame(minHeight: 44)
            if exportIncludeByline {
                TextField("Your first name", text: $exportByline)
                    .textFieldStyle(.roundedBorder)
            }
            if selectedQuoteText != nil {
                Toggle("Include selected quote", isOn: $quoteSelection.includeInImage)
                    .frame(minHeight: 44)
            }
            if !hidePersonality {
                Toggle("Include Reader Type", isOn: $exportIncludePersonality)
                    .frame(minHeight: 44)
            }

            HStack {
                Spacer()
                WrappedShareCard(
                    report: report,
                    format: exportFormat,
                    includeBookTitles: exportIncludeBookTitles,
                    byline: effectiveByline,
                    quote: effectiveQuote,
                    quoteAttribution: effectiveAttr,
                    includePersonality: effectivePersonality
                )
                .scaleEffect(exportFormat == .story ? 0.36 : 0.48)
                .frame(
                    width: exportFormat.size.width * (exportFormat == .story ? 0.36 : 0.48),
                    height: exportFormat.size.height * (exportFormat == .story ? 0.36 : 0.48)
                )
                .clipShape(.rect(cornerRadius: 16))
                Spacer()
            }

            Text("Works offline. Exported PNGs are local images and cannot be revoked once shared.")
                .font(.caption)
                .foregroundStyle(Nocturne.textSecondary)

            HStack(spacing: 10) {
                Button {
                    renderWrappedPNG(
                        report: report,
                        format: .story,
                        includeBookTitles: exportIncludeBookTitles,
                        byline: effectiveByline,
                        quote: effectiveQuote,
                        attribution: effectiveAttr,
                        includePersonality: effectivePersonality
                    )
                } label: {
                    Label("Export 9:16 Story…", systemImage: "rectangle.portrait")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    renderWrappedPNG(
                        report: report,
                        format: .square,
                        includeBookTitles: exportIncludeBookTitles,
                        byline: effectiveByline,
                        quote: effectiveQuote,
                        attribution: effectiveAttr,
                        includePersonality: effectivePersonality
                    )
                } label: {
                    Label("Export 1:1 Square…", systemImage: "square")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(18)
        .wrappedCard()
    }

    private func renderWrappedPNG(
        report: ReadingWrappedReport,
        format: WrappedCardFormat,
        includeBookTitles: Bool,
        byline: String?,
        quote: String?,
        attribution: String?,
        includePersonality: Bool
    ) {
        let card = WrappedShareCard(
            report: report,
            format: format,
            includeBookTitles: includeBookTitles,
            byline: byline,
            quote: quote,
            quoteAttribution: attribution,
            includePersonality: includePersonality
        )
        exportedTitle = "\(report.period.label) Recap (\(format.label))"
        exportedPNG = ShareCardRenderer.renderPNG(card, proposedSize: format.size, scale: 2.0)
    }

    private func loadData() async {
        do {
            async let loadedReport = library.readingWrapped(for: initialPeriod)
            async let loadedHighlights = library.allAnnotations(type: .highlight)
            report = try await loadedReport
            let filtered = (try await loadedHighlights).filter {
                !($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            highlights = filtered
        } catch {
            loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func stepHeader(eyebrow: String, title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(eyebrow)
                .font(.caption2.weight(.bold))
                .tracking(1.6)
                .foregroundStyle(Nocturne.goldText)
            Text(title)
                .font(.system(.title, design: .serif, weight: .semibold))
                .foregroundStyle(Nocturne.textPrimary)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(Nocturne.textSecondary)
        }
    }

    private func metricBox(title: String, value: String, detail: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.medium))
                .foregroundStyle(Nocturne.goldText)
            Text(value)
                .font(.system(size: 28, weight: .semibold).monospacedDigit())
                .foregroundStyle(Nocturne.textPrimary)
            Text(detail)
                .font(.caption)
                .foregroundStyle(Nocturne.textSecondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wrappedCard()
    }

    private func bookSourceLabel(_ source: WrappedBookSource) -> String {
        switch source {
        case .local: "Library"
        case .history: "History"
        case .both: "Library + History"
        }
    }

    private func formattedMinutes(_ minutes: Int) -> String {
        let hours = minutes / 60
        let rem = minutes % 60
        if hours > 0 {
            return rem > 0 ? "\(hours)h \(rem)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Opt-in, strictly local Shelf Roast sheet using 3–6 user-selected books.
struct ShelfRoastSheet: View {
    let library: Library

    @Environment(\.dismiss) private var dismiss
    @AppStorage("quire.hideRoast") private var hideRoast = false

    @State private var searchText = ""
    @State private var books: [BookSummary] = []
    @State private var isLoading = true
    @State private var selectedBooks: [BookSummary] = []
    @State private var variant = 0
    @State private var exportedPNG: Data?

    private var selectedWorks: [ShelfWork] {
        selectedBooks.map { ShelfWork($0) }
    }

    private var roast: ShelfRoast? {
        ShelfRoastGenerator.roast(for: selectedWorks, variant: variant)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Pick \(ShelfRoastGenerator.minItems) to \(ShelfRoastGenerator.maxItems) books from your library for a playful, local-only roast based strictly on those titles.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Toggle("Hide shelf roast in Reading Stats", isOn: $hideRoast)
                            .frame(minHeight: 44)
                    }
                }

                if let roast {
                    Section("Your Shelf Roast") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(roast.headline)
                                .font(.system(.title3, design: .serif, weight: .semibold))
                            Text(roast.line)
                                .font(.body)
                            Text(roast.disclaimer)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            HStack(spacing: 10) {
                                Button {
                                    variant = (variant + 1) % ShelfRoastGenerator.variantCount
                                } label: {
                                    Label("Next Variant", systemImage: "arrow.triangle.2.circlepath")
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                }
                                .buttonStyle(.bordered)

                                Button {
                                    exportedPNG = ShareCardRenderer.renderPNG(
                                        ShelfRoastShareCard(roast: roast),
                                        scale: 2.0
                                    )
                                } label: {
                                    Label("Save Image…", systemImage: "photo")
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .padding(.top, 4)
                        }
                        .padding(.vertical, 4)
                    }
                } else {
                    Section("Selected (\(selectedBooks.count)/\(ShelfRoastGenerator.maxItems))") {
                        Text("Choose at least \(ShelfRoastGenerator.minItems) books below to generate a roast.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                if !selectedBooks.isEmpty {
                    Section("Selected Titles (\(selectedBooks.count)/\(ShelfRoastGenerator.maxItems))") {
                        ForEach(selectedBooks) { book in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(book.title).font(.body.weight(.medium)).lineLimit(1)
                                    if !book.authors.isEmpty {
                                        Text(book.authors).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer()
                                Button("Remove", systemImage: "minus.circle", role: .destructive) {
                                    selectedBooks.removeAll { $0.id == book.id }
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .frame(minWidth: 44, minHeight: 44)
                            }
                        }
                    }
                }

                Section("Your Library") {
                    TextField("Search books", text: $searchText)
                        .textFieldStyle(.roundedBorder)

                    if isLoading {
                        ProgressView("Loading library…")
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding()
                    } else if books.isEmpty {
                        ContentUnavailableView(
                            searchText.isEmpty ? "Your library is empty" : "No matching books",
                            systemImage: "books.vertical"
                        )
                    } else {
                        ForEach(books) { book in
                            let selected = selectedBooks.contains { $0.id == book.id }
                            let full = selectedBooks.count >= ShelfRoastGenerator.maxItems
                            Button {
                                toggleSelection(book)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected ? Nocturne.gold : .secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(book.title)
                                            .font(.body)
                                            .lineLimit(1)
                                        if !book.authors.isEmpty {
                                            Text(book.authors)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .disabled(!selected && full)
                            .frame(minHeight: 44)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .navigationTitle("Roast My Shelf")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .frame(minHeight: 44)
                }
            }
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 560, idealHeight: 640)
        .task(id: searchText) { await refreshBooks() }
        .sheet(isPresented: Binding(get: { exportedPNG != nil }, set: { if !$0 { exportedPNG = nil } })) {
            if let exportedPNG {
                ShareCardPreviewSheet(title: "Shelf Roast Card", pngData: exportedPNG)
            }
        }
    }

    private func toggleSelection(_ book: BookSummary) {
        if let idx = selectedBooks.firstIndex(where: { $0.id == book.id }) {
            selectedBooks.remove(at: idx)
        } else if selectedBooks.count < ShelfRoastGenerator.maxItems {
            selectedBooks.append(book)
        }
    }

    private func refreshBooks() async {
        if !searchText.isEmpty {
            try? await Task.sleep(for: .milliseconds(160))
        }
        guard !Task.isCancelled else { return }
        let q = BookQuery(sort: searchText.isEmpty ? .recentlyRead : .title, search: searchText)
        let rows = (try? await library.books(q, limit: 80)) ?? []
        if !Task.isCancelled {
            books = rows
            isLoading = false
        }
    }
}

private extension View {
    func wrappedCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return background(Nocturne.panel.opacity(0.72), in: shape)
            .overlay(shape.strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }
}
