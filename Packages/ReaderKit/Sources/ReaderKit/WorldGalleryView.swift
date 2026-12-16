// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import SwiftUI
import AppKit

public enum WorldGalleryTab: String, CaseIterable, Identifiable, Sendable {
    case timeline = "Timeline & Appearances"
    case connections = "Connections & Locations"
    case gallery = "Private Scene Gallery"
    case export = "Cleared Art Export"

    public var id: String { rawValue }
}

enum WorldGalleryFormatter {
    static func boundaryLabel(chapterIndex: Int, progress: Double) -> String {
        let ch = max(1, chapterIndex + 1)
        let pct = Int((min(max(progress, 0), 1) * 100).rounded())
        return "As of Chapter \(ch) · \(pct)%"
    }

    static func thresholdLabel(_ threshold: Double) -> String {
        "\(Int((min(max(threshold, 0), 1) * 100).rounded()))%"
    }

    static func chapterIndex(fromLocatorJSON json: String?) -> Int {
        guard let json, let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let spine = obj["spineIndex"] as? Int else {
            return 0
        }
        return max(0, spine)
    }
}

public struct BookWorldGalleryView: View {
    let library: Library
    let bookId: String
    let explicitTitle: String?

    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: WorldGalleryTab = .timeline
    @State private var snapshot: WorldCollectionSnapshot?
    @State private var bookTitle: String
    @State private var currentChapterIndex = 0
    @State private var currentLocatorJSON = "{}"
    @State private var editionHash = ""
    @State private var cachedMapPlaces: [MapPlace] = []

    @State private var useStricterLimit = false
    @State private var stricterLimit = 1.0
    @State private var includeFinishedEdition = false

    @State private var archiveRevision = 0
    @State private var isLoading = true
    @State private var errorMessage: String?

    @State private var composerTarget: SceneComposerTarget?
    @State private var correctingAsset: WorldVisualAsset?
    @State private var draftCaption = ""
    @State private var draftClearedForExport = true
    @State private var showingTrailerStudio = false

    @State private var isExporting = false
    @State private var exportResult: ClearedCollectionExportResult?
    @State private var exportError: String?

    public init(library: Library, bookId: String, title: String? = nil) {
        self.library = library
        self.bookId = bookId
        self.explicitTitle = title
        _bookTitle = State(initialValue: title ?? "World Gallery")
    }

    private var activeStricterLimit: Double? {
        useStricterLimit ? stricterLimit : nil
    }

    private var readingBoundaryText: String {
        WorldGalleryFormatter.boundaryLabel(
            chapterIndex: currentChapterIndex,
            progress: snapshot?.readingProgress ?? 0
        )
    }

    private var effectiveRevealText: String {
        WorldGalleryFormatter.thresholdLabel(snapshot?.effectiveThreshold ?? 0)
    }

    private var clearedAssetsForStudioAndComposer: [WorldVisualAsset] {
        (snapshot?.assets ?? []).filter { $0.clearedForExport && !$0.isArchived }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                boundaryHeader
                Divider()
                Picker("Section", selection: $selectedTab) {
                    ForEach(WorldGalleryTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider()

                Group {
                    if isLoading && snapshot == nil {
                        ProgressView("Loading world archive…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let errorMessage, snapshot == nil {
                        ContentUnavailableView(
                            "Couldn’t Load World Archive",
                            systemImage: "exclamationmark.triangle",
                            description: Text(errorMessage)
                        )
                    } else {
                        tabContent
                    }
                }
            }
            .navigationTitle(bookTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Create Scene", systemImage: "wand.and.stars") {
                        openNewSceneComposer()
                    }
                    Button("Trailer Studio", systemImage: "film") {
                        showingTrailerStudio = true
                    }
                }
            }
        }
        .frame(minWidth: 780, minHeight: 620)
        .task {
            await loadArchive(syncInitialLimit: true)
        }
        .onChange(of: useStricterLimit) {
            Task { await loadArchive(syncInitialLimit: false) }
        }
        .onChange(of: stricterLimit) {
            if useStricterLimit {
                Task { await loadArchive(syncInitialLimit: false) }
            }
        }
        .onChange(of: includeFinishedEdition) {
            Task { await loadArchive(syncInitialLimit: false) }
        }
        .sheet(item: $composerTarget) { target in
            SceneComposerSheet(
                library: library,
                target: target,
                clearedAssets: clearedAssetsForStudioAndComposer
            ) { _ in
                Task { await loadArchive(syncInitialLimit: false) }
            }
        }
        .sheet(item: $correctingAsset) { asset in
            correctAssetSheet(asset)
        }
        .sheet(isPresented: $showingTrailerStudio) {
            BookTrailerStudioView(library: library, bookId: bookId, title: bookTitle,
                                 spoilerCeiling: activeStricterLimit, finishedEdition: includeFinishedEdition)
        }
    }

    private var boundaryHeader: some View {
        HStack(spacing: 12) {
            Label(readingBoundaryText, systemImage: "bookmark.fill")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.fill.secondary, in: .capsule)

            Label("Reveal threshold: \(effectiveRevealText)", systemImage: "eye")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.fill.quaternary, in: .capsule)

            if let snapshot, snapshot.isFinished && includeFinishedEdition {
                Text("Finished-Book Edition")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.teal)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.teal.opacity(0.14), in: .capsule)
            }

            if useStricterLimit {
                Text("Stricter Cap Active")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.orange.opacity(0.14), in: .capsule)
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .timeline:
            timelineAndAppearancesTab
        case .connections:
            connectionsAndLocationsTab
        case .gallery:
            privateSceneGalleryTab
        case .export:
            clearedArtExportTab
        }
    }

    // MARK: - Tab 1: Timeline & Appearances

    private var timelineAndAppearancesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Timeline Events")
                        .font(.headline)

                    let events = snapshot?.events ?? []
                    if events.isEmpty {
                        Text("No timeline events recorded up to \(effectiveRevealText).")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(events) { event in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(event.title)
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text("Ch. \(event.chapterIndex + 1) · \(WorldGalleryFormatter.thresholdLabel(event.spoilerThreshold))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Text(event.summary)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    if let place = event.placeName, !place.isEmpty {
                                        Label(place, systemImage: "mappin.and.ellipse")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    if !event.characterNames.isEmpty {
                                        Label(event.characterNames.joined(separator: ", "), systemImage: "person.2")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Appearance History")
                            .font(.headline)
                        Spacer()
                        Text("Earlier spoiler-safe portraits stay preserved across regenerations")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    let history = snapshot?.appearanceHistory ?? []
                    if history.isEmpty {
                        Text("No visual entries recorded yet up to \(effectiveRevealText).")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(history) { asset in
                            assetRowCard(asset)
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    // MARK: - Tab 2: Connections & Locations

    private var connectionsAndLocationsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Character & World Connections")
                        .font(.headline)

                    let relationships = snapshot?.relationships ?? []
                    if relationships.isEmpty {
                        Text("No relationship edges recorded up to \(effectiveRevealText).")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(relationships) { edge in
                            HStack(spacing: 10) {
                                Text(edge.fromName)
                                    .font(.subheadline.weight(.semibold))
                                Text("— \(edge.relation) —")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(edge.toName)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text("Ch. \(edge.chapterIndex + 1) · \(WorldGalleryFormatter.thresholdLabel(edge.spoilerThreshold))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Text("Visited Locations")
                        .font(.headline)

                    let placeAssets = (snapshot?.assets ?? []).filter { $0.kind == .place || $0.kind == .map }
                    let eventPlaces = Set((snapshot?.events ?? []).compactMap(\.placeName).filter { !$0.isEmpty })
                    let mapPlaces = cachedMapPlaces

                    if placeAssets.isEmpty && eventPlaces.isEmpty && mapPlaces.isEmpty {
                        Text("No visited locations recorded up to \(effectiveRevealText).")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(placeAssets) { asset in
                            assetRowCard(asset)
                        }
                        ForEach(mapPlaces) { place in
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "map")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(place.name)
                                            .font(.subheadline.weight(.semibold))
                                        Text(place.kind.capitalized)
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.fill.secondary, in: .capsule)
                                    }
                                    Text(place.summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Create Scene") {
                                    openComposer(
                                        entryKey: SceneComposerService.entryKey(for: place.name),
                                        kind: .place,
                                        title: place.name,
                                        summary: place.summary
                                    )
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(12)
                            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
                        }
                        ForEach(Array(eventPlaces.sorted()), id: \.self) { placeName in
                            if !mapPlaces.contains(where: { $0.name == placeName }) {
                                HStack {
                                    Label(placeName, systemImage: "mappin.and.ellipse")
                                        .font(.subheadline.weight(.medium))
                                    Spacer()
                                    Button("Create Scene") {
                                        openComposer(
                                            entryKey: SceneComposerService.entryKey(for: placeName),
                                            kind: .place,
                                            title: placeName,
                                            summary: nil
                                        )
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(12)
                                .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    // MARK: - Tab 3: Private Scene Gallery

    private var privateSceneGalleryTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Private Scene Gallery")
                            .font(.headline)
                        Text("Active scenes, portraits, and places visible up to \(effectiveRevealText).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Create Scene", systemImage: "wand.and.stars") {
                        openNewSceneComposer()
                    }
                    .buttonStyle(.borderedProminent)
                }

                let assets = snapshot?.assets ?? []
                if assets.isEmpty {
                    ContentUnavailableView {
                        Label("No Visual Entries Yet", systemImage: "photo.on.rectangle.angled")
                    } description: {
                        Text("Paint a scene, portrait, or place with explicit Gemini consent, or adjust your reveal threshold.")
                    } actions: {
                        Button("Create Scene") { openNewSceneComposer() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(.vertical, 32)
                } else {
                    ForEach(assets) { asset in
                        assetRowCard(asset)
                    }
                }
            }
            .padding(16)
        }
    }

    // MARK: - Tab 4: Cleared Art Export

    private var clearedArtExportTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Spoiler Boundary & Edition Controls")
                        .font(.headline)
                    Text("Current reading progress: \(readingBoundaryText). Export threshold: \(effectiveRevealText).")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Toggle("Apply Stricter Limit", isOn: $useStricterLimit)

                    if useStricterLimit {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Stricter Limit")
                                Spacer()
                                Text(WorldGalleryFormatter.thresholdLabel(stricterLimit))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $stricterLimit, in: 0...1, step: 0.01)
                        }
                    }

                    if snapshot?.isFinished == true {
                        Toggle("Finished-Book Edition (unlock full book up to stricter limit)", isOn: $includeFinishedEdition)
                    }
                }
                .padding(14)
                .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 8) {
                    Text("Cleared Export Preview")
                        .font(.headline)
                    let clearedCount = clearedAssetsForStudioAndComposer.count
                    let relCount = snapshot?.relationships.count ?? 0
                    let eventCount = snapshot?.events.count ?? 0
                    Label("\(clearedCount) cleared image(s), \(relCount) connection(s), \(eventCount) timeline event(s)", systemImage: "checkmark.shield")
                        .font(.subheadline)
                    Text("Self-contained index.html, manifest.json, and cleared images only. Zero ebook files, friend progress, or private notes are ever included.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        Button {
                            Task { await performExport() }
                        } label: {
                            if isExporting {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Export Cleared Collection", systemImage: "square.and.arrow.up.on.square")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isExporting)

                        Button("Open Trailer Studio", systemImage: "film") {
                            showingTrailerStudio = true
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.top, 4)

                    if let exportError {
                        Text(exportError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if let exportResult {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Exported \(exportResult.exportedAssetCount) cleared asset(s)", systemImage: "checkmark.circle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.green)
                            Text(exportResult.directoryURL.path)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                ShareLink(item: exportResult.archiveURL) {
                                    Label("Share gallery ZIP", systemImage: "square.and.arrow.up")
                                }
                                .buttonStyle(.bordered)
                                Button("Reveal in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([exportResult.indexHTMLURL])
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(12)
                        .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(14)
                .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
            }
            .padding(16)
        }
    }

    // MARK: - Entry Card & Actions

    private func assetRowCard(_ asset: WorldVisualAsset) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                WorldAssetThumbnail(url: library.worldAssetURL(for: asset))
                    .frame(width: 92, height: 92)
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(asset.title)
                            .font(.subheadline.weight(.semibold))
                        Text("v\(asset.generationVersion)")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.fill.secondary, in: .capsule)
                        Text(asset.kind.rawValue.capitalized)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.fill.quaternary, in: .capsule)
                        Spacer()
                        Text(asset.clearedForExport ? "Cleared" : "Private Only")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(asset.clearedForExport ? .teal : .secondary)
                    }

                    if let caption = asset.caption, !caption.isEmpty {
                        Text(caption)
                            .font(.subheadline)
                    }

                    Text("Ch. \(asset.chapterIndex + 1) · Threshold \(WorldGalleryFormatter.thresholdLabel(asset.spoilerThreshold)) · Edition \(asset.editionHash.prefix(8))")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("Locator: \(asset.sourceLocatorJSON) · File: \(asset.imagePath)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 8) {
                Button("Correct") {
                    draftCaption = asset.caption ?? ""
                    draftClearedForExport = asset.clearedForExport
                    correctingAsset = asset
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Regenerate") {
                    openComposer(
                        entryKey: asset.entryKey,
                        kind: asset.kind,
                        title: asset.title,
                        summary: asset.caption
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Stay in Text") {
                    Task {
                        try? await library.deleteWorldAsset(assetId: asset.id, archiveOnly: true)
                        await loadArchive(syncInitialLimit: false)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Remove", role: .destructive) {
                    Task {
                        try? await library.deleteWorldAsset(assetId: asset.id, archiveOnly: false)
                        await loadArchive(syncInitialLimit: false)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func correctAssetSheet(_ asset: WorldVisualAsset) -> some View {
        NavigationStack {
            Form {
                Section("Caption & Export Clearance") {
                    TextField("Approved caption", text: $draftCaption, axis: .vertical)
                        .lineLimit(2...5)
                    Toggle("Cleared for spoiler-safe export & trailer studio", isOn: $draftClearedForExport)
                }
                Section("Record Metadata") {
                    LabeledContent("Version", value: "v\(asset.generationVersion)")
                    LabeledContent("Threshold", value: WorldGalleryFormatter.thresholdLabel(asset.spoilerThreshold))
                    LabeledContent("Edition", value: asset.editionHash)
                    LabeledContent("Locator", value: asset.sourceLocatorJSON)
                    LabeledContent("Path", value: asset.imagePath)
                }
            }
            .navigationTitle("Correct \(asset.title)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { correctingAsset = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            try? await library.updateWorldAssetCaption(assetId: asset.id, caption: draftCaption)
                            try? await library.setWorldAssetCleared(assetId: asset.id, clearedForExport: draftClearedForExport)
                            correctingAsset = nil
                            await loadArchive(syncInitialLimit: false)
                        }
                    }
                }
            }
        }
        .frame(minWidth: 460, minHeight: 340)
    }

    // MARK: - Data Loading & Actions

    private func loadArchive(syncInitialLimit: Bool) async {
        archiveRevision &+= 1
        let revision = archiveRevision
        exportResult = nil
        exportError = nil
        cachedMapPlaces = []
        isLoading = snapshot == nil
        errorMessage = nil
        do {
            async let metaTask = library.metadata(of: bookId)
            async let locatorTask = library.readingLocator(of: bookId)
            async let fileTask = library.fileURL(of: bookId)
            async let snapTask = library.worldCollectionSnapshot(
                bookId: bookId,
                stricterLimit: activeStricterLimit,
                includeFinishedEdition: includeFinishedEdition
            )

            let meta = try await metaTask
            let locator = try await locatorTask
            let fileURL = try await fileTask
            let loadedSnapshot = try await snapTask
            guard revision == archiveRevision, !Task.isCancelled else { return }

            bookTitle = explicitTitle ?? meta?.title ?? loadedSnapshot.bookTitle
            currentLocatorJSON = locator ?? "{}"
            currentChapterIndex = WorldGalleryFormatter.chapterIndex(fromLocatorJSON: locator)
            editionHash = fileURL?.deletingPathExtension().lastPathComponent ?? bookId
            snapshot = loadedSnapshot
            if syncInitialLimit {
                stricterLimit = loadedSnapshot.isFinished ? 1.0 : loadedSnapshot.readingProgress
            }

            // Cached map labels have no per-place threshold. A stricter reveal can
            // only use the archive's threshold-filtered places and events.
            if loadedSnapshot.effectiveThreshold >= loadedSnapshot.readingProgress {
                let companion = Companion(bookId: bookId)
                let places = await companion.cachedMapSnapshot(upTo: currentChapterIndex)?.places ?? []
                guard revision == archiveRevision, !Task.isCancelled else { return }
                cachedMapPlaces = places
            }
        } catch {
            guard revision == archiveRevision else { return }
            snapshot = nil
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func openNewSceneComposer() {
        openComposer(
            entryKey: "scene-\(UUID().uuidString.prefix(8).lowercased())",
            kind: .scene,
            title: "\(bookTitle) — Chapter \(currentChapterIndex + 1)",
            summary: nil
        )
    }

    private func openComposer(entryKey: String, kind: WorldAssetKind, title: String, summary: String?) {
        let threshold = snapshot?.readingProgress ?? 0
        composerTarget = SceneComposerTarget(
            bookId: bookId,
            bookTitle: bookTitle,
            entryKey: entryKey,
            kind: kind,
            title: title,
            subjectSummary: summary,
            chapterIndex: currentChapterIndex,
            spoilerThreshold: threshold,
            editionHash: editionHash.isEmpty ? bookId : editionHash,
            sourceLocatorJSON: currentLocatorJSON,
            initialCaption: summary,
            defaultAspect: kind == .portrait ? "1:1" : "4:3"
        )
    }

    private func performExport() async {
        let revision = archiveRevision
        exportResult = nil
        isExporting = true
        exportError = nil
        defer { isExporting = false }

        do {
            let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let safeBook = SceneComposerService.entryKey(for: bookId)
            let stamp = UUID().uuidString
            let dest = base.appending(path: "QuireWorldExports/\(safeBook)-\(stamp)", directoryHint: .isDirectory)

            let result = try await library.exportClearedWorldCollection(
                bookId: bookId,
                toDirectory: dest,
                stricterLimit: activeStricterLimit,
                includeFinishedEdition: (snapshot?.isFinished == true) && includeFinishedEdition
            )
            guard revision == archiveRevision, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: dest)
                return
            }
            exportResult = result
        } catch {
            guard revision == archiveRevision else { return }
            exportError = error.localizedDescription
        }
    }
}
