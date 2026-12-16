// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import NaturalLanguage
import SwiftUI
#if canImport(Translation)
@preconcurrency import Translation
#endif

/// A single paragraph/sentence anchor paired with its optional on-device translation.
public struct ParallelSegment: Identifiable, Equatable, Sendable {
    public let id: Int
    public let index: Int
    public let originalText: String
    public var translatedText: String?
    public var isRevealed: Bool

    public init(
        id: Int? = nil,
        index: Int,
        originalText: String,
        translatedText: String? = nil,
        isRevealed: Bool = false
    ) {
        self.id = id ?? index
        self.index = index
        self.originalText = originalText
        self.translatedText = translatedText
        self.isRevealed = isRevealed
    }
}

public enum ParallelAvailabilityState: Equatable, Sendable {
    case installed
    case downloadRequired
    case unsupported
    case sameLanguage
}

public enum ParallelTranslationStatus: Equatable, Sendable {
    case idle
    case translating(completed: Int, total: Int)
    case ready
    case unavailable(reason: String)
}

public struct ParallelLanguageOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String

    public var language: Locale.Language {
        Locale.Language(identifier: id)
    }

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Manages reversible full-chapter parallel reading without mutating the reader's held `readingState` locator.
@MainActor @Observable
public final class ParallelReadingModel {
    public static let availableLanguages: [ParallelLanguageOption] = [
        .init(id: "en", name: "English"),
        .init(id: "es", name: "Spanish"),
        .init(id: "fr", name: "French"),
        .init(id: "de", name: "German"),
        .init(id: "it", name: "Italian"),
        .init(id: "pt", name: "Portuguese"),
        .init(id: "ja", name: "Japanese"),
        .init(id: "ko", name: "Korean"),
        .init(id: "zh-Hans", name: "Chinese (Simplified)"),
        .init(id: "ar", name: "Arabic"),
        .init(id: "he", name: "Hebrew"),
        .init(id: "hi", name: "Hindi"),
        .init(id: "ru", name: "Russian"),
    ]

    let heldLocator: Locator
    public let chapterIndex: Int
    public let chapterTitle: String?
    public let sourceLanguage: Locale.Language
    public private(set) var segments: [ParallelSegment]
    public var targetLanguage: Locale.Language
    public private(set) var status: ParallelTranslationStatus = .idle
    public private(set) var availability: ParallelAvailabilityState = .installed
    public var revealAllCompact: Bool = false

    @ObservationIgnored private let availabilityChecker: @Sendable (Locale.Language, Locale.Language) async -> ParallelAvailabilityState
    @ObservationIgnored private let customTranslator: (@Sendable ([String], Locale.Language, Locale.Language) async throws -> [String])?
    @ObservationIgnored private(set) var translationGeneration: UInt64 = 0

    init(
        heldLocator: Locator,
        chapterIndex: Int,
        chapterTitle: String?,
        chapterText: String,
        sourceLanguageCode: String?,
        targetLanguage: Locale.Language? = nil,
        availabilityChecker: (@Sendable (Locale.Language, Locale.Language) async -> ParallelAvailabilityState)? = nil,
        customTranslator: (@Sendable ([String], Locale.Language, Locale.Language) async throws -> [String])? = nil
    ) {
        self.heldLocator = heldLocator
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        let resolvedSource = Self.resolveSourceLanguage(code: sourceLanguageCode, sampleText: chapterText)
        self.sourceLanguage = resolvedSource
        self.segments = Self.segmentChapterText(chapterText)
        self.targetLanguage = targetLanguage ?? Self.defaultTargetLanguage(excluding: resolvedSource)
        self.availabilityChecker = availabilityChecker ?? Self.systemAvailabilityChecker
        self.customTranslator = customTranslator
    }

    public var sourceLayoutDirection: LayoutDirection {
        Self.layoutDirection(for: sourceLanguage)
    }

    public var targetLayoutDirection: LayoutDirection {
        Self.layoutDirection(for: targetLanguage)
    }

    public var targetLanguageIdentifier: String {
        targetLanguage.maximalIdentifier
    }

    public static func layoutDirection(for language: Locale.Language) -> LayoutDirection {
        language.characterDirection == .rightToLeft ? .rightToLeft : .leftToRight
    }

    public static func displayName(for language: Locale.Language) -> String {
        let id = language.minimalIdentifier
        return Locale.current.localizedString(forIdentifier: id)
            ?? availableLanguages.first(where: { $0.language.languageCode == language.languageCode })?.name
            ?? id
    }

    public static func resolveSourceLanguage(code: String?, sampleText: String) -> Locale.Language {
        if let code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Locale.Language(identifier: code)
        }
        let sample = String(sampleText.prefix(1200))
        if !sample.isEmpty {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(sample)
            if let dominant = recognizer.dominantLanguage, dominant != .undetermined {
                return Locale.Language(identifier: dominant.rawValue)
            }
        }
        return Locale.Language(identifier: "en")
    }

    public static func defaultTargetLanguage(excluding source: Locale.Language) -> Locale.Language {
        if source.languageCode?.identifier != "es" {
            return Locale.Language(identifier: "es")
        }
        return Locale.Language(identifier: "en")
    }

    public static func segmentChapterText(_ text: String, maxParagraphCharacters: Int = 700) -> [ParallelSegment] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawBlocks = normalized
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var chunks: [String] = []
        for block in rawBlocks {
            if block.count <= maxParagraphCharacters {
                chunks.append(block)
            } else {
                let tokenizer = NLTokenizer(unit: .sentence)
                tokenizer.string = block
                var current = ""
                tokenizer.enumerateTokens(in: block.startIndex..<block.endIndex) { range, _ in
                    let sentence = String(block[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !sentence.isEmpty else { return true }
                    if !current.isEmpty, current.count + 1 + sentence.count > maxParagraphCharacters {
                        chunks.append(current)
                        current = sentence
                    } else {
                        current = current.isEmpty ? sentence : "\(current) \(sentence)"
                    }
                    return true
                }
                if !current.isEmpty { chunks.append(current) }
            }
        }

        return chunks.enumerated().map { index, chunk in
            ParallelSegment(id: index, index: index, originalText: chunk, translatedText: nil, isRevealed: false)
        }
    }

    public func toggleReveal(at index: Int) {
        guard segments.indices.contains(index) else { return }
        segments[index].isRevealed.toggle()
    }

    public func setRevealAllCompact(_ revealed: Bool) {
        revealAllCompact = revealed
        for idx in segments.indices {
            segments[idx].isRevealed = revealed
        }
    }

    public func selectTargetLanguage(_ language: Locale.Language) async {
        targetLanguage = language
        await prepareTranslationState()
    }

    /// Evaluates on-device translation availability without issuing any network requests.
    /// When `customTranslator` is provided (e.g. unit tests) and the pair is `.installed`, translates immediately.
    @discardableResult
    public func prepareTranslationState() async -> ParallelAvailabilityState {
        translationGeneration &+= 1
        let gen = translationGeneration
        status = .idle

        for idx in segments.indices {
            segments[idx].translatedText = nil
        }

        let state = await availabilityChecker(sourceLanguage, targetLanguage)
        guard gen == translationGeneration else { return state }
        availability = state

        let sourceName = Self.displayName(for: sourceLanguage)
        let targetName = Self.displayName(for: targetLanguage)

        switch state {
        case .sameLanguage:
            status = .unavailable(reason: "This chapter is already in \(targetName). Choose a different target language.")
        case .unsupported:
            status = .unavailable(reason: "On-device translation from \(sourceName) to \(targetName) isn’t supported on this device.")
        case .downloadRequired:
            status = .unavailable(
                reason: "Download the \(targetName) language pack to translate offline. The chapter stays on this device."
            )
        case .installed:
            guard !segments.isEmpty else {
                status = .ready
                return state
            }
            if let customTranslator {
                await translate(using: customTranslator, generation: gen)
            } else {
                status = .idle
            }
        }
        return state
    }

    func updateProgress(completed: Int, total: Int, generation: UInt64? = nil) {
        if let generation, generation != translationGeneration { return }
        status = .translating(completed: completed, total: total)
    }

    func applyTranslation(_ translatedText: String, at index: Int, generation: UInt64? = nil) {
        if let generation, generation != translationGeneration { return }
        guard segments.indices.contains(index) else { return }
        segments[index].translatedText = translatedText
    }

    func finishTranslation(generation: UInt64? = nil) {
        if let generation, generation != translationGeneration { return }
        status = .ready
    }

    func applyTranslations(_ translated: [String], generation: UInt64? = nil) {
        if let generation, generation != translationGeneration { return }
        for idx in segments.indices where idx < translated.count {
            segments[idx].translatedText = translated[idx]
        }
        status = .ready
    }

    func failTranslation(message: String, generation: UInt64? = nil) {
        if let generation, generation != translationGeneration { return }
        status = .unavailable(reason: message)
    }

    private func translate(
        using runner: @Sendable ([String], Locale.Language, Locale.Language) async throws -> [String],
        generation: UInt64
    ) async {
        let originals = segments.map(\.originalText)
        status = .translating(completed: 0, total: originals.count)
        do {
            let results = try await runner(originals, sourceLanguage, targetLanguage)
            guard generation == translationGeneration, !Task.isCancelled else { return }
            applyTranslations(results, generation: generation)
        } catch {
            guard generation == translationGeneration, !Task.isCancelled else { return }
            status = .unavailable(reason: Self.offlineFallbackMessage(for: error, targetName: Self.displayName(for: targetLanguage)))
        }
    }

    static func offlineFallbackMessage(for error: Error, targetName: String) -> String {
        "On-device translation to \(targetName) is unavailable offline right now (\(error.localizedDescription))."
    }

    private static let systemAvailabilityChecker: @Sendable (Locale.Language, Locale.Language) async -> ParallelAvailabilityState = { source, target in
        if source.languageCode != nil && source.languageCode == target.languageCode {
            return .sameLanguage
        }
        #if canImport(Translation)
        let status = await LanguageAvailability().status(from: source, to: target)
        switch status {
        case .installed:
            return .installed
        case .supported:
            return .downloadRequired
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
        #else
        return .unsupported
        #endif
    }
}

/// Reversible full-chapter Parallel Reading sheet/cover. Never modifies `readingState`.
struct ParallelReadingView: View {
    @Bindable var readerModel: EPUBReaderModel
    let initialText: String
    let palette: ReaderSettings.Palette
    let onClose: () -> Void

    @State private var model: ParallelReadingModel
    @State private var selectedLanguageID: String
    #if canImport(Translation)
    @State private var translationConfig: TranslationSession.Configuration?
    #endif
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    init(readerModel: EPUBReaderModel, chapterText: String, palette: ReaderSettings.Palette, onClose: @escaping () -> Void) {
        self.readerModel = readerModel
        self.initialText = chapterText
        self.palette = palette
        self.onClose = onClose
        let initialModel = ParallelReadingModel(
            heldLocator: readerModel.locator,
            chapterIndex: readerModel.spineIndex,
            chapterTitle: readerModel.chapterTitle,
            chapterText: chapterText,
            sourceLanguageCode: readerModel.bookLanguage
        )
        self._model = State(initialValue: initialModel)
        self._selectedLanguageID = State(initialValue: initialModel.targetLanguage.languageCode?.identifier ?? "es")
    }

    private var isWideLayout: Bool {
        return true
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                headerControls
                Divider()
                contentBody
            }
            .background(palette.color)
            .foregroundStyle(Color(hex: palette.foreground))
            .navigationTitle(model.chapterTitle ?? "Parallel Reading")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onClose)
                }
                if !isWideLayout && !model.segments.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button(model.revealAllCompact ? "Hide All" : "Reveal All") {
                            model.setRevealAllCompact(!model.revealAllCompact)
                        }
                    }
                }
            }
        }
        .frame(minWidth: 720, minHeight: 540)
        .task(id: selectedLanguageID) {
            #if canImport(Translation)
            translationConfig = nil
            #endif
            await model.selectTargetLanguage(Locale.Language(identifier: selectedLanguageID))
            guard !Task.isCancelled else { return }
            triggerSessionIfInstalled()
        }
        #if canImport(Translation)
        .translationTask(translationConfig) { session in
            await runOnDeviceTranslation(session: session)
        }
        #endif
    }

    private var headerControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("From \(ParallelReadingModel.displayName(for: model.sourceLanguage))")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Picker("Target Language", selection: $selectedLanguageID) {
                    ForEach(ParallelReadingModel.availableLanguages) { option in
                        Text(option.name).tag(option.id)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityLabel("Target translation language")

                Spacer()

                Text("Place held · Ch. \(model.chapterIndex + 1)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if case .translating(let completed, let total) = model.status {
                HStack(spacing: 8) {
                    ProgressView(value: Double(completed), total: Double(max(1, total)))
                    Text("Translating on-device \(completed)/\(total)…")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            } else if case .unavailable(let reason) = model.status {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #if canImport(Translation)
                    if model.availability == .downloadRequired {
                        Button("Download language") {
                            translationConfig = TranslationSession.Configuration(
                                source: model.sourceLanguage, target: model.targetLanguage
                            )
                        }
                        .buttonStyle(.bordered)
                    }
                    #endif
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder private var contentBody: some View {
        if model.segments.isEmpty {
            ContentUnavailableView(
                "No Chapter Text",
                systemImage: "doc.text",
                description: Text("This chapter doesn’t contain extractable text for parallel reading.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(model.segments) { segment in
                        if isWideLayout {
                            wideRow(for: segment)
                        } else {
                            compactRow(for: segment)
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    private func wideRow(for segment: ParallelSegment) -> some View {
        HStack(alignment: .top, spacing: 20) {
            Text(segment.originalText)
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection, model.sourceLayoutDirection)

            Divider()

            Group {
                if let translated = segment.translatedText, !translated.isEmpty {
                    Text(translated)
                        .font(.body)
                } else {
                    Text(placeholderText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.layoutDirection, model.targetLayoutDirection)
        }
        .padding(12)
        .background(.quaternary.opacity(0.25), in: .rect(cornerRadius: 12))
        // Keeping original + translation in one container preserves row-by-row VoiceOver reading order.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(wideAccessibilityLabel(for: segment))
    }

    private func compactRow(for segment: ParallelSegment) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) {
                model.toggleReveal(at: segment.index)
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                Text(segment.originalText)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.layoutDirection, model.sourceLayoutDirection)

                if segment.isRevealed {
                    Divider()
                    Group {
                        if let translated = segment.translatedText, !translated.isEmpty {
                            Text(translated)
                                .font(.body)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(placeholderText)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.layoutDirection, model.targetLayoutDirection)
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: "translate")
                        Text("Tap to reveal translation")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.25), in: .rect(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(compactAccessibilityLabel(for: segment))
        .accessibilityHint(segment.isRevealed ? "Double tap to hide translation" : "Double tap to reveal translation")
    }

    private var placeholderText: String {
        switch model.availability {
        case .installed:
            return "Translation pending…"
        case .downloadRequired:
            return "Offline language pack required."
        case .unsupported:
            return "Translation pair unsupported on this device."
        case .sameLanguage:
            return "Same language as source."
        }
    }

    private func wideAccessibilityLabel(for segment: ParallelSegment) -> String {
        if let translated = segment.translatedText, !translated.isEmpty {
            return "Paragraph \(segment.index + 1): \(segment.originalText). Translation: \(translated)"
        }
        return "Paragraph \(segment.index + 1): \(segment.originalText)"
    }

    private func compactAccessibilityLabel(for segment: ParallelSegment) -> String {
        if segment.isRevealed, let translated = segment.translatedText, !translated.isEmpty {
            return "Paragraph \(segment.index + 1): \(segment.originalText). Translation: \(translated)"
        }
        return "Paragraph \(segment.index + 1): \(segment.originalText)"
    }

    private func triggerSessionIfInstalled() {
        #if canImport(Translation)
        guard model.availability == .installed, !model.segments.isEmpty else {
            translationConfig = nil
            return
        }
        translationConfig = TranslationSession.Configuration(
            source: model.sourceLanguage,
            target: model.targetLanguage
        )
        #endif
    }

    #if canImport(Translation)
    private func runOnDeviceTranslation(session: TranslationSession) async {
        guard !Task.isCancelled, session.targetLanguage?.maximalIdentifier == model.targetLanguageIdentifier else { return }
        let generation = model.translationGeneration
        let items = model.segments.map { ($0.index, $0.originalText) }
        guard !items.isEmpty else { return }
        model.updateProgress(completed: 0, total: items.count, generation: generation)
        do {
            if model.availability == .downloadRequired {
                // A session for a missing language is started only by the explicit download button.
                try await session.prepareTranslation()
            }
            for (offset, item) in items.enumerated() {
                try Task.checkCancellation()
                guard generation == model.translationGeneration else { return }
                let response = try await session.translate(item.1)
                try Task.checkCancellation()
                model.applyTranslation(response.targetText, at: item.0, generation: generation)
                model.updateProgress(completed: offset + 1, total: items.count, generation: generation)
            }
            model.finishTranslation(generation: generation)
        } catch {
            guard !Task.isCancelled, generation == model.translationGeneration else { return }
            translationConfig = nil
            model.failTranslation(
                message: ParallelReadingModel.offlineFallbackMessage(
                    for: error, targetName: ParallelReadingModel.displayName(for: model.targetLanguage)
                ),
                generation: generation
            )
        }
    }
    #endif
}
