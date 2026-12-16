// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AVFoundation
import Foundation
import Testing
@testable import ReaderKit

@MainActor
private final class MockTTSHost {
    var chapters: [[TTSSentence]]
    var chapterIndex = 0
    var extractedFromVisibleArgs: [Bool] = []
    var highlightedIndices: [Int] = []
    var clearCount = 0
    var spoken: [(text: String, rate: Float, voice: String?)] = []
    var pausedCount = 0
    var resumedCount = 0
    var stoppedSpeechCount = 0
    var audioSessionActive = false
    var canResumeNative = true
    var failExtract = false
    var extractCount = 0
    var languages: [String?] = []
    var nowPlayingUpdates: [ReadAloudNowPlayingState] = []
    var nowPlayingClearedCount = 0

    init(chapters: [[TTSSentence]]) {
        self.chapters = chapters
    }

    func makeController(defaults: UserDefaults? = nil) -> ReadAloudController {
        let driver = ReadAloudDriver(
            extract: { [self] fromVisible in
                extractedFromVisibleArgs.append(fromVisible)
                extractCount += 1
                if failExtract { return nil }
                guard chapters.indices.contains(chapterIndex) else { return TTSChapter(lang: "fr", sentences: []) }
                return TTSChapter(lang: "fr", sentences: chapters[chapterIndex])
            },
            highlight: { [self] index in
                highlightedIndices.append(index)
                return true
            },
            spineIndex: { [self] in chapterIndex },
            clearHighlight: { [self] in
                clearCount += 1
            },
            advanceChapter: { [self] in
                guard chapterIndex + 1 < chapters.count else { return false }
                chapterIndex += 1
                return true
            },
            speak: { [self] text, rate, voice, lang in
                spoken.append((text, rate, voice))
                languages.append(lang)
            },
            pause: { [self] in
                pausedCount += 1
                return true
            },
            resume: { [self] in
                resumedCount += 1
                return canResumeNative
            },
            stopSpeech: { [self] in
                stoppedSpeechCount += 1
            },
            activateAudioSession: { [self] in
                audioSessionActive = true
            },
            deactivateAudioSession: { [self] in
                audioSessionActive = false
            },
            updateNowPlaying: { [self] state in
                nowPlayingUpdates.append(state)
            },
            clearNowPlaying: { [self] in
                nowPlayingClearedCount += 1
            }
        )
        return ReadAloudController(defaults: defaults, driver: driver)
    }
}

@MainActor
@Suite(.serialized)
struct ReadAloudTests {
    @Test func rateClampingAndMapping() {
        #expect(ReadAloudController.clampRate(0.2) == 0.75)
        #expect(ReadAloudController.clampRate(0.75) == 0.75)
        #expect(ReadAloudController.clampRate(1.25) == 1.25)
        #expect(ReadAloudController.clampRate(3.5) == 2.0)
        #expect(ReadAloudController.clampRate(.nan) == 1.0)
        #expect(ReadAloudController.clampRate(.infinity) == 1.0)

        let slow = ReadAloudController.utteranceRate(for: 0.75)
        let normal = ReadAloudController.utteranceRate(for: 1.0)
        let fast = ReadAloudController.utteranceRate(for: 1.5)
        let maxSpeed = ReadAloudController.utteranceRate(for: 2.0)

        #expect(normal == AVSpeechUtteranceDefaultSpeechRate)
        #expect(slow >= AVSpeechUtteranceMinimumSpeechRate && slow < normal)
        #expect(fast > normal && fast < maxSpeed)
        #expect(maxSpeed <= AVSpeechUtteranceMaximumSpeechRate)

        #expect(ReadAloudController.formattedRate(1.0) == "1×")
        #expect(ReadAloudController.formattedRate(1.25) == "1.25×")
        #expect(ReadAloudController.formattedRate(1.5) == "1.5×")
        #expect(ReadAloudController.formattedRate(2.0) == "2×")
    }

    @Test func sentenceQueueSteppingAndBounds() async {
        let host = MockTTSHost(chapters: [[
            TTSSentence(index: 0, text: "First sentence."),
            TTSSentence(index: 1, text: "Second sentence."),
            TTSSentence(index: 2, text: "Third sentence."),
        ]])
        let controller = host.makeController()

        await controller.start(fromVisible: true)
        #expect(controller.isActive)
        #expect(!controller.isPaused)
        #expect(controller.currentSentenceIndex == 0)
        #expect(host.languages == ["fr"])
        #expect(host.extractedFromVisibleArgs == [true])
        #expect(host.highlightedIndices == [0])
        #expect(host.spoken.map(\.text) == ["First sentence."])
        #expect(host.audioSessionActive)

        // Stepping backwards at index 0 clamps to 0.
        await controller.previousSentence()
        #expect(controller.currentSentenceIndex == 0)

        await controller.nextSentence()
        #expect(controller.currentSentenceIndex == 1)
        #expect(host.highlightedIndices.last == 1)
        #expect(host.spoken.last?.text == "Second sentence.")

        await controller.nextSentence()
        #expect(controller.currentSentenceIndex == 2)

        await controller.previousSentence()
        #expect(controller.currentSentenceIndex == 1)

        // Pause and resume.
        await controller.togglePlayPause()
        #expect(controller.isPaused)
        #expect(host.pausedCount == 1)

        // Stepping while paused updates highlight without resuming speech.
        let spokenBeforeStep = host.spoken.count
        await controller.nextSentence()
        #expect(controller.isPaused)
        #expect(controller.currentSentenceIndex == 2)
        #expect(host.spoken.count == spokenBeforeStep)

        // Resuming after stepping speaks the new sentence.
        await controller.togglePlayPause()
        #expect(!controller.isPaused)
        #expect(host.spoken.last?.text == "Third sentence.")

        // Stop cleans up state and highlights.
        controller.stop()
        #expect(await waitUntil { host.clearCount >= 1 })
        #expect(!controller.isActive)
        #expect(!controller.isPaused)
        #expect(!host.audioSessionActive)
    }

    @Test func midSpeechRateAndVoiceChangeRestartsCurrentSentence() async {
        let suite = "ReadAloudTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let host = MockTTSHost(chapters: [[
            TTSSentence(index: 0, text: "Alpha."),
            TTSSentence(index: 1, text: "Beta."),
        ]])
        let controller = host.makeController(defaults: defaults)
        await controller.start(fromVisible: false)
        await controller.nextSentence()
        #expect(controller.currentSentenceIndex == 1)

        let countBeforeRate = host.spoken.count
        controller.setRate(1.5)
        #expect(controller.rate == 1.5)
        #expect(controller.currentSentenceIndex == 1)
        #expect(host.spoken.count == countBeforeRate + 1)
        #expect(host.spoken.last?.text == "Beta.")
        #expect(host.spoken.last?.rate == ReadAloudController.utteranceRate(for: 1.5))

        let countBeforeVoice = host.spoken.count
        controller.setVoice("com.apple.voice.enhanced.en-US.Samantha")
        #expect(controller.voiceIdentifier == "com.apple.voice.enhanced.en-US.Samantha")
        #expect(controller.currentSentenceIndex == 1)
        #expect(host.spoken.count == countBeforeVoice + 1)
        #expect(host.spoken.last?.voice == "com.apple.voice.enhanced.en-US.Samantha")

        // Persisted in UserDefaults.
        let reloaded = host.makeController(defaults: defaults)
        #expect(reloaded.rate == 1.5)
        #expect(reloaded.voiceIdentifier == "com.apple.voice.enhanced.en-US.Samantha")
        controller.stop()
    }

    @Test func sleepTimerCountdownAndEndOfChapterStop() async throws {
        let host = MockTTSHost(chapters: [
            [TTSSentence(index: 0, text: "Ch 1 sentence 1."), TTSSentence(index: 1, text: "Ch 1 sentence 2.")],
            [TTSSentence(index: 0, text: "Ch 2 sentence 1.")],
        ])
        let controller = host.makeController()

        controller.setSleepTimer(.minutes(15))
        #expect(controller.sleepRemainingSeconds == 900)
        #expect(controller.sleepBadgeText == "15:00")

        await controller.start(fromVisible: false)
        // The real 1 s countdown task may tick once alongside this manual tick.
        controller.tickSleepTimer(seconds: 30)
        let remaining = try #require(controller.sleepRemainingSeconds)
        #expect((868...870).contains(remaining))
        #expect(controller.sleepBadgeText == String(format: "%d:%02d", remaining / 60, remaining % 60))

        // Countdown pauses while playback is paused.
        controller.pause()
        controller.tickSleepTimer(seconds: 60)
        #expect(controller.sleepRemainingSeconds == remaining)

        controller.resume()
        controller.tickSleepTimer(seconds: 900)
        #expect(!controller.isActive)
        #expect(controller.sleepTimer == .off)
        #expect(controller.sleepRemainingSeconds == nil)

        // End of chapter sleep timer stops cleanly instead of advancing to chapter 2.
        await controller.start(fromVisible: false)
        controller.setSleepTimer(.endOfChapter)
        #expect(controller.sleepBadgeText == "Ch.")

        controller.handleSentenceFinished()
        #expect(await waitUntil { controller.currentSentenceIndex == 1 })
        #expect(controller.isActive)

        controller.handleSentenceFinished()
        #expect(await waitUntil { !controller.isActive })
        #expect(host.chapterIndex == 0)
        #expect(controller.sleepTimer == .off)
    }

    @Test func chapterAdvanceContinuesAcrossChaptersAndStopsAtEndOfBook() async {
        let host = MockTTSHost(chapters: [
            [TTSSentence(index: 0, text: "Chapter one.")],
            [], // Empty / image-only chapter skipped automatically.
            [TTSSentence(index: 0, text: "Chapter three.")],
        ])
        let controller = host.makeController()

        await controller.start(fromVisible: true)
        #expect(host.chapterIndex == 0)
        #expect(host.spoken.last?.text == "Chapter one.")

        // Finishing chapter 1 advances through empty chapter 2 into chapter 3 from chapter start.
        controller.handleSentenceFinished()
        #expect(await waitUntil { host.chapterIndex == 2 && host.spoken.last?.text == "Chapter three." })
        #expect(controller.isActive)
        #expect(host.extractedFromVisibleArgs == [true, false, false])

        // Finishing the final chapter stops cleanly at end of book.
        controller.handleSentenceFinished()
        #expect(await waitUntil { !controller.isActive })
    }

    @Test func extractionFailureStopsWithoutLoadingChapters() async {
        let host = MockTTSHost(chapters: [[], [TTSSentence(index: 0, text: "Never reached.")]])
        host.failExtract = true
        let controller = host.makeController()

        await controller.start(fromVisible: true)
        #expect(!controller.isActive)
        #expect(host.chapterIndex == 0) // an error is not an empty chapter: nothing was loaded
        #expect(host.extractCount == 1)
        #expect(host.spoken.isEmpty)
        #expect(!host.audioSessionActive)
    }

    @Test func navigatingAwayReextractsFromVisiblePosition() async {
        let host = MockTTSHost(chapters: [
            [TTSSentence(index: 0, text: "One a."), TTSSentence(index: 1, text: "One b.")],
            [TTSSentence(index: 0, text: "Two a.")],
            [TTSSentence(index: 0, text: "Three a.")],
        ])
        let controller = host.makeController()
        await controller.start(fromVisible: true)

        // The user jumps to chapter 3 (TOC) while speaking: the next sentence must come from there, not chapter 1 or 2.
        host.chapterIndex = 2
        controller.handleSentenceFinished()
        #expect(await waitUntil { host.spoken.last?.text == "Three a." })
        #expect(host.extractedFromVisibleArgs == [true, true])
        #expect(host.chapterIndex == 2)

        // Paused, then navigated: resume() re-extracts instead of speaking the stale sentence.
        controller.pause()
        host.chapterIndex = 1
        controller.resume()
        #expect(await waitUntil { host.spoken.last?.text == "Two a." })
        #expect(host.extractedFromVisibleArgs == [true, true, true])
        controller.stop()
    }

    @Test func webViewTTSExtractsHighlightsAndAutoTurnsPages() async throws {
        let ch1 = Fx.xhtml("""
            <p>First <em>important</em> sentence. Second sentence on page one!</p>
            """ + Fx.paragraphs(1, 25))
        let ch2 = Fx.xhtml("<p>Chapter two begins here.</p>")
        let m = try await Harness(Fx.epub([("ch1.xhtml", ch1), ("ch2.xhtml", ch2)])).open()

        let json = try #require(await m.call("return window.__quireTTS.extract(false)"))
        let sentences = try JSONDecoder().decode(TTSChapter.self, from: Data(json.utf8)).sentences
        #expect(sentences.count > 20)
        #expect(sentences[0].text == "First important sentence.")
        #expect(sentences[1].text == "Second sentence on page one!")

        // Highlighting the last sentence turns from page 0 to the final page and notifies Swift position.
        #expect(m.position.page == 0)
        let lastIndex = sentences.count - 1
        _ = await m.call("return window.__quireTTS.highlight(i)", ["i": lastIndex])
        #expect(await waitUntil { m.position.page > 0 })
        #expect(await js(m, "return String(CSS.highlights.has('quire-tts'))") == "true")

        // Extracting with fromVisible == true starts from the visible page, skipping page 0 sentences.
        let visibleJSON = try #require(await m.call("return window.__quireTTS.extract(true)"))
        let visible = try JSONDecoder().decode(TTSChapter.self, from: Data(visibleJSON.utf8)).sentences
        #expect(!visible.isEmpty)
        #expect(visible.count < sentences.count)
        #expect(visible[0].text != "First important sentence.")

        // Clearing removes the CSS highlight.
        _ = await m.call("window.__quireTTS.clear(); return 'ok'")
        #expect(await js(m, "return String(CSS.highlights.has('quire-tts'))") == "false")
    }

    @Test func nowPlayingPublishesAndClearsLifecycle() async {
        let host = MockTTSHost(chapters: [[
            TTSSentence(index: 0, text: "First."),
            TTSSentence(index: 1, text: "Second."),
        ]])
        let controller = host.makeController()
        controller.configureNowPlaying(ReadAloudNowPlayingMetadata(title: "Dune", subtitle: "Frank Herbert"))

        await controller.start(fromVisible: false)
        #expect(host.nowPlayingUpdates.last?.metadata.title == "Dune")
        #expect(host.nowPlayingUpdates.last?.isPlaying == true)
        #expect(host.nowPlayingUpdates.last?.sentenceIndex == 0)

        await controller.nextSentence()
        #expect(host.nowPlayingUpdates.last?.sentenceIndex == 1)
        #expect(host.nowPlayingUpdates.last?.sentenceCount == 2)

        controller.pause()
        #expect(host.nowPlayingUpdates.last?.isPlaying == false)

        controller.resume()
        #expect(host.nowPlayingUpdates.last?.isPlaying == true)

        controller.stop()
        #expect(host.nowPlayingClearedCount >= 1)
    }
}

#if canImport(MediaPlayer) && os(macOS)
import AppKit
@preconcurrency import MediaPlayer

/// MediaPlayer asks for Now Playing artwork on its own background queue; build 17 trapped there
/// because the handler inherited ReadAloudController's @MainActor isolation.
@MainActor @Test func nowPlayingArtworkLoadsOffTheMainActor() async throws {
    let png = try #require(NSImage(size: NSSize(width: 4, height: 4), flipped: false) { r in
        NSColor.red.setFill(); r.fill(); return true
    }.tiffRepresentation)
    let artwork = try #require(ReadAloudController.nowPlayingArtwork(png))
    let size = await withCheckedContinuation { c in
        DispatchQueue(label: "accessQueue").async { c.resume(returning: artwork.image(at: CGSize(width: 4, height: 4))?.size) }
    }
    #expect(size == CGSize(width: 4, height: 4))
}
#endif
