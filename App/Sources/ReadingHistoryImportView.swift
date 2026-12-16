// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI
import UniformTypeIdentifiers

/// Local Goodreads / The StoryGraph CSV reading history importer and history browser.
struct ReadingHistoryImportSheet: View {
    let library: Library

    enum SourceOverride: String, CaseIterable, Identifiable {
        case auto = "Auto-detect"
        case goodreads = "Goodreads"
        case storygraph = "The StoryGraph"

        var id: Self { self }

        var historySource: ReadingHistorySource? {
            switch self {
            case .auto: nil
            case .goodreads: .goodreads
            case .storygraph: .storygraph
            }
        }
    }

    enum RecordFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case historyOnly = "History Only"
        case linked = "Linked"

        var id: Self { self }
    }

    @Environment(\.dismiss) private var dismiss

    // File picking & parsing
    @State private var showCSVImporter = false
    @State private var sourceOverride: SourceOverride = .auto
    @State private var stagedFileURL: URL?
    @State private var stagedTempDir: URL?
    @State private var stagedFileName: String?
    @State private var isParsing = false
    @State private var parseTask: Task<Void, Never>?
    @State private var parseError: String?

    // Preview & resolutions
    @State private var preview: ReadingHistoryPreview?
    @State private var resolutions: [Int: ReadingHistoryResolution] = [:]
    @State private var showUnrecognizedDetails = false

    // Commit
    @State private var isCommitting = false
    @State private var commitTask: Task<Void, Never>?
    @State private var commitDone = 0
    @State private var commitTotal = 0
    @State private var commitError: String?
    @State private var commitReport: ReadingHistoryBatchReport?

    // Existing history browser
    @State private var records: [ReadingHistoryRecord] = []
    @State private var batches: [ReadingHistoryBatch] = []
    @State private var isLoadingHistory = true
    @State private var recordFilter: RecordFilter = .all
    @State private var searchText = ""
    @State private var batchToUndo: ReadingHistoryBatch?
    @State private var statusBanner: String?
    @State private var actionError: String?

    // Linking a local copy to a history-only record
    @State private var linkingRecord: ReadingHistoryRecord?
    @State private var showBookImporter = false
    @State private var isLinkingCopy = false
    private struct PendingLink {
        let record: ReadingHistoryRecord
        let book: BookSummary
    }
    @State private var pendingLink: PendingLink?

    private var importableCount: Int {
        guard let preview else { return 0 }
        var count = 0
        for row in preview.rows {
            let res = resolutions[row.rowIndex]
            switch row.classification {
            case .new, .matchedLocalBook:
                if res != .skip { count += 1 }
            case .ambiguousLocalBook:
                if case .useExisting = res { count += 1 }
                else if res == .keepSeparate { count += 1 }
            case .duplicate, .unrecognized:
                break
            }
        }
        return count
    }

    private var ambiguousRows: [ReadingHistoryPreviewRow] {
        preview?.rows.filter {
            if case .ambiguousLocalBook = $0.classification { return true }
            return false
        } ?? []
    }

    private var unrecognizedRows: [ReadingHistoryPreviewRow] {
        preview?.rows.filter {
            if case .unrecognized = $0.classification { return true }
            return false
        } ?? []
    }

    private var filteredRecords: [ReadingHistoryRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return records.filter { record in
            switch recordFilter {
            case .all: break
            case .historyOnly:
                guard record.localBookId == nil else { return false }
            case .linked:
                guard record.localBookId != nil else { return false }
            }
            if query.isEmpty { return true }
            return record.title.localizedStandardContains(query)
                || record.authors.localizedStandardContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                importHeaderSection

                if isParsing {
                    parsingSection
                } else if let parseError {
                    parseErrorSection(parseError)
                } else if let preview {
                    previewSummarySection(preview)
                    if !ambiguousRows.isEmpty {
                        ambiguousMatchesSection.disabled(isCommitting)
                    }
                    if !unrecognizedRows.isEmpty {
                        unrecognizedSection
                    }
                    commitSection(preview)
                }

                if let commitReport {
                    completionSection(commitReport)
                }

                if let statusBanner {
                    Section {
                        Label(statusBanner, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }

                if let actionError {
                    Section {
                        Label(actionError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }

                if !batches.isEmpty {
                    batchesSection.disabled(isCommitting)
                }

                historyBrowserSection
                    .disabled(isCommitting)
            }
            .listStyle(.inset)
            .navigationTitle("Reading History")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .disabled(isCommitting || isLinkingCopy)
                        .frame(minHeight: 44)
                }
            }
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 560, idealHeight: 680)
        .interactiveDismissDisabled(isCommitting || isLinkingCopy)
        .task { await reloadHistory() }
        .onDisappear {
            parseTask?.cancel()
            commitTask?.cancel()
            cleanupStagedFile()
        }
        .fileImporter(
            isPresented: $showCSVImporter,
            allowedContentTypes: [.commaSeparatedText, .plainText],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    handlePickedCSV(url)
                }
            case .failure(let error):
                guard (error as? CocoaError)?.code != .userCancelled else { return }
                parseError = error.localizedDescription
            }
        }
        .background {
            Color.clear.fileImporter(
                isPresented: $showBookImporter,
                allowedContentTypes: [.epub, .pdf, .mobi, .azw3, .cbz],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first, let target = linkingRecord {
                        Task { await importAndLinkCopy(url: url, for: target) }
                    }
                    linkingRecord = nil
                case .failure(let error):
                    linkingRecord = nil
                    guard (error as? CocoaError)?.code != .userCancelled else { return }
                    actionError = error.localizedDescription
                }
            }
        }
        .confirmationDialog(
            "Link this copy to your history?",
            isPresented: Binding(get: { pendingLink != nil }, set: { if !$0 { pendingLink = nil } }),
            titleVisibility: .visible,
            presenting: pendingLink
        ) { target in
            Button("Link Copy") {
                Task { await confirmLink(target) }
            }
            Button("Keep Separate", role: .cancel) {}
        } message: { target in
            Text("History entry\n\(target.record.title) · \(target.record.authors)\n\nLibrary copy\n\(target.book.title) · \(target.book.authors)\n\nThe book stays in your library either way.")
        }
        .confirmationDialog(
            "Undo import of “\(batchToUndo?.fileName ?? "this batch")”?",
            isPresented: Binding(get: { batchToUndo != nil }, set: { if !$0 { batchToUndo = nil } }),
            titleVisibility: .visible
        ) {
            Button("Undo Import", role: .destructive) {
                if let target = batchToUndo {
                    batchToUndo = nil
                    Task { await undoBatch(target.id) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes unedited entries added by this import batch. Books you manually linked or edited are kept.")
        }
    }

    // MARK: - Sections

    private var importHeaderSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Text("Import your Goodreads or The StoryGraph CSV export locally. Quire matches books against your library, keeps history entries separate from actual book files, and discards private reviews and personal notes by default.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button {
                        showCSVImporter = true
                    } label: {
                        Label(stagedFileName == nil ? "Choose CSV File…" : "Choose Different CSV…", systemImage: "doc.badge.plus")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isParsing || isCommitting)

                    if stagedFileURL != nil {
                        Button("Clear") {
                            resetImportDraft()
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                        .disabled(isParsing || isCommitting)
                    }
                }

                if let stagedFileName {
                    HStack {
                        Label(stagedFileName, systemImage: "doc.text")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        if let detected = preview?.detectedSource {
                            Text("Detected: \(detected.displayName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Picker("CSV Source", selection: $sourceOverride) {
                        ForEach(SourceOverride.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: sourceOverride) { _, newValue in
                        if let stagedFileURL {
                            startParsing(url: stagedFileURL, overrideSource: newValue.historySource)
                        }
                    }
                    .disabled(isParsing || isCommitting)
                }

                Label(
                    "Local-only boundary: history stays on this device and never creates placeholder ebook files.",
                    systemImage: "lock.shield"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        } header: {
            Text("Import Reading History")
        }
    }

    private var parsingSection: some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Parsing CSV in background…")
                        .font(.body.weight(.medium))
                    if let stagedFileName {
                        Text(stagedFileName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) {
                    cancelParsing()
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
            }
            .padding(.vertical, 4)
        }
    }

    private func parseErrorSection(_ message: String) -> some View {
        Section("Could Not Parse CSV") {
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.subheadline)
                if let stagedFileURL {
                    Button("Retry Parse") {
                        startParsing(url: stagedFileURL, overrideSource: sourceOverride.historySource)
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func previewSummarySection(_ preview: ReadingHistoryPreview) -> some View {
        Section("Review Summary (\(preview.source.displayName))") {
            LabeledContent("Total rows", value: "\(preview.rows.count)")
            LabeledContent("New history entries", value: "\(preview.newCount)")
            LabeledContent("Matched local books", value: "\(preview.matchedCount)")
            LabeledContent("Duplicates (skipped by default)", value: "\(preview.duplicateCount)")
            LabeledContent("Ambiguous matches", value: "\(preview.ambiguousCount)")
            LabeledContent("Unrecognized rows", value: "\(preview.unrecognizedCount)")

            if preview.missingDateCount > 0 || preview.missingRatingCount > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    if preview.missingDateCount > 0 {
                        Label("\(preview.missingDateCount) finished \(preview.missingDateCount == 1 ? "book has" : "books have") no completion date", systemImage: "calendar.badge.exclamationmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if preview.missingRatingCount > 0 {
                        Label("\(preview.missingRatingCount) \(preview.missingRatingCount == 1 ? "row has" : "rows have") no rating", systemImage: "star.slash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }

            Label("Private reviews and personal notes in the CSV are discarded automatically.", systemImage: "eye.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var ambiguousMatchesSection: some View {
        Section {
            ForEach(ambiguousRows) { row in
                if case .ambiguousLocalBook(let candidates) = row.classification {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(row.title)
                            .font(.body.weight(.semibold))
                        if !row.authors.isEmpty {
                            Text(row.authors)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text(row.explanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Picker("Resolution", selection: resolutionBinding(for: row.rowIndex)) {
                            Text("Skip").tag(ReadingHistoryResolution.skip)
                            ForEach(candidates) { candidate in
                                let label = candidate.authors.isEmpty
                                    ? "Use existing title: \(candidate.title)"
                                    : "Use existing title: \(candidate.title) — \(candidate.authors)"
                                Text(label).tag(ReadingHistoryResolution.useExisting(bookId: candidate.id))
                            }
                            Text("Keep separate").tag(ReadingHistoryResolution.keepSeparate)
                        }
                        .pickerStyle(.menu)
                        .frame(minHeight: 44)
                    }
                    .padding(.vertical, 4)
                }
            }
        } header: {
            Text("Ambiguous Matches (\(ambiguousRows.count))")
        } footer: {
            Text("Choose whether to link each entry to an existing book in your library, keep it separate, or skip it.")
        }
    }

    private var unrecognizedSection: some View {
        Section {
            DisclosureGroup(
                "Unrecognized rows (\(unrecognizedRows.count))",
                isExpanded: $showUnrecognizedDetails
            ) {
                ForEach(unrecognizedRows.prefix(100)) { row in
                    if case .unrecognized(let reason) = row.classification {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.title.isEmpty ? "Row \(row.rowIndex + 1)" : row.title)
                                .font(.subheadline.weight(.medium))
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }

    private func commitSection(_ preview: ReadingHistoryPreview) -> some View {
        Section {
            if isCommitting {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(commitDone), total: Double(max(1, commitTotal)))
                    Button("Cancel Import", role: .cancel) { commitTask?.cancel() }
                        .buttonStyle(.bordered)
                    Text("Saving \(commitDone) of \(commitTotal) rows…")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                if let commitError {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(commitError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.subheadline)
                        Text("Nothing was saved yet. Your review choices are preserved.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    guard commitTask == nil else { return }
                    isCommitting = true
                    commitTask = Task { await commitPreview(preview) }
                } label: {
                    Label(
                        commitError == nil
                            ? "Save \(importableCount) \(importableCount == 1 ? "Entry" : "Entries")"
                            : "Retry Save",
                        systemImage: "tray.and.arrow.down.fill"
                    )
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(importableCount == 0)
            }
        }
    }

    private func completionSection(_ report: ReadingHistoryBatchReport) -> some View {
        Section("Import Complete") {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(report.addedCount) \(report.addedCount == 1 ? "entry" : "entries") added · \(report.linkedCount) linked to local books · \(report.skippedCount) skipped")
                    .font(.subheadline.weight(.medium))

                HStack(spacing: 10) {
                    Button(role: .destructive) {
                        batchToUndo = report.batch
                    } label: {
                        Label("Undo import", systemImage: "arrow.uturn.backward")
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var batchesSection: some View {
        Section("Import Batches") {
            ForEach(batches) { batch in
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(batch.fileName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("\(batch.source.displayName) · \(batch.importedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(batch.addedCount) added · \(batch.linkedCount) linked · \(batch.skippedCount) skipped")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Undo", role: .destructive) {
                        batchToUndo = batch
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                }
            }
        }
    }

    private var historyBrowserSection: some View {
        Section {
            if isLoadingHistory {
                ProgressView("Loading reading history…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding()
            } else if records.isEmpty {
                ContentUnavailableView(
                    "No reading history imported yet",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Import a Goodreads or StoryGraph CSV above to view and link past reads.")
                )
            } else {
                Picker("Filter history", selection: $recordFilter) {
                    ForEach(RecordFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)

                TextField("Search imported books", text: $searchText)
                    .textFieldStyle(.roundedBorder)

                if filteredRecords.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ForEach(filteredRecords) { record in
                        historyRecordRow(record)
                    }
                }
            }
        } header: {
            Text("Imported History (\(records.count))")
        }
    }

    private func historyRecordRow(_ record: ReadingHistoryRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.title)
                        .font(.body.weight(.semibold))
                    if !record.authors.isEmpty {
                        Text(record.authors)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text(statusLabel(record.status))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.secondary.opacity(0.14), in: .capsule)
            }

            HStack(spacing: 10) {
                Text(record.source.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let date = record.completionDate {
                    Text("· \(date)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let rating = record.rating {
                    let scale = record.ratingScale ?? 5
                    let formatted = rating.rounded() == rating
                        ? "\(Int(rating))/\(scale)"
                        : String(format: "%.2g/%d", rating, scale)
                    Text("· ★ \(formatted)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if record.readIndex > 1 {
                    Text("· Read #\(record.readIndex)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if record.localBookId != nil {
                Label("Linked to local book", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            } else {
                HStack {
                    Label("History only (no file)", systemImage: "book.closed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        linkingRecord = record
                        showBookImporter = true
                    } label: {
                        Label("Add my copy…", systemImage: "plus.circle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(minHeight: 44)
                    .disabled(isLinkingCopy)
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Actions

    private func resolutionBinding(for rowIndex: Int) -> Binding<ReadingHistoryResolution> {
        Binding(
            get: { resolutions[rowIndex] ?? .skip },
            set: { resolutions[rowIndex] = $0 }
        )
    }

    private func handlePickedCSV(_ url: URL) {
        resetImportDraft()
        commitReport = nil
        statusBanner = nil
        actionError = nil

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "QuireHistoryImport-\(UUID().uuidString)", directoryHint: .isDirectory)
        let fileName = url.lastPathComponent
        let destURL = tempDir.appending(path: fileName)

        isParsing = true
        parseTask = Task {
            do {
                try await Task.detached(priority: .utility) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: destURL)
                }.value

                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: tempDir)
                    return
                }

                stagedTempDir = tempDir
                stagedFileURL = destURL
                stagedFileName = fileName

                // Retain the staged copy on parse failure so source overrides and retries work.
                parseTask = nil
                startParsing(url: destURL, overrideSource: nil)
            } catch {
                try? FileManager.default.removeItem(at: tempDir)
                guard !Task.isCancelled else { return }
                isParsing = false
                parseError = error.localizedDescription
            }
        }
    }

    private func startParsing(url: URL, overrideSource: ReadingHistorySource?) {
        parseTask?.cancel()
        preview = nil
        resolutions = [:]
        parseError = nil
        commitError = nil
        isParsing = true
        parseTask = Task {
            do {
                let parsed = try await library.previewReadingHistoryCSV(at: url, overrideSource: overrideSource)
                guard !Task.isCancelled else { return }
                applyPreview(parsed)
            } catch {
                guard !Task.isCancelled else { return }
                parseError = error.localizedDescription
            }
            isParsing = false
            parseTask = nil
        }
    }

    private func applyPreview(_ parsed: ReadingHistoryPreview) {
        preview = parsed
        var nextResolutions: [Int: ReadingHistoryResolution] = [:]
        for row in parsed.rows {
            if case .ambiguousLocalBook = row.classification {
                nextResolutions[row.rowIndex] = .skip
            }
        }
        resolutions = nextResolutions
    }

    private func cancelParsing() {
        parseTask?.cancel()
        parseTask = nil
        isParsing = false
    }

    private func resetImportDraft() {
        cancelParsing()
        cleanupStagedFile()
        stagedFileURL = nil
        stagedFileName = nil
        sourceOverride = .auto
        preview = nil
        resolutions = [:]
        parseError = nil
        commitError = nil
    }

    private func cleanupStagedFile() {
        if let stagedTempDir {
            try? FileManager.default.removeItem(at: stagedTempDir)
        }
        stagedTempDir = nil
    }

    private func commitPreview(_ preview: ReadingHistoryPreview) async {
        isCommitting = true
        commitDone = 0
        commitTotal = preview.rows.count
        commitError = nil
        actionError = nil
        statusBanner = nil
        defer { isCommitting = false; commitTask = nil }

        do {
            let report = try await library.commitReadingHistoryImport(preview, resolutions: resolutions) { done, total in
                Task { @MainActor in
                    self.commitDone = done
                    self.commitTotal = total
                }
            }
            commitReport = report
            self.preview = nil
            self.resolutions = [:]
            cleanupStagedFile()
            stagedFileURL = nil
            stagedFileName = nil
            await reloadHistory()
        } catch is CancellationError {
            statusBanner = "Import cancelled. No entries were saved."
        } catch {
            commitError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func undoBatch(_ batchId: String) async {
        actionError = nil
        statusBanner = nil
        do {
            let deleted = try await library.undoReadingHistoryBatch(batchId: batchId)
            if commitReport?.batch.id == batchId {
                commitReport = nil
            }
            await reloadHistory()
            statusBanner = "Undid import batch (\(deleted) unedited \(deleted == 1 ? "entry" : "entries") removed)."
        } catch {
            actionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func importAndLinkCopy(url: URL, for record: ReadingHistoryRecord) async {
        isLinkingCopy = true
        actionError = nil
        statusBanner = nil
        defer { isLinkingCopy = false }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let results = await library.importFiles([url])
        guard let first = results.first else {
            actionError = "No book file could be imported."
            return
        }

        let bookId: String
        switch first {
        case .imported(let id), .duplicate(let id):
            bookId = id
        case .failed(let reason):
            actionError = "Could not import copy: \(reason)"
            return
        }

        do {
            guard let book = try await library.summary(id: bookId) else {
                throw ReadingHistoryImportError.bookNotFound
            }
            pendingLink = PendingLink(record: record, book: book)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func confirmLink(_ target: PendingLink) async {
        isLinkingCopy = true
        defer { isLinkingCopy = false }
        let record = target.record
        do {
            try await library.linkHistoryRecord(historyId: record.id, toBookId: target.book.id)
            await reloadHistory()
            statusBanner = "Linked “\(record.title)” to your local book copy."
        } catch {
            actionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func reloadHistory() async {
        do {
            async let loadedRecords = library.readingHistoryRecords()
            async let loadedBatches = library.readingHistoryBatches()
            records = try await loadedRecords
            batches = try await loadedBatches
            isLoadingHistory = false
        } catch {
            isLoadingHistory = false
            actionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func statusLabel(_ status: ReadingHistoryStatus) -> String {
        switch status {
        case .finished: "Finished"
        case .reading: "Reading"
        case .toRead: "To Read"
        case .dnf: "Did Not Finish"
        }
    }
}
