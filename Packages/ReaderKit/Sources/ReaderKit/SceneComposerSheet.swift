// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import ImageIO
import LibraryCore
import SwiftUI
import AppKit

public enum SceneArtStyle: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case storybookGouache = "Storybook Gouache"
    case cinemaStill = "Cinema Still"
    case inkAndWash = "Ink & Wash"
    case cleanArchitectural = "Clean Architectural"

    public var id: String { rawValue }

    public var subtitle: String {
        switch self {
        case .storybookGouache: "Warm painted pigments, textured paper, soft atmospheric light"
        case .cinemaStill: "35mm anamorphic film frame, natural lighting, shallow depth of field"
        case .inkAndWash: "Expressive sepia fountain-pen linework with translucent watercolour washes"
        case .cleanArchitectural: "Crisp drafting lines, balanced perspective, clear environmental detail"
        }
    }

    public var promptDirective: String {
        switch self {
        case .storybookGouache:
            "Style: storybook gouache illustration on textured cotton paper, rich matte pigments, warm atmospheric light, subtle brushwork."
        case .cinemaStill:
            "Style: live-action cinema still shot on 35mm film, natural practical lighting, shallow depth of field, muted filmic color, subtle grain."
        case .inkAndWash:
            "Style: hand-drawn sepia ink and translucent watercolour wash illustration, delicate linework, layered tonal washes on cream paper."
        case .cleanArchitectural:
            "Style: clean architectural environmental illustration, crisp ink drafting, measured perspective, clear spatial storytelling, calm daylight."
        }
    }
}

public enum SceneComposerValidationError: Error, Equatable, Sendable, LocalizedError {
    case missingConsent
    case missingAPIKey
    case emptyPrompt
    case unavailableReference
    case emptyTitle

    public var errorDescription: String? {
        switch self {
        case .missingConsent:
            "Explicit consent is required before sending any prompt to Google Gemini."
        case .missingAPIKey:
            "Add your Google AI Studio Gemini API key or choose Stay in Text."
        case .unavailableReference:
            "Select an available image or choose None before generating."
        case .emptyPrompt:
            "Enter a brief visual synopsis before generating."
        case .emptyTitle:
            "Enter a title for this scene."
        }
    }
}

public struct SceneComposerRequest: Sendable, Equatable {
    public static let providerName = Gemini.providerName

    public var bookId: String
    public var entryKey: String
    public var kind: WorldAssetKind
    public var title: String
    public var outgoingPrompt: String
    public var style: SceneArtStyle
    public var aspectRatio: String
    public var referenceAssetId: String?
    public var referenceImageData: Data?
    public var spoilerThreshold: Double
    public var chapterIndex: Int
    public var editionHash: String
    public var sourceLocatorJSON: String
    public var caption: String?
    public var clearedForExport: Bool
    public var hasExplicitConsent: Bool

    public var providerDisplayName: String { Self.providerName }

    public init(
        bookId: String,
        entryKey: String,
        kind: WorldAssetKind = .scene,
        title: String,
        outgoingPrompt: String,
        style: SceneArtStyle = .storybookGouache,
        aspectRatio: String = "4:3",
        referenceAssetId: String? = nil,
        referenceImageData: Data? = nil,
        spoilerThreshold: Double,
        chapterIndex: Int,
        editionHash: String,
        sourceLocatorJSON: String = "{}",
        caption: String? = nil,
        clearedForExport: Bool = false,
        hasExplicitConsent: Bool = false
    ) {
        self.bookId = bookId
        self.entryKey = entryKey
        self.kind = kind
        self.title = title
        self.outgoingPrompt = outgoingPrompt
        self.style = style
        self.aspectRatio = aspectRatio
        self.referenceAssetId = referenceAssetId
        self.referenceImageData = referenceImageData
        self.spoilerThreshold = spoilerThreshold
        self.chapterIndex = max(0, chapterIndex)
        self.editionHash = editionHash
        self.sourceLocatorJSON = sourceLocatorJSON
        self.caption = caption
        self.clearedForExport = clearedForExport
        self.hasExplicitConsent = hasExplicitConsent
    }

    /// Builds a default editable synopsis without copying raw book passages or quoted dialogue.
    public static func defaultSynopsis(
        title: String,
        kind: WorldAssetKind,
        subjectSummary: String? = nil,
        chapterNumber: Int? = nil
    ) -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = cleanTitle.isEmpty ? "the current setting" : cleanTitle
        let sanitizedNote = sanitizeSummaryCue(subjectSummary)
        let chapterCue = chapterNumber.map { " as seen by Chapter \($0)" } ?? ""

        switch kind {
        case .portrait:
            if let sanitizedNote {
                return "Character study of \(subject)\(chapterCue): \(sanitizedNote) Focus on expression, period attire, and natural window light."
            }
            return "Character study of \(subject)\(chapterCue), capturing natural expression, period clothing, and calm environmental light."
        case .place, .map:
            if let sanitizedNote {
                return "Establishing view of \(subject)\(chapterCue): \(sanitizedNote) Emphasize geography, architecture, and weather."
            }
            return "Establishing atmospheric view of \(subject)\(chapterCue), showing architecture, surrounding terrain, and natural light."
        case .scene:
            if let sanitizedNote {
                return "Atmospheric scene centered on \(subject)\(chapterCue): \(sanitizedNote) Emphasize mood, lighting, and setting details."
            }
            return "Atmospheric scene centered on \(subject)\(chapterCue), focusing on light, composition, and environmental mood."
        }
    }

    /// Strips quoted passages or long excerpts so default synopses stay brief and free of raw book text.
    static func sanitizeSummaryCue(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        // Strip straight or curly quoted book dialogue/excerpts.
        for pattern in [#"“[^”]*”"#, #""[^"]*""#, #"<[^>]+>"#] {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        cleaned = cleaned.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let limited = cleaned.count > 160 ? String(cleaned.prefix(157)) + "..." : cleaned
        return limited.hasSuffix(".") ? limited : "\(limited)."
    }

    @discardableResult
    public func validated(apiKey: String?) throws -> String {
        guard hasExplicitConsent else {
            throw SceneComposerValidationError.missingConsent
        }
        guard let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedKey.isEmpty else {
            throw SceneComposerValidationError.missingAPIKey
        }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SceneComposerValidationError.emptyTitle
        }
        guard !outgoingPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SceneComposerValidationError.emptyPrompt
        }
        if referenceAssetId != nil && referenceImageData?.isEmpty != false {
            throw SceneComposerValidationError.unavailableReference
        }
        return trimmedKey
    }

    public func composedPrompt() -> String {
        Self.compose(outgoingPrompt, style: style)
    }

    static func compose(_ outgoingPrompt: String, style: SceneArtStyle) -> String {
        let base = outgoingPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        \(base)

        \(style.promptDirective)
        No text, letters, captions, frames, signatures, or watermarks.
        """
    }
}

public enum SceneComposerService {
    public typealias ImageGenerator = @Sendable (
        _ prompt: String,
        _ aspect: String,
        _ referenceImageData: Data?,
        _ apiKey: String
    ) async throws -> (data: Data, ext: String)

    @concurrent public static func generateAndSave(
        request: SceneComposerRequest,
        apiKey: String?,
        library: Library,
        generator: ImageGenerator? = nil
    ) async throws -> WorldVisualAsset {
        let key = try request.validated(apiKey: apiKey)
        try Task.checkCancellation()

        let runGenerator: ImageGenerator = generator ?? { prompt, aspect, input, key in
            try await Gemini.image(prompt, aspect: aspect, input: input, key: key)
        }
        let generated = try await runGenerator(
            request.composedPrompt(),
            request.aspectRatio,
            request.referenceImageData,
            key
        )
        try Task.checkCancellation()

        let normalizedEntryKey = Self.entryKey(for: request.entryKey.isEmpty ? request.title : request.entryKey)
        let approvedCaption = request.caption?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty

        return try await library.saveWorldAsset(
            bookId: request.bookId,
            editionHash: request.editionHash.isEmpty ? request.bookId : request.editionHash,
            entryKey: normalizedEntryKey,
            kind: request.kind,
            title: request.title.trimmingCharacters(in: .whitespacesAndNewlines),
            sourceLocatorJSON: request.sourceLocatorJSON.isEmpty ? "{}" : request.sourceLocatorJSON,
            spoilerThreshold: request.spoilerThreshold,
            chapterIndex: request.chapterIndex,
            imageData: generated.data,
            fileExtension: generated.ext,
            caption: approvedCaption,
            clearedForExport: request.clearedForExport
        )
    }

    static func entryKey(for raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mapped = lowered.map { ch -> Character in
            ch.isLetter || ch.isNumber ? ch : "-"
        }
        let collapsed = String(mapped)
            .replacingOccurrences(of: #"-+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "scene-\(UUID().uuidString.prefix(8).lowercased())" : String(collapsed.prefix(64))
    }
}

public struct SceneComposerTarget: Identifiable, Sendable, Hashable {
    public let id: String
    public var bookId: String
    public var bookTitle: String
    public var entryKey: String
    public var kind: WorldAssetKind
    public var title: String
    public var subjectSummary: String?
    public var chapterIndex: Int
    public var spoilerThreshold: Double
    public var editionHash: String
    public var sourceLocatorJSON: String
    public var initialCaption: String?
    public var defaultAspect: String

    public init(
        id: String = UUID().uuidString,
        bookId: String,
        bookTitle: String,
        entryKey: String,
        kind: WorldAssetKind = .scene,
        title: String,
        subjectSummary: String? = nil,
        chapterIndex: Int = 0,
        spoilerThreshold: Double = 0,
        editionHash: String = "",
        sourceLocatorJSON: String = "{}",
        initialCaption: String? = nil,
        defaultAspect: String = "4:3"
    ) {
        self.id = id
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.entryKey = entryKey
        self.kind = kind
        self.title = title
        self.subjectSummary = subjectSummary
        self.chapterIndex = max(0, chapterIndex)
        self.spoilerThreshold = min(max(spoilerThreshold, 0), 1)
        self.editionHash = editionHash
        self.sourceLocatorJSON = sourceLocatorJSON
        self.initialCaption = initialCaption
        self.defaultAspect = defaultAspect
    }
}

public struct SceneComposerSheet: View {
    private enum FailureAlert {
        case missingKey
        case declinedConsent
        case offline(String)
        case unsupportedLanguage(String)
        case refusalOrQuota(String, isQuota: Bool)
        case other(String)
    }

    let library: Library
    let target: SceneComposerTarget
    let clearedAssets: [WorldVisualAsset]
    let onSaved: @MainActor (WorldVisualAsset) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var kind: WorldAssetKind
    @State private var outgoingPrompt: String
    @State private var style: SceneArtStyle = .storybookGouache
    @State private var aspectRatio: String
    @State private var selectedReferenceAssetId: String?
    @State private var caption: String
    @State private var clearedForExport = false
    @State private var hasExplicitConsent = false

    @State private var isGenerating = false
    @State private var generationTask: Task<Void, Never>?
    @State private var failure: FailureAlert?
    @State private var showingKeySheet = false

    public init(
        library: Library,
        target: SceneComposerTarget,
        clearedAssets: [WorldVisualAsset] = [],
        onSaved: @escaping @MainActor (WorldVisualAsset) -> Void = { _ in }
    ) {
        self.library = library
        self.target = target
        self.clearedAssets = clearedAssets
        self.onSaved = onSaved

        _title = State(initialValue: target.title)
        _kind = State(initialValue: target.kind)
        _outgoingPrompt = State(initialValue: SceneComposerRequest.defaultSynopsis(
            title: target.title,
            kind: target.kind,
            subjectSummary: target.subjectSummary,
            chapterNumber: target.chapterIndex + 1
        ))
        _aspectRatio = State(initialValue: target.defaultAspect)
        _caption = State(initialValue: target.initialCaption ?? "")
    }

    private var boundaryBadgeText: String {
        let pct = Int((min(max(target.spoilerThreshold, 0), 1) * 100).rounded())
        return "As of Chapter \(target.chapterIndex + 1) · \(pct)%"
    }

    private var selectedReferenceAsset: WorldVisualAsset? {
        guard let selectedReferenceAssetId else { return nil }
        return clearedAssets.first { $0.id == selectedReferenceAssetId }
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    providerAndBoundarySection
                    promptEditorSection
                    styleAndAspectSection
                    referencePickerSection
                    captionAndSharingSection
                    chargesAndConsentSection
                    if let failure {
                        failureCard(failure)
                    }
                }
                .padding(20)
                .disabled(isGenerating)
            }
            .navigationTitle("Create a Scene")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Stay in Text") {
                        declineAndStayInText()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isGenerating {
                        Button("Cancel", role: .destructive) {
                            cancelGeneration()
                        }
                    } else {
                        Button("Generate") {
                            startGeneration()
                        }
                        .disabled(!hasExplicitConsent || outgoingPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                bottomActionBar
            }
        }
        .frame(minWidth: 560, minHeight: 640)
        .onChange(of: outgoingPrompt) { hasExplicitConsent = false }
        .onChange(of: style) { hasExplicitConsent = false }
        .onChange(of: aspectRatio) { hasExplicitConsent = false }
        .onChange(of: selectedReferenceAssetId) { hasExplicitConsent = false }
        .sheet(isPresented: $showingKeySheet) {
            GeminiKeySheet()
        }
        .onDisappear {
            generationTask?.cancel()
            generationTask = nil
        }
    }

    private var providerAndBoundarySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(SceneComposerRequest.providerName, systemImage: "sparkles.rectangle.stack")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(boundaryBadgeText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.fill.secondary, in: .capsule)
            }

            if Gemini.key == nil {
                HStack(spacing: 10) {
                    Image(systemName: "key.slash")
                        .foregroundStyle(.orange)
                    Text("No Gemini API key saved on this device.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Key") { showingKeySheet = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(10)
                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var promptEditorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Scene Details")
                .font(.headline)

            TextField("Scene title", text: $title)
                .textFieldStyle(.roundedBorder)

            Picker("Entry Type", selection: $kind) {
                Text("Scene").tag(WorldAssetKind.scene)
                Text("Portrait").tag(WorldAssetKind.portrait)
                Text("Place").tag(WorldAssetKind.place)
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Outgoing Prompt (editable synopsis)")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button("Reset Synopsis") {
                        outgoingPrompt = SceneComposerRequest.defaultSynopsis(
                            title: title,
                            kind: kind,
                            subjectSummary: target.subjectSummary,
                            chapterNumber: target.chapterIndex + 1
                        )
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }

                TextEditor(text: $outgoingPrompt)
                    .font(.body)
                    .frame(minHeight: 110)
                    .padding(8)
                    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary, lineWidth: 1))

                Text("Defaults to a brief synopsis written on this device — zero raw book passages leave your library.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var styleAndAspectSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Art Direction")
                .font(.headline)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(SceneArtStyle.allCases) { item in
                    Button {
                        style = item
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.rawValue)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(item.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            style == item ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(style == item ? Color.accentColor : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Picker("Aspect Ratio", selection: $aspectRatio) {
                Text("4:3 Landscape").tag("4:3")
                Text("1:1 Square").tag("1:1")
                Text("9:16 Vertical").tag("9:16")
            }
            .pickerStyle(.segmented)
        }
    }

    private var referencePickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Optional Reference Image (cleared stills)")
                .font(.headline)

            if clearedAssets.isEmpty {
                Text("No cleared stills yet at this reading position.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        Button {
                            selectedReferenceAssetId = nil
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: "slash.circle")
                                    .font(.title3)
                                    .frame(width: 68, height: 68)
                                    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 8))
                                Text("None")
                                    .font(.caption2)
                            }
                            .padding(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(selectedReferenceAssetId == nil ? Color.accentColor : Color.clear, lineWidth: 1.5)
                            )
                        }
                        .buttonStyle(.plain)

                        ForEach(clearedAssets) { asset in
                            Button {
                                selectedReferenceAssetId = asset.id
                            } label: {
                                VStack(spacing: 6) {
                                    WorldAssetThumbnail(url: library.worldAssetURL(for: asset))
                                        .frame(width: 68, height: 68)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    Text(asset.title)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .frame(width: 68)
                                }
                                .padding(6)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(selectedReferenceAssetId == asset.id ? Color.accentColor : Color.clear, lineWidth: 1.5)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private var captionAndSharingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Archive & Caption")
                .font(.headline)
            TextField("Approved caption (optional)", text: $caption)
                .textFieldStyle(.roundedBorder)
            Toggle("Cleared for spoiler-safe export & trailer studio", isOn: $clearedForExport)
                .font(.subheadline)
        }
    }

    private var chargesAndConsentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Charges & Privacy Notice", systemImage: "lock.shield")
                .font(.subheadline.weight(.semibold))
            Text(Gemini.chargesAndPrivacyNotice)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("Prompt sent to Gemini")
                .font(.subheadline.weight(.semibold))
            Text(SceneComposerRequest.compose(outgoingPrompt, style: style))
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: $hasExplicitConsent) {
                Text("I consent to send this edited prompt\(selectedReferenceAsset != nil ? " and selected reference image" : "") to \(SceneComposerRequest.providerName) on my API key.")
                    .font(.subheadline)
            }
        }
        .padding(14)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func failureCard(_ alert: FailureAlert) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch alert {
            case .missingKey:
                Label("Gemini API Key Required", systemImage: "key.fill")
                    .font(.subheadline.weight(.semibold))
                Text("Add your Google AI Studio API key to generate this scene, or stay in text without calling any external service.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Open Gemini Key Settings") { showingKeySheet = true }
                        .buttonStyle(.borderedProminent)
                    Button("Stay in Text") { declineAndStayInText() }
                        .buttonStyle(.bordered)
                }

            case .declinedConsent:
                Label("Generation Not Sent", systemImage: "hand.raised")
                    .font(.subheadline.weight(.semibold))
                Text("Consent was not granted. No request left this device.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Stay in Text") { declineAndStayInText() }
                    .buttonStyle(.bordered)

            case .offline(let msg):
                Label("Offline or Unreachable", systemImage: "wifi.slash")
                    .font(.subheadline.weight(.semibold))
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Retry") { startGeneration() }.buttonStyle(.borderedProminent)
                    Button("Stay in Text") { declineAndStayInText() }.buttonStyle(.bordered)
                }

            case .unsupportedLanguage(let msg):
                Label("Unsupported Language Notice", systemImage: "character.bubble")
                    .font(.subheadline.weight(.semibold))
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Edit Prompt") { failure = nil }.buttonStyle(.borderedProminent)
                    Button("Stay in Text") { declineAndStayInText() }.buttonStyle(.bordered)
                }

            case .refusalOrQuota(let msg, let isQuota):
                Label(isQuota ? "Quota / Billing Limit" : "Provider Declined Prompt", systemImage: "exclamationmark.triangle")
                    .font(.subheadline.weight(.semibold))
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Edit & Retry") { failure = nil }.buttonStyle(.borderedProminent)
                    if isQuota {
                        Button("Update Key") { showingKeySheet = true }.buttonStyle(.bordered)
                    }
                    Button("Stay in Text") { declineAndStayInText() }.buttonStyle(.bordered)
                }

            case .other(let msg):
                Label("Couldn’t Create Scene", systemImage: "exclamationmark.circle")
                    .font(.subheadline.weight(.semibold))
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Retry") { startGeneration() }.buttonStyle(.borderedProminent)
                    Button("Stay in Text") { declineAndStayInText() }.buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.red.opacity(0.25), lineWidth: 1))
    }

    private var bottomActionBar: some View {
        HStack(spacing: 12) {
            if isGenerating {
                ProgressView().controlSize(.small)
                Text("Generating with \(SceneComposerRequest.providerName)…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .destructive) {
                    cancelGeneration()
                }
                .buttonStyle(.bordered)
            } else {
                Button("Decline & Stay in Text") {
                    declineAndStayInText()
                }
                .buttonStyle(.bordered)

                Spacer()

                if Gemini.key == nil {
                    Button("Add Gemini Key") {
                        showingKeySheet = true
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Send to Gemini") {
                        startGeneration()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasExplicitConsent || outgoingPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func declineAndStayInText() {
        generationTask?.cancel()
        generationTask = nil
        isGenerating = false
        hasExplicitConsent = false
        dismiss()
    }

    private func cancelGeneration() {
        generationTask?.cancel()
        generationTask = nil
        isGenerating = false
    }

    private func startGeneration() {
        failure = nil
        guard !isGenerating else { return }
        guard hasExplicitConsent else {
            failure = .declinedConsent
            return
        }
        guard let apiKey = Gemini.key, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            failure = .missingKey
            return
        }

        let referenceData = selectedReferenceAsset.flatMap {
            try? Data(contentsOf: library.worldAssetURL(for: $0))
        }
        let request = SceneComposerRequest(
            bookId: target.bookId,
            entryKey: target.entryKey,
            kind: kind,
            title: title,
            outgoingPrompt: outgoingPrompt,
            style: style,
            aspectRatio: aspectRatio,
            referenceAssetId: selectedReferenceAssetId,
            referenceImageData: referenceData,
            spoilerThreshold: target.spoilerThreshold,
            chapterIndex: target.chapterIndex,
            editionHash: target.editionHash,
            sourceLocatorJSON: target.sourceLocatorJSON,
            caption: caption.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            clearedForExport: clearedForExport,
            hasExplicitConsent: hasExplicitConsent
        )

        hasExplicitConsent = false
        isGenerating = true
        generationTask = Task {
            do {
                let saved = try await SceneComposerService.generateAndSave(
                    request: request,
                    apiKey: apiKey,
                    library: library
                )
                guard !Task.isCancelled else { return }
                isGenerating = false
                onSaved(saved)
                dismiss()
            } catch is CancellationError {
                guard !Task.isCancelled else { return }
                isGenerating = false
            } catch let validation as SceneComposerValidationError {
                guard !Task.isCancelled else { return }
                isGenerating = false
                switch validation {
                case .missingConsent: failure = .declinedConsent
                case .missingAPIKey: failure = .missingKey
                case .emptyPrompt, .emptyTitle, .unavailableReference: failure = .other(validation.localizedDescription)
                }
            } catch let gemini as Gemini.Failure {
                guard !Task.isCancelled else { return }
                isGenerating = false
                switch gemini.kind {
                case .missingKey: failure = .missingKey
                case .declinedConsent: failure = .declinedConsent
                case .offline: failure = .offline(gemini.message)
                case .unsupportedLanguage: failure = .unsupportedLanguage(gemini.message)
                case .refusal: failure = .refusalOrQuota(gemini.message, isQuota: false)
                case .quotaExceeded: failure = .refusalOrQuota(gemini.message, isQuota: true)
                case .cancelled: break
                case .other: failure = .other(gemini.message)
                }
            } catch {
                guard !Task.isCancelled else { return }
                isGenerating = false
                failure = .other(error.localizedDescription)
            }
        }
    }
}

struct WorldAssetThumbnail: View {
    let url: URL
    @State private var loaded: (url: URL, image: CGImage)?

    var body: some View {
        Group {
            if let loaded, loaded.url == url {
                Image(decorative: loaded.image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(.fill.secondary)
                    .overlay { Image(systemName: "photo").foregroundStyle(.secondary) }
            }
        }
        .task(id: url) {
            guard let image = await Self.thumbnail(url), !Task.isCancelled else { return }
            loaded = (url, image)
        }
    }

    @concurrent private static func thumbnail(_ url: URL) async -> CGImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 768,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
