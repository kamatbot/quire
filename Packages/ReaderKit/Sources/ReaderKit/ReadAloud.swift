// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AVFoundation
import Foundation
import Observation
#if canImport(MediaPlayer)
import MediaPlayer
#endif
import AppKit

/// Metadata displayed on iOS Lock Screen / Control Center / macOS Now Playing during Read Aloud.
public struct ReadAloudNowPlayingMetadata: Sendable, Equatable {
    public var title: String
    public var subtitle: String?
    public var coverImageData: Data?

    public init(title: String, subtitle: String? = nil, coverImageData: Data? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.coverImageData = coverImageData
    }
}

/// Snapshot passed to `ReadAloudDriver.updateNowPlaying` when playback state changes.
struct ReadAloudNowPlayingState: Equatable {
    var metadata: ReadAloudNowPlayingMetadata
    var isPlaying: Bool
    var rate: Float
    var sentenceIndex: Int
    var sentenceCount: Int
}

#if canImport(MediaPlayer)
private final class RemoteCommandTokens {
    let tokens: [(MPRemoteCommand, Any)]
    init(tokens: [(MPRemoteCommand, Any)]) { self.tokens = tokens }
}
#endif

/// A single extracted sentence from the current chapter DOM.
public struct TTSSentence: Sendable, Equatable, Decodable {
    public let index: Int
    public let text: String

    public init(index: Int, text: String) {
        self.index = index
        self.text = text
    }
}

/// One chapter's extraction: the document language (for the default voice) and its sentences.
struct TTSChapter: Decodable {
    var lang: String?
    var sentences: [TTSSentence]
}

/// Sleep timer options for Read Aloud playback.
public enum SleepTimerOption: Hashable, Sendable, CaseIterable, Identifiable {
    case off
    case minutes(Int)
    case endOfChapter

    public static let allCases: [SleepTimerOption] = [
        .off,
        .minutes(15),
        .minutes(30),
        .minutes(60),
        .endOfChapter,
    ]

    public var id: String {
        switch self {
        case .off: "off"
        case .minutes(let m): "minutes-\(m)"
        case .endOfChapter: "endOfChapter"
        }
    }

    public var shortLabel: String {
        switch self {
        case .off: "Off"
        case .minutes(let m): "\(m)m"
        case .endOfChapter: "Ch."
        }
    }
}

/// Audio session interruption / route-change events forwarded to `ReadAloudController`.
public enum AudioInterruptionEvent: Sendable, Equatable {
    case began
    case ended(shouldResume: Bool)
    case routeUnavailable
}

/// Side-effect hooks allowing ReadAloudController to run against WebKit/AVFoundation or headless test doubles.
@MainActor
struct ReadAloudDriver {
    /// nil = extraction failed (stop); an empty `sentences` = an empty chapter (skip it).
    var extract: @MainActor (_ fromVisible: Bool) async -> TTSChapter?
    /// false = the page has no such sentence (it was navigated away from).
    var highlight: @MainActor (_ index: Int) async -> Bool
    var spineIndex: @MainActor () -> Int
    var clearHighlight: @MainActor () async -> Void
    var advanceChapter: @MainActor () async -> Bool
    var speak: @MainActor (_ text: String, _ utteranceRate: Float, _ voiceIdentifier: String?, _ language: String?) -> Void
    var pause: @MainActor () -> Bool
    var resume: @MainActor () -> Bool
    var stopSpeech: @MainActor () -> Void
    var activateAudioSession: @MainActor () -> Void
    var deactivateAudioSession: @MainActor () -> Void
    var isNaturalInstalled: @MainActor () -> Bool = { NaturalVoice.shared.isInstalled }
    var updateNowPlaying: @MainActor (_ state: ReadAloudNowPlayingState) -> Void = { _ in }
    var clearNowPlaying: @MainActor () -> Void = {}
}

/// Bridges AVSpeechSynthesizerDelegate callbacks safely back onto `@MainActor`.
private final class SpeechBridge: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    let synthesizer = AVSpeechSynthesizer()
    @MainActor var activeUtteranceID: ObjectIdentifier?
    @MainActor var onFinish: (@MainActor () -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    @MainActor private var cachedVoice: (key: String, voice: AVSpeechSynthesisVoice?)?

    @MainActor func speak(_ text: String, rate: Float, voiceIdentifier: String?, language: String?) {
        activeUtteranceID = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = rate
        // The chosen voice, else a voice for the book's language (nil = system default); resolved once per chapter.
        let key = voiceIdentifier ?? language ?? ""
        if cachedVoice?.key != key {
            let gender: AVSpeechSynthesisVoiceGender? = switch voiceIdentifier {
            case ReadAloudController.standardMaleID: .male
            case ReadAloudController.standardFemaleID: .female
            default: nil
            }
            let voice = gender.flatMap { ReadAloudController.bestVoice($0, language: language) }
                ?? voiceIdentifier.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
                ?? language.flatMap { AVSpeechSynthesisVoice(language: $0.replacingOccurrences(of: "_", with: "-")) }
            cachedVoice = (key, voice)
        }
        utterance.voice = cachedVoice?.voice
        activeUtteranceID = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
    }

    @MainActor func pause() -> Bool {
        synthesizer.pauseSpeaking(at: .immediate)
    }

    @MainActor func resume() -> Bool {
        synthesizer.continueSpeaking()
    }

    @MainActor func stop() {
        activeUtteranceID = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.activeUtteranceID == id else { return }
            self.activeUtteranceID = nil
            self.onFinish?()
        }
    }
}

/// Coordinates full-book Read Aloud (TTS), sentence highlighting, chapter continuation, and sleep timer.
@MainActor @Observable
public final class ReadAloudController {
    public static let rateRange: ClosedRange<Float> = 0.75...2.0
    public static let ratePresets: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
    static let rateKey = "ReaderKit.readAloudRate"
    static let voiceKey = "ReaderKit.readAloudVoice"

    public private(set) var isActive = false
    public private(set) var isPaused = false
    public private(set) var rate: Float
    public private(set) var voiceIdentifier: String?
    public private(set) var sleepTimer: SleepTimerOption = .off
    public private(set) var sleepRemainingSeconds: Int?
    public private(set) var currentSentenceIndex = 0
    public private(set) var sentences: [TTSSentence] = []
    public private(set) var currentChapterLanguage: String?
    public private(set) var interruptionNotice: String?
    public private(set) var wasInterruptedWhilePlaying = false
    public private(set) var lastSleepStopSentenceIndex: Int?

    /// Spine index and language the current `sentences` were extracted from.
    @ObservationIgnored private var sentenceSpine = 0
    @ObservationIgnored private var language: String?
    @ObservationIgnored private var audioSessionOn = false
    @ObservationIgnored private var needsRestartOnResume = false
    @ObservationIgnored private var playbackGeneration: UInt64 = 0
    @ObservationIgnored private var playbackTask: Task<Void, Never>?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var driver: ReadAloudDriver
    @ObservationIgnored private var bridge: SpeechBridge?
    @ObservationIgnored private var phonon: PhononSpeaker?
    @ObservationIgnored private var nowPlayingMetadata: ReadAloudNowPlayingMetadata?
    @ObservationIgnored private var remoteHandler: AnyObject?
    @ObservationIgnored private nonisolated(unsafe) var audioObservers: [any NSObjectProtocol] = []

    /// Creates a ReadAloudController backed by `AVSpeechSynthesizer` and persisted preferences.
    public convenience init(defaults: UserDefaults = .standard) {
        let bridge = SpeechBridge()
        var driver = ReadAloudDriver(
            extract: { _ in nil },
            highlight: { _ in false },
            spineIndex: { 0 },
            clearHighlight: {},
            advanceChapter: { false },
            speak: { text, rate, voice, lang in bridge.speak(text, rate: rate, voiceIdentifier: voice, language: lang) },
            pause: { bridge.pause() },
            resume: { bridge.resume() },
            stopSpeech: { bridge.stop() },
            activateAudioSession: { Self.configureAudioSession(active: true) },
            deactivateAudioSession: { Self.configureAudioSession(active: false) }
        )
        driver.updateNowPlaying = { state in Self.applySystemNowPlaying(state) }
        driver.clearNowPlaying = { Self.clearSystemNowPlaying() }
        self.init(defaults: defaults, driver: driver)
        self.bridge = bridge
        bridge.onFinish = { [weak self] in
            self?.handleSentenceFinished()
        }
        let phonon = PhononSpeaker()
        self.phonon = phonon
        phonon.onFinish = { [weak self] in
            self?.handleSentenceFinished()
        }
        // A natural voice speaks English chapters once its model is installed; anything else falls back to Apple's.
        self.driver.speak = { [weak self] text, rate, voice, lang in
            if let voice, NaturalVoice.isNatural(voice), NaturalVoice.speaks(lang), NaturalVoice.shared.isInstalled {
                bridge.stop()
                phonon.speak(text, speed: self?.rate ?? 1, voiceID: voice)
            } else {
                phonon.stop()
                bridge.speak(text, rate: rate, voiceIdentifier: NaturalVoice.isNatural(voice) ? nil : voice, language: lang)
            }
        }
        self.driver.pause = { phonon.isCurrent ? phonon.pause() : bridge.pause() }
        self.driver.resume = { phonon.isCurrent ? phonon.resume() : bridge.resume() }
        self.driver.stopSpeech = {
            phonon.stop()
            bridge.stop()
        }
        if NaturalVoice.isNatural(voiceIdentifier) { NaturalVoice.shared.warmUp() }
    }

    public func configureNowPlaying(_ metadata: ReadAloudNowPlayingMetadata) {
        nowPlayingMetadata = metadata
        if isActive { publishNowPlaying() }
    }

    init(defaults: UserDefaults?, driver: ReadAloudDriver) {
        self.defaults = defaults
        self.driver = driver
        if let stored = defaults?.object(forKey: Self.rateKey) as? NSNumber {
            self.rate = Self.clampRate(stored.floatValue)
        } else {
            self.rate = 1.0
        }
        self.voiceIdentifier = defaults?.string(forKey: Self.voiceKey)
    }

    isolated deinit {
        sleepTask?.cancel()
        playbackTask?.cancel()
        clearRemoteCommands()
        for token in audioObservers {
            NotificationCenter.default.removeObserver(token)
        }
        audioObservers = []
        Self.clearSystemNowPlaying()
    }

    /// Binds WebKit extraction, highlighting, and chapter loading hooks to an `EPUBReaderModel`.
    func attach(to model: EPUBReaderModel) {
        driver.extract = { [weak model] fromVisible in
            guard let model, model.isReady,
                  let json = await model.call("return window.__quireTTS.extract(v)", ["v": fromVisible]) else { return nil }
            return try? JSONDecoder().decode(TTSChapter.self, from: Data(json.utf8))
        }
        driver.highlight = { [weak model] index in
            guard let model, model.isReady else { return false }
            return await model.call("return window.__quireTTS.highlight(i)", ["i": index]) != nil
        }
        driver.spineIndex = { [weak model] in model?.spineIndex ?? -1 }
        driver.clearHighlight = { [weak model] in
            guard let model else { return }
            _ = await model.call("window.__quireTTS.clear(); return 'ok'")
        }
        driver.advanceChapter = { [weak model] in
            guard let model else { return false }
            let next = model.spineIndex + 1
            guard next < model.manifest.spine.count else { return false }
            model.commitDetourAsNewPlace()
            await model.load(next, .start)
            return model.isReady && model.spineIndex == next
        }
    }

    // MARK: - Playback Controls

    /// Starts Read Aloud from the first visible sentence on screen (or chapter start when `fromVisible` is false).
    public func start(fromVisible: Bool = true) async {
        playbackTask?.cancel()
        playbackGeneration &+= 1
        let gen = playbackGeneration

        driver.stopSpeech()
        driver.activateAudioSession()
        audioSessionOn = true
        needsRestartOnResume = false
        wasInterruptedWhilePlaying = false
        interruptionNotice = nil
        lastSleepStopSentenceIndex = nil

        guard await loadSentences(fromVisible: fromVisible, gen: gen) else {
            if gen == playbackGeneration { stop() }
            return
        }

        isActive = true
        isPaused = false
        installRemoteCommandsIfNeeded()
        publishNowPlaying()
        startSleepTimerIfNeeded()

        await speakAndHighlightCurrent(gen: gen)
    }

    /// Toggles between playing and paused, or starts from the visible page if inactive.
    public func togglePlayPause() async {
        if !isActive {
            await start(fromVisible: true)
        } else if isPaused {
            resume()
        } else {
            pause()
        }
    }

    /// Pauses speech while keeping the current highlight and sleep timer remaining seconds.
    public func pause() {
        guard isActive, !isPaused else { return }
        _ = driver.pause()
        isPaused = true
        publishNowPlaying()
        pauseSleepTimerTask()
    }

    /// Resumes paused speech, restarting the current sentence if rate or voice changed while paused.
    public func resume() {
        guard isActive, isPaused, sentences.indices.contains(currentSentenceIndex) else { return }
        wasInterruptedWhilePlaying = false
        interruptionNotice = nil
        isPaused = false
        publishNowPlaying()
        startSleepTimerIfNeeded()

        if driver.spineIndex() != sentenceSpine {
            // Navigated while paused: re-extract from the visible position instead of speaking the old chapter.
            playbackTask?.cancel()
            playbackGeneration &+= 1
            let gen = playbackGeneration
            driver.stopSpeech()
            needsRestartOnResume = false
            playbackTask = Task { await self.speakAndHighlightCurrent(gen: gen) }
            return
        }
        if !needsRestartOnResume, driver.resume() {
            return
        }
        needsRestartOnResume = false
        speakCurrent()
    }

    /// Stops playback, clears the active DOM highlight, and cancels any running timer.
    public func stop() {
        playbackTask?.cancel()
        playbackTask = nil
        playbackGeneration &+= 1
        pauseSleepTimerTask()
        sleepRemainingSeconds = nil

        driver.stopSpeech()
        if audioSessionOn {
            audioSessionOn = false
            driver.deactivateAudioSession()
        }

        let clear = driver.clearHighlight
        Task { await clear() }

        isActive = false
        isPaused = false
        needsRestartOnResume = false
        wasInterruptedWhilePlaying = false
        interruptionNotice = nil
        sentences = []
        currentSentenceIndex = 0
        clearRemoteCommands()
        driver.clearNowPlaying()
    }

    /// Handles iOS audio session interruptions and route disconnects without losing the active sentence.
    public func handleAudioInterruption(_ event: AudioInterruptionEvent) {
        switch event {
        case .began:
            guard isActive, !isPaused else { return }
            wasInterruptedWhilePlaying = true
            interruptionNotice = "Paused for audio interruption"
            pause()
        case .ended(let shouldResume):
            guard isActive, isPaused, wasInterruptedWhilePlaying else { return }
            wasInterruptedWhilePlaying = false
            if shouldResume {
                interruptionNotice = nil
                driver.activateAudioSession()
                audioSessionOn = true
                needsRestartOnResume = true
                resume()
            } else {
                interruptionNotice = "Audio paused — tap Resume to continue"
            }
        case .routeUnavailable:
            // Losing headphones during a call must cancel automatic resume on speakers.
            guard isActive, !isPaused || wasInterruptedWhilePlaying else { return }
            wasInterruptedWhilePlaying = false
            interruptionNotice = "Audio device disconnected"
            pause()
        }
    }

    /// Re-extracts sentences after a layout/typography change while preserving alignment to the active sentence.
    public func realignAfterReflow() async {
        guard isActive, !sentences.isEmpty else { return }
        let previousIndex = currentSentenceIndex
        let previousText = currentSentenceText
        let gen = playbackGeneration
        guard let chapter = await driver.extract(false),
              gen == playbackGeneration,
              !Task.isCancelled,
              !chapter.sentences.isEmpty else { return }

        let newSentences = chapter.sentences
        let matchedIndex: Int
        if let previousText {
            if newSentences.indices.contains(previousIndex), newSentences[previousIndex].text == previousText {
                matchedIndex = previousIndex
            } else {
                let target = Self.normalizeForAlignment(previousText)
                let exact = newSentences.indices.filter { Self.normalizeForAlignment(newSentences[$0].text) == target }
                if let closest = exact.min(by: { abs($0 - previousIndex) < abs($1 - previousIndex) }) {
                    matchedIndex = closest
                } else if let best = newSentences.indices.max(by: { a, b in
                    let sa = Self.alignmentScore(newSentences[a].text, target)
                    let sb = Self.alignmentScore(newSentences[b].text, target)
                    if sa != sb { return sa < sb }
                    return abs(a - previousIndex) > abs(b - previousIndex)
                }), Self.alignmentScore(newSentences[best].text, target) > 0 {
                    matchedIndex = best
                } else {
                    matchedIndex = min(previousIndex, newSentences.count - 1)
                }
            }
        } else {
            matchedIndex = min(previousIndex, newSentences.count - 1)
        }

        sentences = newSentences
        sentenceSpine = driver.spineIndex()
        language = chapter.lang ?? language
        currentChapterLanguage = language
        currentSentenceIndex = matchedIndex
        _ = await driver.highlight(newSentences[matchedIndex].index)
        publishNowPlaying()
    }

    /// Advances to the next sentence, or to the next chapter when at the end of the current chapter.
    public func nextSentence() async {
        guard isActive, !sentences.isEmpty else { return }
        playbackTask?.cancel()
        playbackGeneration &+= 1
        let gen = playbackGeneration

        if currentSentenceIndex + 1 < sentences.count {
            currentSentenceIndex += 1
            if isPaused {
                driver.stopSpeech()
                needsRestartOnResume = true
                await highlightCurrent(gen: gen)
            } else {
                await speakAndHighlightCurrent(gen: gen)
            }
        } else {
            await advanceChapterOrStop(gen: gen)
        }
    }

    /// Steps back to the previous sentence, clamped at the beginning of the extracted queue.
    public func previousSentence() async {
        guard isActive, !sentences.isEmpty else { return }
        playbackTask?.cancel()
        playbackGeneration &+= 1
        let gen = playbackGeneration

        currentSentenceIndex = max(0, currentSentenceIndex - 1)
        if isPaused {
            driver.stopSpeech()
            needsRestartOnResume = true
            await highlightCurrent(gen: gen)
        } else {
            await speakAndHighlightCurrent(gen: gen)
        }
    }

    // MARK: - Settings & Sleep Timer

    /// Updates speech rate (clamped to `0.75...2.0`), persists it, and restarts the active sentence smoothly.
    public func setRate(_ newRate: Float) {
        let clamped = Self.clampRate(newRate)
        rate = clamped
        defaults?.set(clamped, forKey: Self.rateKey)

        guard isActive, sentences.indices.contains(currentSentenceIndex) else { return }
        publishNowPlaying()
        if isPaused {
            driver.stopSpeech()
            needsRestartOnResume = true
        } else {
            speakCurrent(rate: clamped)
        }
    }

    /// Updates the voice identifier, persists it, and restarts the active sentence smoothly.
    public func setVoice(_ identifier: String?) {
        voiceIdentifier = identifier
        if let identifier {
            defaults?.set(identifier, forKey: Self.voiceKey)
        } else {
            defaults?.removeObject(forKey: Self.voiceKey)
        }

        guard isActive, sentences.indices.contains(currentSentenceIndex) else { return }
        publishNowPlaying()
        if isPaused {
            driver.stopSpeech()
            needsRestartOnResume = true
        } else {
            speakCurrent()
        }
    }

    /// Configures or clears the sleep timer.
    public func setSleepTimer(_ option: SleepTimerOption) {
        sleepTimer = option
        pauseSleepTimerTask()
        switch option {
        case .off, .endOfChapter:
            sleepRemainingSeconds = nil
        case .minutes(let mins):
            sleepRemainingSeconds = max(1, mins * 60)
            if isActive && !isPaused {
                startSleepTimerTask()
            }
        }
    }

    /// Advances the sleep timer countdown by `seconds` (exposed for deterministic unit tests).
    func tickSleepTimer(seconds: Int = 1) {
        guard isActive, !isPaused, let remaining = sleepRemainingSeconds else { return }
        let next = remaining - max(1, seconds)
        if next <= 0 {
            lastSleepStopSentenceIndex = currentSentenceIndex
            sleepTimer = .off
            stop()
        } else {
            sleepRemainingSeconds = next
        }
    }

    /// Simulates completion of the active utterance (used by headless unit tests).
    func handleSentenceFinished() {
        guard isActive, !isPaused else { return }
        let gen = playbackGeneration
        playbackTask?.cancel()
        playbackTask = Task { [weak self] in
            guard let self else { return }
            await self.advanceAfterSentenceFinished(gen: gen)
        }
    }

    // MARK: - Rate & Voice Helpers

    /// Clamps playback speed to `0.75...2.0`, substituting `1.0` for non-finite inputs.
    public static func clampRate(_ rate: Float) -> Float {
        guard rate.isFinite else { return 1.0 }
        return min(max(rate, rateRange.lowerBound), rateRange.upperBound)
    }

    /// Maps user-facing speed (`0.75...2.0`, `1.0` = default) onto `AVSpeechUtterance` rate bounds.
    public static func utteranceRate(for speed: Float) -> Float {
        let s = clampRate(speed)
        let minR = AVSpeechUtteranceMinimumSpeechRate
        let defR = AVSpeechUtteranceDefaultSpeechRate
        let maxR = AVSpeechUtteranceMaximumSpeechRate
        let mapped: Float
        if s <= 1.0 {
            let t = (1.0 - s) / (1.0 - rateRange.lowerBound)
            mapped = defR - t * (defR - minR) * 0.25
        } else {
            let t = (s - 1.0) / (rateRange.upperBound - 1.0)
            mapped = defR + t * (maxR - defR) * 0.45
        }
        return min(max(mapped, minR), maxR)
    }

    /// Formatted speed label (e.g. `"1×"`, `"1.25×"`, `"0.75×"`).
    public static func formattedRate(_ rate: Float) -> String {
        let r = clampRate(rate)
        let rounded = (r * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) < 0.005 {
            return "\(Int(rounded.rounded()))×"
        }
        if abs(rounded * 10 - (rounded * 10).rounded()) < 0.05 {
            return String(format: "%.1f×", rounded)
        }
        return String(format: "%.2f×", rounded)
    }

    /// Formatted sleep countdown (`"14:32"` or `"Ch."`), or nil when off.
    public var sleepBadgeText: String? {
        switch sleepTimer {
        case .off: nil
        case .endOfChapter: "Ch."
        case .minutes:
            sleepRemainingSeconds.map { secs in
                let m = secs / 60
                let s = secs % 60
                return String(format: "%d:%02d", m, s)
            }
        }
    }

    /// Number of sentences extracted in the active chapter queue.
    public var sentenceCount: Int { sentences.count }

    /// Text of the currently active sentence, if any.
    public var currentSentenceText: String? {
        sentences.indices.contains(currentSentenceIndex) ? sentences[currentSentenceIndex].text : nil
    }

    /// Estimated remaining playback duration (seconds) in the current chapter based on active rate and remaining text.
    public var estimatedRemainingSeconds: Int {
        guard isActive, sentences.indices.contains(currentSentenceIndex) else { return 0 }
        let remaining = sentences[currentSentenceIndex...]
        let chars = remaining.reduce(0) { $0 + max(1, $1.text.count) }
        let pauses = Double(max(0, remaining.count - 1)) * 0.25
        let raw = (Double(chars) / 15.0 + pauses) / Double(Self.clampRate(rate))
        return max(1, Int(ceil(raw)))
    }

    /// Formatted remaining duration (`"3:42"` or `"1:05:10"`).
    public static func formattedDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Whether playback is falling back to Apple's System Voice instead of Natural Voice (Phonon).
    public var usingSystemVoiceFallback: Bool {
        systemVoiceFallbackReason != nil
    }

    /// User-facing explanation when System Voice is used as fallback (Phonon not installed or non-English chapter).
    public var systemVoiceFallbackReason: String? {
        let lang = currentChapterLanguage ?? language
        if !NaturalVoice.speaks(lang) {
            let tag = lang.flatMap { $0.isEmpty ? nil : $0 } ?? "non-English"
            return "Using System Voice because this chapter is in \(tag). Natural Voice (\(NaturalVoice.downloadSizeText)) supports English only."
        }
        if !driver.isNaturalInstalled() {
            return "Using System Voice until Natural Voice (\(NaturalVoice.downloadSizeText)) is downloaded."
        }
        return nil
    }

    /// Updates known chapter language (e.g. from book metadata before starting playback).
    func setKnownLanguage(_ lang: String?) {
        if currentChapterLanguage == nil {
            currentChapterLanguage = lang
            language = lang
        }
    }

    /// Apple voices offered in settings: the best installed voice of each gender, picked per chapter language.
    public static let standardMaleID = "quire.system.male"
    public static let standardFemaleID = "quire.system.female"

    /// The best installed Apple voice of `gender` for `language` (nil = the device language). Skips the novelty
    /// and Eloquence voices, prefers higher quality, then the language's exact region.
    nonisolated static func bestVoice(_ gender: AVSpeechSynthesisVoiceGender, language: String?,
                                      among voices: [AVSpeechSynthesisVoice] = AVSpeechSynthesisVoice.speechVoices()) -> AVSpeechSynthesisVoice? {
        let tag = (language ?? Locale.current.identifier).replacingOccurrences(of: "_", with: "-").lowercased()
        let code = tag.split(separator: "-").first.map(String.init) ?? tag
        return voices
            .filter { v in
                v.gender == gender && v.language.lowercased().split(separator: "-").first.map(String.init) == code
                    && !v.identifier.contains("speech.synthesis") && !v.identifier.contains("eloquence")
            }
            .max { a, b in
                if a.quality != b.quality { return a.quality.rawValue < b.quality.rawValue }
                return (a.language.lowercased() == tag ? 1 : 0) < (b.language.lowercased() == tag ? 1 : 0)
            }
    }

    // MARK: - Internal State Machine

    private func advanceAfterSentenceFinished(gen: UInt64) async {
        guard gen == playbackGeneration, !Task.isCancelled, isActive, !isPaused else { return }
        if currentSentenceIndex + 1 < sentences.count {
            currentSentenceIndex += 1
            await speakAndHighlightCurrent(gen: gen)
        } else {
            await advanceChapterOrStop(gen: gen)
        }
    }

    private func advanceChapterOrStop(gen: UInt64) async {
        if sleepTimer == .endOfChapter {
            lastSleepStopSentenceIndex = currentSentenceIndex
            sleepTimer = .off
            stop()
            return
        }
        guard await driver.advanceChapter(), gen == playbackGeneration, !Task.isCancelled,
              await loadSentences(fromVisible: false, gen: gen) else {
            if gen == playbackGeneration { stop() }
            return
        }
        if isPaused {
            needsRestartOnResume = true
            await highlightCurrent(gen: gen)
        } else {
            await speakAndHighlightCurrent(gen: gen)
        }
    }

    /// Extracts the current chapter into `sentences`, moving on past empty ones (the spine end stops the loop).
    /// false = extraction failed, nothing left to read, or playback was superseded.
    private func loadSentences(fromVisible: Bool, gen: UInt64) async -> Bool {
        var visible = fromVisible
        while true {
            guard let chapter = await driver.extract(visible), gen == playbackGeneration, !Task.isCancelled else { return false }
            if !chapter.sentences.isEmpty {
                sentences = chapter.sentences
                sentenceSpine = driver.spineIndex()
                language = chapter.lang
                currentChapterLanguage = chapter.lang
                currentSentenceIndex = 0
                return true
            }
            guard await driver.advanceChapter(), gen == playbackGeneration, !Task.isCancelled else { return false }
            visible = false
        }
    }

    /// Highlights the current sentence. If the page is no longer the one the sentences came from (TOC jump, link,
    /// reload), re-extracts from the visible position first. nil = playback ended or was superseded.
    @discardableResult
    private func highlightCurrent(gen: UInt64) async -> TTSSentence? {
        var reextracted = false
        while gen == playbackGeneration, !Task.isCancelled {
            if driver.spineIndex() == sentenceSpine, sentences.indices.contains(currentSentenceIndex) {
                let chunk = sentences[currentSentenceIndex]
                if await driver.highlight(chunk.index) { return chunk }
            }
            guard !reextracted, await loadSentences(fromVisible: true, gen: gen) else {
                if gen == playbackGeneration { stop() }
                return nil
            }
            reextracted = true
        }
        return nil
    }

    private func speakAndHighlightCurrent(gen: UInt64) async {
        guard await highlightCurrent(gen: gen) != nil else { return }
        guard gen == playbackGeneration, !Task.isCancelled, isActive, !isPaused else { return }
        speakCurrent()
    }

    private func speakCurrent(rate speed: Float? = nil) {
        guard sentences.indices.contains(currentSentenceIndex) else { return }
        publishNowPlaying()
        driver.speak(sentences[currentSentenceIndex].text, Self.utteranceRate(for: speed ?? rate), voiceIdentifier, language)
    }

    private func publishNowPlaying() {
        guard let metadata = nowPlayingMetadata, isActive else { return }
        driver.updateNowPlaying(ReadAloudNowPlayingState(
            metadata: metadata,
            isPlaying: !isPaused,
            rate: rate,
            sentenceIndex: currentSentenceIndex,
            sentenceCount: sentences.count
        ))
    }

    private func installRemoteCommandsIfNeeded() {
        #if canImport(MediaPlayer)
        guard remoteHandler == nil, bridge != nil else { return }
        let center = MPRemoteCommandCenter.shared()
        var tokens: [(MPRemoteCommand, Any)] = []
        tokens.append((center.playCommand, center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }))
        tokens.append((center.pauseCommand, center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }))
        tokens.append((center.togglePlayPauseCommand, center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.togglePlayPause() }
            return .success
        }))
        tokens.append((center.nextTrackCommand, center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.nextSentence() }
            return .success
        }))
        tokens.append((center.previousTrackCommand, center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.previousSentence() }
            return .success
        }))
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        remoteHandler = RemoteCommandTokens(tokens: tokens)
        #endif
    }

    private func clearRemoteCommands() {
        #if canImport(MediaPlayer)
        guard let holder = remoteHandler as? RemoteCommandTokens else { return }
        for (command, token) in holder.tokens {
            command.removeTarget(token)
        }
        remoteHandler = nil
        #endif
    }

    private static func applySystemNowPlaying(_ state: ReadAloudNowPlayingState) {
        #if canImport(MediaPlayer)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: state.metadata.title,
            // ponytail: elapsed/duration are sentence counts, not seconds, so rate stays 0 or the lock-screen scrubber advances on its own.
            MPNowPlayingInfoPropertyPlaybackRate: 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(state.sentenceIndex),
            MPMediaItemPropertyPlaybackDuration: Double(max(1, state.sentenceCount)),
        ]
        if let subtitle = state.metadata.subtitle, !subtitle.isEmpty {
            info[MPMediaItemPropertyArtist] = subtitle
        }
        if let data = state.metadata.coverImageData, let artwork = nowPlayingArtwork(data) {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = state.isPlaying ? .playing : .paused
        #endif
    }

    #if canImport(MediaPlayer)
    /// Nonisolated on purpose: MediaPlayer calls the artwork handler on its own queue, and a
    /// closure made inside this @MainActor type would trap there on Swift 6's isolation check.
    nonisolated static func nowPlayingArtwork(_ data: Data) -> MPMediaItemArtwork? {
        guard let size = NSImage(data: data)?.size else { return nil }
        return MPMediaItemArtwork(boundsSize: size) { @Sendable _ in NSImage(data: data) ?? NSImage() }
    }
    #endif

    private static func clearSystemNowPlaying() {
        #if canImport(MediaPlayer)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }

    private func startSleepTimerIfNeeded() {
        guard case .minutes(let mins) = sleepTimer else { return }
        if sleepRemainingSeconds == nil {
            sleepRemainingSeconds = max(1, mins * 60)
        }
        startSleepTimerTask()
    }

    private func startSleepTimerTask() {
        sleepTask?.cancel()
        guard sleepRemainingSeconds != nil else { return }
        sleepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.tickSleepTimer(seconds: 1)
                if self.sleepRemainingSeconds == nil || !self.isActive || self.isPaused {
                    return
                }
            }
        }
    }

    private func pauseSleepTimerTask() {
        sleepTask?.cancel()
        sleepTask = nil
    }

    private static func configureAudioSession(active: Bool) {
    }

    private nonisolated static func normalizeForAlignment(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private nonisolated static func alignmentScore(_ candidate: String, _ normalizedTarget: String) -> Int {
        let norm = normalizeForAlignment(candidate)
        guard !norm.isEmpty, !normalizedTarget.isEmpty else { return 0 }
        if norm == normalizedTarget { return normalizedTarget.count * 2 }
        if norm.contains(normalizedTarget) || normalizedTarget.contains(norm) {
            return min(norm.count, normalizedTarget.count)
        }
        return norm.commonPrefix(with: normalizedTarget).count >= 12 ? norm.commonPrefix(with: normalizedTarget).count : 0
    }

}
