// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import ImageIO
import LibraryCore
import SwiftUI
import Testing
@testable import ReaderKit

@MainActor
private final class ImmersiveMockTTSHost {
    var chapters: [[TTSSentence]]
    var chapterIndex = 0
    var lang: String? = "en"
    var naturalInstalled = false
    var highlightedIndices: [Int] = []
    var spoken: [(text: String, rate: Float, voice: String?)] = []
    var pausedCount = 0
    var resumedCount = 0
    var stoppedCount = 0
    var audioSessionActive = false

    init(chapters: [[TTSSentence]], lang: String? = "en") {
        self.chapters = chapters
        self.lang = lang
    }

    func makeController(defaults: UserDefaults? = nil) -> ReadAloudController {
        let driver = ReadAloudDriver(
            extract: { [self] _ in
                guard chapters.indices.contains(chapterIndex) else { return TTSChapter(lang: lang, sentences: []) }
                return TTSChapter(lang: lang, sentences: chapters[chapterIndex])
            },
            highlight: { [self] index in
                highlightedIndices.append(index)
                return true
            },
            spineIndex: { [self] in chapterIndex },
            clearHighlight: {},
            advanceChapter: { [self] in
                guard chapterIndex + 1 < chapters.count else { return false }
                chapterIndex += 1
                return true
            },
            speak: { [self] text, rate, voice, _ in
                spoken.append((text, rate, voice))
            },
            pause: { [self] in
                pausedCount += 1
                return true
            },
            resume: { [self] in
                resumedCount += 1
                return true
            },
            stopSpeech: { [self] in
                stoppedCount += 1
            },
            activateAudioSession: { [self] in
                audioSessionActive = true
            },
            deactivateAudioSession: { [self] in
                audioSessionActive = false
            },
            isNaturalInstalled: { [self] in
                naturalInstalled
            }
        )
        return ReadAloudController(defaults: defaults, driver: driver)
    }
}

private actor AttemptCounter {
    private var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

private enum TestImageFactory {
    static func pngData(width: Int, height: Int, draw: (CGContext, Int, Int) -> Void) -> Data {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        draw(ctx, width, height)
        let cg = ctx.makeImage()!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    static func cgImage(width: Int, height: Int, draw: (CGContext, Int, Int) -> Void) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        draw(ctx, width, height)
        return ctx.makeImage()!
    }
}

@MainActor
@Suite(.serialized)
struct ImmersiveReadingTests {
    // MARK: - 1. Read Aloud

    @Test func etaScalesWithRateAndRemainingSentences() async {
        let host = ImmersiveMockTTSHost(chapters: [[
            TTSSentence(index: 0, text: String(repeating: "a", count: 150)),
            TTSSentence(index: 1, text: String(repeating: "b", count: 150)),
            TTSSentence(index: 2, text: String(repeating: "c", count: 150)),
        ]])
        let controller = host.makeController()
        #expect(controller.estimatedRemainingSeconds == 0)

        await controller.start(fromVisible: false)
        let eta1x = controller.estimatedRemainingSeconds
        #expect(eta1x >= 25)
        #expect(ReadAloudController.formattedDuration(eta1x).contains(":"))
        #expect(controller.currentSentenceText == String(repeating: "a", count: 150))
        #expect(controller.sentenceCount == 3)

        controller.setRate(2.0)
        let eta2x = controller.estimatedRemainingSeconds
        #expect(eta2x < eta1x)
        #expect(eta2x >= 10)

        await controller.nextSentence()
        let etaAfterAdvance = controller.estimatedRemainingSeconds
        #expect(etaAfterAdvance < eta2x)

        controller.stop()
        #expect(controller.estimatedRemainingSeconds == 0)
    }

    @Test func interruptionAndRouteChangePreserveExactSentence() async {
        let host = ImmersiveMockTTSHost(chapters: [[
            TTSSentence(index: 0, text: "First line."),
            TTSSentence(index: 1, text: "Second line."),
            TTSSentence(index: 2, text: "Third line."),
        ]])
        let controller = host.makeController()
        await controller.start(fromVisible: false)
        await controller.nextSentence()
        #expect(controller.currentSentenceIndex == 1)

        // Phone call interruption begins -> pauses cleanly at index 1.
        controller.handleAudioInterruption(.began)
        #expect(controller.isPaused)
        #expect(controller.currentSentenceIndex == 1)
        #expect(controller.wasInterruptedWhilePlaying)
        #expect(controller.interruptionNotice != nil)

        // Interruption ends with .shouldResume -> auto-resumes exact sentence.
        controller.handleAudioInterruption(.ended(shouldResume: true))
        #expect(!controller.isPaused)
        #expect(controller.currentSentenceIndex == 1)
        #expect(!controller.wasInterruptedWhilePlaying)
        #expect(controller.interruptionNotice == nil)
        #expect(host.spoken.last?.text == "Second line.")

        // Interruption ends without .shouldResume -> remains paused with one-tap prompt.
        controller.handleAudioInterruption(.began)
        controller.handleAudioInterruption(.ended(shouldResume: false))
        #expect(controller.isPaused)
        #expect(controller.currentSentenceIndex == 1)
        #expect(controller.interruptionNotice != nil)

        controller.resume()
        #expect(!controller.isPaused)
        #expect(controller.interruptionNotice == nil)

        controller.handleAudioInterruption(.began)
        controller.handleAudioInterruption(.routeUnavailable)
        controller.handleAudioInterruption(.ended(shouldResume: true))
        #expect(controller.isPaused && !controller.wasInterruptedWhilePlaying)
        controller.resume()

        // Headphone / Bluetooth disconnect -> pauses at exact sentence without auto-resuming.
        controller.handleAudioInterruption(.routeUnavailable)
        #expect(controller.isPaused)
        #expect(controller.currentSentenceIndex == 1)
        #expect(!controller.wasInterruptedWhilePlaying)
        #expect(controller.interruptionNotice != nil)

        // Manual pause before an interruption must NOT auto-resume when interruption ends.
        controller.handleAudioInterruption(.began)
        controller.handleAudioInterruption(.ended(shouldResume: true))
        #expect(controller.isPaused)

        controller.stop()
    }

    @Test func realignAfterReflowPreservesActiveSentence() async {
        let host = ImmersiveMockTTSHost(chapters: [[
            TTSSentence(index: 0, text: "Opening line."),
            TTSSentence(index: 1, text: "Anchor sentence to keep."),
            TTSSentence(index: 2, text: "Trailing line."),
        ]])
        let controller = host.makeController()
        await controller.start(fromVisible: false)
        await controller.nextSentence()
        #expect(controller.currentSentenceIndex == 1)
        #expect(controller.currentSentenceText == "Anchor sentence to keep.")

        // Simulate DOM reflow where sentences before the anchor split into two segments.
        host.chapters[0] = [
            TTSSentence(index: 0, text: "Opening"),
            TTSSentence(index: 1, text: "line."),
            TTSSentence(index: 2, text: "Anchor   sentence to keep."),
            TTSSentence(index: 3, text: "Trailing line."),
        ]

        await controller.realignAfterReflow()
        #expect(controller.currentSentenceIndex == 2)
        #expect(controller.sentenceCount == 4)
        #expect(host.highlightedIndices.last == 2)

        controller.stop()
    }

    @Test func sleepTimerExpiryStopsCleanlyAtCurrentSentence() async {
        let host = ImmersiveMockTTSHost(chapters: [
            [TTSSentence(index: 0, text: "One."), TTSSentence(index: 1, text: "Two.")],
            [TTSSentence(index: 0, text: "Chapter two.")],
        ])
        let controller = host.makeController()
        controller.setSleepTimer(.minutes(15))
        await controller.start(fromVisible: false)
        await controller.nextSentence()
        #expect(controller.currentSentenceIndex == 1)

        controller.tickSleepTimer(seconds: 900)
        #expect(!controller.isActive)
        #expect(controller.sleepTimer == .off)
        #expect(controller.sleepRemainingSeconds == nil)
        #expect(controller.lastSleepStopSentenceIndex == 1)
        #expect(host.chapterIndex == 0)
    }

    @Test func naturalVoiceRetryCancelAndFallbackState() async {
        let counter = AttemptCounter()
        let voice = NaturalVoice(
            isInstalledCheck: { false },
            downloadHandler: { progress in
                let attempt = await counter.next()
                progress(0.4)
                if attempt == 1 {
                    throw NaturalVoiceError("Offline simulated failure")
                }
                try? await Task.sleep(for: .milliseconds(30))
                progress(1.0)
            },
            removeHandler: {}
        )

        #expect(NaturalVoice.downloadSizeText == "94 MB")
        #expect(voice.state == .notInstalled)

        voice.download()
        #expect(await waitUntil {
            if case .failed = voice.state { return true }
            return false
        })

        // Retry succeeds cleanly.
        voice.retry()
        #expect(await waitUntil { voice.state == .ready })
        #expect(voice.isInstalled)

        // Remove returns to notInstalled.
        voice.remove()
        #expect(voice.state == .notInstalled)

        // Cancel during in-flight download returns cleanly to notInstalled.
        let slowVoice = NaturalVoice(
            isInstalledCheck: { false },
            downloadHandler: { progress in
                progress(0.25)
                try await Task.sleep(for: .seconds(5))
            },
            removeHandler: {}
        )
        slowVoice.download()
        #expect(await waitUntil {
            if case .downloading = slowVoice.state { return true }
            return false
        })
        slowVoice.cancelDownload()
        #expect(slowVoice.state == .notInstalled)

        slowVoice.retry()
        // A late cancellation handler from the first attempt must not undo the retry.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(slowVoice.isDownloadingOrPreparing)
        slowVoice.cancelDownload()

        // Fallback notices on ReadAloudController: missing Phonon or non-English language.
        let host = ImmersiveMockTTSHost(chapters: [[TTSSentence(index: 0, text: "Hello.")]], lang: "en")
        let controller = host.makeController()
        await controller.start(fromVisible: false)
        #expect(controller.usingSystemVoiceFallback)
        #expect(controller.systemVoiceFallbackReason?.contains("94 MB") == true)

        host.naturalInstalled = true
        #expect(!controller.usingSystemVoiceFallback)
        #expect(controller.systemVoiceFallbackReason == nil)

        host.chapters = [[TTSSentence(index: 0, text: "Bonjour.")]]
        host.lang = "fr"
        await controller.start(fromVisible: false)
        #expect(controller.usingSystemVoiceFallback)
        #expect(controller.systemVoiceFallbackReason?.contains("fr") == true)
        controller.stop()
    }

    // MARK: - 2. Parallel Reading

    @Test func parallelReadingSegmentationAndRTLDirection() {
        let sample = """
        First paragraph with two sentences. Here is the second sentence.

        Second paragraph stands alone.
        """
        let segments = ParallelReadingModel.segmentChapterText(sample)
        #expect(segments.count == 2)
        #expect(segments[0].index == 0)
        #expect(segments[0].id == 0)
        #expect(!segments[0].isRevealed)
        #expect(segments[0].translatedText == nil)
        #expect(segments[1].originalText == "Second paragraph stands alone.")

        // Long paragraph without newlines splits cleanly on sentence boundaries.
        let longBlock = Array(repeating: "This is a sentence that belongs to a very long block.", count: 20).joined(separator: " ")
        let split = ParallelReadingModel.segmentChapterText(longBlock, maxParagraphCharacters: 200)
        #expect(split.count > 1)
        #expect(split.allSatisfy { $0.originalText.count <= 260 })

        #expect(ParallelReadingModel.layoutDirection(for: Locale.Language(identifier: "ar")) == .rightToLeft)
        #expect(ParallelReadingModel.layoutDirection(for: Locale.Language(identifier: "he")) == .rightToLeft)
        #expect(ParallelReadingModel.layoutDirection(for: Locale.Language(identifier: "es")) == .leftToRight)
        #expect(ParallelReadingModel.layoutDirection(for: Locale.Language(identifier: "en")) == .leftToRight)
    }

    @Test func parallelReadingOfflineAndUnsupportedPairFallbacksZeroNetwork() async {
        nonisolated(unsafe) var translatorCalls = 0

        let downloadRequiredModel = ParallelReadingModel(
            heldLocator: Locator(spineIndex: 0, progression: 0.25),
            chapterIndex: 0,
            chapterTitle: "Chapter 1",
            chapterText: "Hello world.\n\nSecond paragraph.",
            sourceLanguageCode: "en",
            targetLanguage: Locale.Language(identifier: "ja"),
            availabilityChecker: { _, _ in .downloadRequired },
            customTranslator: { texts, _, _ in
                translatorCalls += 1
                return texts
            }
        )

        let reqState = await downloadRequiredModel.prepareTranslationState()
        #expect(reqState == .downloadRequired)
        #expect(translatorCalls == 0)
        if case .unavailable(let reason) = downloadRequiredModel.status {
            #expect(reason.contains("offline") || reason.contains("System Settings"))
        } else {
            Issue.record("Expected unavailable status for downloadRequired")
        }

        let unsupportedModel = ParallelReadingModel(
            heldLocator: Locator(spineIndex: 0, progression: 0.25),
            chapterIndex: 0,
            chapterTitle: "Chapter 1",
            chapterText: "Hello world.",
            sourceLanguageCode: "en",
            targetLanguage: Locale.Language(identifier: "ar"),
            availabilityChecker: { _, _ in .unsupported },
            customTranslator: { texts, _, _ in
                translatorCalls += 1
                return texts
            }
        )
        let unsupState = await unsupportedModel.prepareTranslationState()
        #expect(unsupState == .unsupported)
        #expect(translatorCalls == 0)
        if case .unavailable = unsupportedModel.status {
        } else {
            Issue.record("Expected unavailable status for unsupported pair")
        }

        // Installed offline pair translates and toggles reveal cleanly.
        let installedModel = ParallelReadingModel(
            heldLocator: Locator(spineIndex: 0, progression: 0.25),
            chapterIndex: 0,
            chapterTitle: "Chapter 1",
            chapterText: "First.\n\nSecond.",
            sourceLanguageCode: "en",
            targetLanguage: Locale.Language(identifier: "es"),
            availabilityChecker: { _, _ in .installed },
            customTranslator: { texts, _, _ in
                texts.map { "ES: \($0)" }
            }
        )
        let okState = await installedModel.prepareTranslationState()
        #expect(okState == .installed)
        #expect(installedModel.status == .ready)
        #expect(installedModel.segments.map(\.translatedText) == ["ES: First.", "ES: Second."])
        installedModel.toggleReveal(at: 0)
        #expect(installedModel.segments[0].isRevealed)
        #expect(!installedModel.segments[1].isRevealed)
        installedModel.setRevealAllCompact(true)
        #expect(installedModel.segments.allSatisfy { $0.isRevealed })
    }

    @Test func parallelReadingPreservesHeldLocatorAndReadingState() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ParallelLocatorTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = try Library(root: dir.appending(path: "lib"))
        let epubURL = dir.appending(path: "book.epub")
        try Fx.zip(Fx.novel(), to: epubURL)
        guard case .imported(let bookId) = await library.importFiles([epubURL]).first else {
            Issue.record("Failed to import EPUB")
            return
        }

        let originalLocator = Locator(spineIndex: 1, progression: 0.42, anchor: "0/2:5")
        try await library.setReadingState(bookId, locator: originalLocator.json, progress: 0.45)

        let chapters = try await library.chapterTexts(of: bookId)
        let parallel = ParallelReadingModel(
            heldLocator: originalLocator,
            chapterIndex: originalLocator.spineIndex,
            chapterTitle: "Chapter 2",
            chapterText: chapters[originalLocator.spineIndex],
            sourceLanguageCode: "en",
            targetLanguage: Locale.Language(identifier: "fr"),
            availabilityChecker: { _, _ in .installed },
            customTranslator: { texts, _, _ in texts.map { "FR: \($0)" } }
        )

        _ = await parallel.prepareTranslationState()
        let previous = parallel.translationGeneration
        await parallel.selectTargetLanguage(Locale.Language(identifier: "de"))
        parallel.applyTranslation("stale response", at: 0, generation: previous)
        parallel.failTranslation(message: "stale failure", generation: previous)
        #expect(parallel.segments.first?.translatedText != "stale response")
        #expect(parallel.status == .ready)

        #expect(parallel.heldLocator == originalLocator)
        let savedJSON = try await library.readingLocator(of: bookId)
        let savedLocator = Locator.decode(savedJSON, spineCount: chapters.count)
        #expect(savedLocator == originalLocator)
    }

    // MARK: - 3. Native Comic View

    @Test func readerViewOpensCBZAsComicPhase() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "CBZOpenTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = try Library(root: dir.appending(path: "lib"))
        let pageData = TestImageFactory.pngData(width: 200, height: 300) { ctx, w, h in
            ctx.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        let cbzURL = dir.appending(path: "issue1.cbz")
        try Fx.zip([
            ("001.png", pageData),
            ("002.png", pageData),
            ("003.png", pageData),
            ("004.png", pageData),
        ], to: cbzURL)

        guard case .imported(let bookId) = await library.importFiles([cbzURL]).first else {
            Issue.record("Failed to import CBZ")
            return
        }

        let phase = await ReaderView.open(library: library, bookId: bookId, systemDark: false)
        guard case .comic(let model) = phase else {
            Issue.record("Expected Phase.comic for .cbz book")
            return
        }

        #expect(model.pageCount == 4)
        #expect(model.pageIndex == 0)
        await model.loadInitialPages()
        #expect(model.pageImages[0] != nil)
    }

    @Test func comicSpreadIndexingLtrAndRtl() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ComicSpreadTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = try Library(root: dir.appending(path: "lib"))
        let blank = TestImageFactory.pngData(width: 100, height: 150) { ctx, w, h in
            ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        let source = ComicPageSource(pageCount: 5) { _ in blank }
        let model = ComicReaderModel(
            library: library,
            bookId: "comic-spread",
            source: source,
            title: "Spread Test",
            savedLocator: nil,
            preference: ComicReadingPreference(bookId: "comic-spread", direction: .ltr, spreadMode: .auto)
        )

        let even = ComicReaderModel(
            library: library, bookId: "even", source: ComicPageSource(pageCount: 4) { _ in blank },
            title: "Even", savedLocator: nil,
            preference: ComicReadingPreference(bookId: "even", direction: .rtl, spreadMode: .double)
        )
        even.goNextPage()
        // Reaching the final spread finishes the book in one tap.
        #expect(even.visiblePageIndices(isWideLandscape: true) == [3, 2])
        #expect(even.progress == 1 && even.pageIndex == 3)
        even.goPreviousPage()
        #expect(even.pageIndex == 0)
        await even.flush()

        // Auto spread: portrait -> 1 page, wide landscape -> 2 pages.
        #expect(model.visiblePageIndices(isWideLandscape: false) == [0])
        #expect(model.visiblePageIndices(isWideLandscape: true) == [0, 1])

        // LTR landscape advance jumps by 2.
        model.goNextPage(isWideLandscape: true)
        #expect(model.pageIndex == 2)
        #expect(model.visiblePageIndices(isWideLandscape: true) == [2, 3])

        // Trailing edge tap goes forward in LTR.
        model.handleSideTap(isLeadingEdge: false, isWideLandscape: true)
        #expect(model.pageIndex == 4)
        #expect(model.visiblePageIndices(isWideLandscape: true) == [4])

        // Switch to RTL (Manga): page pairs reverse visual order, leading edge tap goes forward.
        model.goToPage(0)
        model.setDirection(.rtl)
        #expect(model.visiblePageIndices(isWideLandscape: true) == [1, 0])
        model.handleSideTap(isLeadingEdge: true, isWideLandscape: true)
        #expect(model.pageIndex == 2)
        #expect(model.visiblePageIndices(isWideLandscape: true) == [3, 2])
        model.handleSideTap(isLeadingEdge: false, isWideLandscape: true)
        #expect(model.pageIndex == 0)

        // Single mode overrides wide landscape.
        model.setSpreadMode(.single)
        #expect(model.visiblePageIndices(isWideLandscape: true) == [0])
    }

    @Test func comicPanelDetectionIrregularFallbackAndReversibleFocus() async throws {
        // 1. Clean 2x2 grid with white gutters and dark/textured content panels.
        let gridImage = TestImageFactory.cgImage(width: 240, height: 320) { ctx, w, h in
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            let panels = [
                CGRect(x: 16, y: 16, width: 92, height: 132),
                CGRect(x: 132, y: 16, width: 92, height: 132),
                CGRect(x: 16, y: 172, width: 92, height: 132),
                CGRect(x: 132, y: 172, width: 92, height: 132),
            ]
            for (idx, rect) in panels.enumerated() {
                ctx.setFillColor(CGColor(red: 0.15, green: 0.25, blue: 0.35, alpha: 1))
                ctx.fill(rect)
                // Add internal panel artwork variation so MAD > gutter threshold.
                ctx.setFillColor(CGColor(red: 0.85, green: 0.7, blue: 0.2 + Double(idx) * 0.1, alpha: 1))
                ctx.fill(rect.insetBy(dx: 16, dy: 20))
            }
        }

        let ltrSeg = ComicPanelDetector.detectPanels(in: gridImage, direction: .ltr)
        #expect(!ltrSeg.usedFallback)
        #expect(ltrSeg.panels.count == 4)
        #expect(ltrSeg.panels[0].x < ltrSeg.panels[1].x)
        #expect(ltrSeg.panels[0].y < ltrSeg.panels[2].y)

        let rtlSeg = ComicPanelDetector.detectPanels(in: gridImage, direction: .rtl)
        #expect(!rtlSeg.usedFallback)
        #expect(rtlSeg.panels.count == 4)
        #expect(rtlSeg.panels[0].x > rtlSeg.panels[1].x)

        // 2. Irregular / splash page without continuous gutters -> clean full-page fallback.
        let irregularImage = TestImageFactory.cgImage(width: 240, height: 320) { ctx, w, h in
            ctx.setFillColor(CGColor(red: 0.2, green: 0.25, blue: 0.3, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(CGColor(red: 0.9, green: 0.4, blue: 0.2, alpha: 1))
            ctx.move(to: CGPoint(x: 0, y: 0))
            ctx.addLine(to: CGPoint(x: w, y: h / 2))
            ctx.addLine(to: CGPoint(x: w / 2, y: h))
            ctx.closePath()
            ctx.fillPath()
        }
        let fallbackSeg = ComicPanelDetector.detectPanels(in: irregularImage, direction: .ltr)
        #expect(fallbackSeg.usedFallback)
        #expect(fallbackSeg.panels == [ComicNormalizedRect(x: 0, y: 0, width: 1, height: 1)])

        // 3. Reversible panel focus preserves exact page when toggled off.
        let dir = FileManager.default.temporaryDirectory.appending(path: "ComicPanelModelTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = try Library(root: dir.appending(path: "lib"))
        let gridPNG = TestImageFactory.pngData(width: 240, height: 320) { ctx, w, h in
            ctx.draw(gridImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let source = ComicPageSource(pageCount: 3) { _ in gridPNG }
        let model = ComicReaderModel(
            library: library,
            bookId: "comic-panels",
            source: source,
            title: "Panels",
            savedLocator: Locator(spineIndex: 1, progression: 0),
            preference: ComicReadingPreference(bookId: "comic-panels")
        )
        await model.loadInitialPages()
        #expect(model.pageIndex == 1)

        model.setPanelFocusEnabled(true)
        #expect(model.currentSegmentation.panels.count == 4)
        model.nextPanelOrPage()
        model.nextPanelOrPage()
        #expect(model.panelIndex == 2)
        #expect(model.pageIndex == 1)

        model.setPanelFocusEnabled(false)
        #expect(model.pageIndex == 1)
        #expect(model.activeCropRect == ComicNormalizedRect(x: 0, y: 0, width: 1, height: 1))
    }

    @Test func manualCropClampingBounds() {
        let overflow = ComicPanelDetector.clampCrop(ComicNormalizedRect(x: 0.85, y: 0.9, width: 0.5, height: 0.4))
        #expect(overflow.x + overflow.width <= 1.000001)
        #expect(overflow.y + overflow.height <= 1.000001)
        #expect(overflow.width == 0.5)
        #expect(overflow.height == 0.4)

        let tiny = ComicPanelDetector.clampCrop(ComicNormalizedRect(x: 0.2, y: 0.3, width: 0.01, height: 0.02))
        #expect(tiny.width >= 0.1)
        #expect(tiny.height >= 0.1)

        let nonFinite = ComicPanelDetector.clampCrop(ComicNormalizedRect(x: .nan, y: .infinity, width: .nan, height: -.infinity))
        #expect((0.0...1.0).contains(nonFinite.x))
        #expect((0.0...1.0).contains(nonFinite.y))
        #expect(nonFinite.x + nonFinite.width <= 1.000001)
        #expect(nonFinite.y + nonFinite.height <= 1.000001)
    }

    @Test func comicPreferenceAndReadingStatePersistIndependently() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ComicPersistTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = try Library(root: dir.appending(path: "lib"))
        let blank = TestImageFactory.pngData(width: 100, height: 150) { ctx, w, h in
            ctx.setFillColor(CGColor(red: 0.8, green: 0.8, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        let cbzURL = dir.appending(path: "persist.cbz")
        try Fx.zip([
            ("01.png", blank),
            ("02.png", blank),
            ("03.png", blank),
            ("04.png", blank),
        ], to: cbzURL)

        guard case .imported(let bookId) = await library.importFiles([cbzURL]).first else {
            Issue.record("Failed to import CBZ")
            return
        }

        guard case .comic(let model) = await ReaderView.open(library: library, bookId: bookId, systemDark: false) else {
            Issue.record("Expected Phase.comic")
            return
        }

        model.goToPage(2)
        model.setDirection(.rtl)
        model.setSpreadMode(.double)
        model.setPanelFocusEnabled(true)
        model.setZoomScale(2.25)
        model.setCustomCrop(ComicNormalizedRect(x: 0.15, y: 0.25, width: 0.55, height: 0.45))
        await model.flush()

        let savedLocator = Locator.decode(try await library.readingLocator(of: bookId), spineCount: 4)
        #expect(savedLocator?.spineIndex == 2)

        let savedPref = try await library.comicPreference(for: bookId)
        #expect(savedPref.direction == .rtl)
        #expect(savedPref.spreadMode == .double)
        #expect(savedPref.panelFocusEnabled)
        #expect(savedPref.zoomScale == 2.25)
        #expect(savedPref.customCrop == ComicNormalizedRect(x: 0.15, y: 0.25, width: 0.55, height: 0.45))

        // Updating comic preference alone does not disturb readingState.
        model.setDirection(.ltr)
        model.setPanelFocusEnabled(false)
        await model.flush()

        let locatorAfterPrefChange = Locator.decode(try await library.readingLocator(of: bookId), spineCount: 4)
        #expect(locatorAfterPrefChange?.spineIndex == 2)
        let prefAfter = try await library.comicPreference(for: bookId)
        #expect(prefAfter.direction == .ltr)
        #expect(!prefAfter.panelFocusEnabled)
        model.goToPage(1)
        await model.flush()
        #expect(model.customCrop == nil)
        #expect(try await library.comicPreference(for: bookId).customCrop == nil)
    }
}
