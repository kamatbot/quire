// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import LibraryCore
import Synchronization
import Testing
import ZIPFoundation
@testable import ReaderKit

private final class GeminiTestStubProtocol: URLProtocol {
    struct StubResponse: Sendable {
        var statusCode: Int
        var body: Data
    }

    private struct Slot: Sendable {
        var handler: @Sendable (URLRequest) throws -> StubResponse
    }

    private static let slots = Mutex<[String: Slot]>([:])

    static func session(handler: @escaping @Sendable (URLRequest) throws -> StubResponse) -> URLSession {
        let id = UUID().uuidString
        slots.withLock { $0[id] = Slot(handler: handler) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GeminiTestStubProtocol.self]
        config.httpAdditionalHeaders = ["X-Gemini-Test-Stub": id]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Gemini-Test-Stub") ?? ""
        let handler = Self.slots.withLock { $0[id]?.handler }
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let reply = try handler(request)
            let response = HTTPURLResponse(
                url: url,
                statusCode: reply.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite struct WorldsAndTrailersTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ReaderKitWorldsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeLibraryWithBook(title: String = "The Fifth Season") async throws -> (Library, String, URL) {
        let root = try tempDir()
        let lib = try Library(root: root)
        let epubURL = root.appending(path: "\(UUID().uuidString).epub")
        let chapters = [
            ("ch1.xhtml", Fx.xhtml("<p>Essun walked the Ash Road toward Tirimo.</p>")),
            ("ch2.xhtml", Fx.xhtml("<p>Syenite reached Allia Harbor at dusk.</p>")),
        ]
        var entries = Fx.epub(chapters)
        // Replace dc:title with requested title.
        entries = entries.map { path, data in
            if path == "OEBPS/content.opf", let xml = String(data: data, encoding: .utf8) {
                return (path, Data(xml.replacingOccurrences(of: "Fixture Book", with: title).utf8))
            }
            return (path, data)
        }
        try Fx.zip(entries, to: epubURL)
        guard case .imported(let bookId) = await lib.importFiles([epubURL]).first else {
            throw Gemini.Failure(message: "Failed to import fixture EPUB")
        }
        return (lib, bookId, root)
    }

    private func makeShotPNG(at url: URL, r: CGFloat, g: CGFloat, b: CGFloat) throws -> URL {
        let ctx = CGContext(
            data: nil,
            width: 320,
            height: 320,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 320))
        let img = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    // MARK: - 1. SceneComposerRequest, Consent Validation & Gemini Failure Modes

    @Test func sceneComposerBlocksGenerationWithoutConsentOrAPIKeyAndDefaultsSynopsisWithoutRawPassages() async throws {
        let (lib, bookId, root) = try await makeLibraryWithBook()
        defer { try? FileManager.default.removeItem(at: root) }

        let synopsis = SceneComposerRequest.defaultSynopsis(
            title: "Tirimo Gate",
            kind: .scene,
            subjectSummary: "“Raw quoted passage should be stripped,” she whispered in the dark.",
            chapterNumber: 3
        )
        #expect(!synopsis.contains("Raw quoted passage"))
        #expect(synopsis.contains("Tirimo Gate"))
        #expect(synopsis.contains("Chapter 3"))

        let callCounter = Mutex(0)
        let countingGenerator: SceneComposerService.ImageGenerator = { _, _, _, _ in
            callCounter.withLock { $0 += 1 }
            return (Fx.png, "png")
        }

        // Missing consent -> blocked with zero generator calls.
        let noConsentRequest = SceneComposerRequest(
            bookId: bookId,
            entryKey: "tirimo-gate",
            kind: .scene,
            title: "Tirimo Gate",
            outgoingPrompt: synopsis,
            style: .storybookGouache,
            spoilerThreshold: 0.25,
            chapterIndex: 2,
            editionHash: "ed-hash-1",
            sourceLocatorJSON: #"{"spineIndex":2,"progression":0.25}"#,
            hasExplicitConsent: false
        )
        await #expect(throws: SceneComposerValidationError.missingConsent) {
            _ = try await SceneComposerService.generateAndSave(
                request: noConsentRequest,
                apiKey: "valid-key-123",
                library: lib,
                generator: countingGenerator
            )
        }
        #expect(callCounter.withLock { $0 } == 0)

        // Missing/empty API key -> rejected cleanly with zero generator calls.
        var consentedNoKey = noConsentRequest
        consentedNoKey.hasExplicitConsent = true
        for emptyKey in [nil, "", "   \n  "] as [String?] {
            await #expect(throws: SceneComposerValidationError.missingAPIKey) {
                _ = try await SceneComposerService.generateAndSave(
                    request: consentedNoKey,
                    apiKey: emptyKey,
                    library: lib,
                    generator: countingGenerator
                )
            }
        }
        #expect(callCounter.withLock { $0 } == 0)

        // With consent + key -> generates once and saves metadata in WorldArchive.
        let saved = try await SceneComposerService.generateAndSave(
            request: consentedNoKey,
            apiKey: "valid-key-123",
            library: lib,
            generator: countingGenerator
        )
        #expect(callCounter.withLock { $0 } == 1)
        #expect(saved.editionHash == "ed-hash-1")
        #expect(saved.sourceLocatorJSON == #"{"spineIndex":2,"progression":0.25}"#)
        #expect(saved.spoilerThreshold == 0.25)
        #expect(saved.generationVersion == 1)
        #expect(!saved.clearedForExport)
        #expect(saved.caption == nil) // Editing the provider prompt never opts it into an export.
        var missingReference = consentedNoKey
        missingReference.referenceAssetId = "no-longer-available"
        await #expect(throws: SceneComposerValidationError.unavailableReference) {
            _ = try await SceneComposerService.generateAndSave(
                request: missingReference, apiKey: "test", library: lib, generator: countingGenerator
            )
        }
        #expect(callCounter.withLock { $0 } == 1)
        #expect(FileManager.default.fileExists(atPath: lib.worldAssetURL(for: saved).path))
    }

    @Test func geminiClassifiesOfflineRefusalQuotaAndUnsupportedLanguage() async {
        let offlineSession = GeminiTestStubProtocol.session { _ in
            throw URLError(.notConnectedToInternet)
        }
        do {
            _ = try await Gemini.image("Quiet harbor", aspect: "4:3", key: "k1", session: offlineSession)
            Issue.record("Expected offline failure")
        } catch let failure as Gemini.Failure {
            #expect(failure.kind == .offline)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let quotaSession = GeminiTestStubProtocol.session { _ in
            let json = #"{"error":{"message":"Quota exceeded for model"}}"#
            return .init(statusCode: 429, body: Data(json.utf8))
        }
        do {
            _ = try await Gemini.image("Quiet harbor", aspect: "4:3", key: "k1", session: quotaSession)
            Issue.record("Expected quota failure")
        } catch let failure as Gemini.Failure {
            #expect(failure.kind == .quotaExceeded)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let refusalSession = GeminiTestStubProtocol.session { _ in
            let json = #"{"candidates":[{"finishReason":"SAFETY"}]}"#
            return .init(statusCode: 200, body: Data(json.utf8))
        }
        do {
            _ = try await Gemini.image("Quiet harbor", aspect: "4:3", key: "k1", session: refusalSession)
            Issue.record("Expected refusal failure")
        } catch let failure as Gemini.Failure {
            #expect(failure.kind == .refusal)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let languageSession = GeminiTestStubProtocol.session { _ in
            let json = #"{"error":{"message":"Unsupported language for prompt"}}"#
            return .init(statusCode: 400, body: Data(json.utf8))
        }
        do {
            _ = try await Gemini.image("Quiet harbor", aspect: "4:3", key: "k1", session: languageSession)
            Issue.record("Expected language failure")
        } catch let failure as Gemini.Failure {
            #expect(failure.kind == .unsupportedLanguage)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    // MARK: - 2. WorldArchive Integration (Spoiler-Safe Preservation, Stricter Cap, Actions)

    @Test func worldArchivePreservesEarlierSpoilerSafePortraitsAndStricterCapFiltersLaterAssets() async throws {
        let (lib, bookId, root) = try await makeLibraryWithBook()
        defer { try? FileManager.default.removeItem(at: root) }

        let companion = Companion(bookId: bookId, cacheRoot: root)
        let v1 = try await companion.recordWorldAsset(
            library: lib,
            entryKey: "Essun",
            kind: .portrait,
            title: "Essun",
            editionHash: "ed-a",
            sourceLocatorJSON: #"{"spineIndex":0,"progression":0.2}"#,
            spoilerThreshold: 0.15,
            chapterIndex: 0,
            imageData: Fx.png,
            fileExtension: "png",
            caption: "Schoolteacher in Tirimo."
        )
        let v2 = try await companion.recordWorldAsset(
            library: lib,
            entryKey: "Essun",
            kind: .portrait,
            title: "Essun",
            editionHash: "ed-a",
            sourceLocatorJSON: #"{"spineIndex":1,"progression":0.8}"#,
            spoilerThreshold: 0.80,
            chapterIndex: 1,
            imageData: Fx.png,
            fileExtension: "png",
            caption: "Later stone-lore portrait."
        )

        #expect(v1.generationVersion == 1)
        #expect(v2.generationVersion == 2)
        #expect(FileManager.default.fileExists(atPath: lib.worldAssetURL(for: v1).path))
        #expect(FileManager.default.fileExists(atPath: lib.worldAssetURL(for: v2).path))

        // Reading at 90% shows both in appearanceHistory and latest active v2.
        try await lib.setReadingState(bookId, locator: #"{"spineIndex":1,"progression":0.9}"#, progress: 0.90)
        let fullSnap = try await lib.worldCollectionSnapshot(bookId: bookId)
        #expect(fullSnap.appearanceHistory.map(\.id) == [v1.id, v2.id])
        #expect(fullSnap.assets.map(\.id) == [v2.id])

        // Stricter cap at 40% filters out v2 and restores spoiler-safe v1!
        let cappedSnap = try await lib.worldCollectionSnapshot(bookId: bookId, stricterLimit: 0.40)
        #expect(cappedSnap.effectiveThreshold == 0.40)
        #expect(cappedSnap.assets.map(\.id) == [v1.id])
        #expect(cappedSnap.appearanceHistory.map(\.id) == [v1.id])

        // Stay in Text archives cleanly; Remove deletes file & row.
        try await lib.deleteWorldAsset(assetId: v2.id, archiveOnly: true)
        let afterStayInText = try await lib.worldCollectionSnapshot(bookId: bookId)
        #expect(afterStayInText.assets.map(\.id) == [v1.id])
        #expect(FileManager.default.fileExists(atPath: lib.worldAssetURL(for: v2).path))

        try await lib.deleteWorldAsset(assetId: v2.id, archiveOnly: false)
        #expect(!FileManager.default.fileExists(atPath: lib.worldAssetURL(for: v2).path))
        #expect(FileManager.default.fileExists(atPath: lib.worldAssetURL(for: v1).path))
    }

    @Test @MainActor func worldGalleryAndTrailerStudioPublicInitializersAndBoundaryFormatting() async throws {
        let (lib, bookId, root) = try await makeLibraryWithBook()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(WorldGalleryFormatter.boundaryLabel(chapterIndex: 0, progress: 0.124) == "As of Chapter 1 · 12%")
        #expect(WorldGalleryFormatter.boundaryLabel(chapterIndex: 4, progress: 1.0) == "As of Chapter 5 · 100%")

        let gallery = BookWorldGalleryView(library: lib, bookId: bookId, title: "The Fifth Season")
        let studio = BookTrailerStudioView(library: lib, bookId: bookId, title: "The Fifth Season")
        _ = (gallery.body, studio.body)
    }

    // MARK: - 3. TrailerVideoExporter H.264 Export (9:16, 1:1) & Cancellation Cleanup

    @Test func trailerVideoExporterRendersValidSilent12SecondH264ForBothAspects() async throws {
        let workDir = try tempDir()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let shotColors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.8, 0.2, 0.2),
            (0.2, 0.7, 0.3),
            (0.2, 0.4, 0.8),
            (0.8, 0.6, 0.2),
        ]
        var shots: [TrailerShot] = []
        for (idx, c) in shotColors.enumerated() {
            let imgURL = try makeShotPNG(at: workDir.appending(path: "shot-\(idx).png"), r: c.0, g: c.1, b: c.2)
            shots.append(TrailerShot(
                order: idx,
                assetId: "asset-\(idx)",
                title: "Shot \(idx + 1)",
                caption: "Chapter \(idx + 1) moment in the Stillness.",
                imageURL: imgURL,
                spoilerThreshold: 0.1 * Double(idx + 1),
                durationSeconds: 3.0
            ))
        }

        shots[0].imageURL = try TrailerVideoExporter.generateTitleStill(
            title: "A Lighthouse Beyond the Northern Sea", subtitle: "A voyage in winter",
            seed: 0, to: workDir.appending(path: "title.png")
        )
        shots[0].assetId = "title-still-0"
        shots[0].caption = "A letter washed ashore before dawn. By nightfall the last ship had vanished, leaving its lantern burning on the pier."
        let exporter = TrailerVideoExporter()
        for aspect in [TrailerAspectRatio.vertical9x16, TrailerAspectRatio.square1x1] {
            let board = TrailerStoryboard(
                bookId: "b1",
                bookTitle: "A Lighthouse Beyond the Northern Sea",
                aspectRatio: aspect,
                shots: shots
            )
            let preview = try TrailerVideoExporter.renderFrame(storyboard: board, index: 0)
            #expect(preview.width == aspect.width && preview.height == aspect.height)
            let dest = workDir.appending(path: "out-\(aspect == .vertical9x16 ? "9x16" : "1x1").mp4")
            let progressSeen = Mutex<[Double]>([])
            let exportedURL = try await exporter.export(
                storyboard: board,
                maxSpoilerProgress: 0.8,
                to: dest,
                temporaryDirectory: workDir
            ) { pct in
                progressSeen.withLock { $0.append(pct) }
            }

            #expect(exportedURL == dest)
            #expect(FileManager.default.fileExists(atPath: exportedURL.path))
            let values = progressSeen.withLock { $0 }
            #expect(values.first == 0.0)
            #expect(values.last == 1.0)

            let asset = AVURLAsset(url: exportedURL)
            let duration = try await asset.load(.duration)
            #expect(abs(duration.seconds - 12.0) <= 0.1)

            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            #expect(videoTracks.count == 1)
            #expect(audioTracks.isEmpty)

            let track = try #require(videoTracks.first)
            let naturalSize = try await track.load(.naturalSize)
            #expect(Int(naturalSize.width.rounded()) == aspect.width)
            #expect(Int(naturalSize.height.rounded()) == aspect.height)

            let descriptions = try await track.load(.formatDescriptions)
            let formatDesc = try #require(descriptions.first)
            let subType = CMFormatDescriptionGetMediaSubType(formatDesc)
            #expect(subType == kCMVideoCodecType_H264)
        }
    }

    @Test func trailerVideoExporterChecksDiskSpaceAndRemovesTempFileOnCancellation() async throws {
        let workDir = try tempDir()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cancelTempDir = workDir.appending(path: "cancel-tmp", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cancelTempDir, withIntermediateDirectories: true)

        var shots: [TrailerShot] = []
        for idx in 0..<4 {
            let imgURL = try makeShotPNG(at: workDir.appending(path: "cancel-shot-\(idx).png"), r: 0.3, g: 0.4, b: 0.5)
            shots.append(TrailerShot(
                order: idx,
                assetId: "c-\(idx)",
                title: "Shot \(idx)",
                caption: "Spoiler-safe scene \(idx).",
                imageURL: imgURL,
                spoilerThreshold: 0.1,
                durationSeconds: 3.0
            ))
        }
        let board = TrailerStoryboard(
            bookId: "b-cancel",
            bookTitle: "Obelisk Gate",
            aspectRatio: .square1x1,
            shots: shots
        )
        let exporter = TrailerVideoExporter()

        // Impossibly huge minimumFreeBytes triggers disk space failure before writing.
        await #expect(throws: TrailerExportError.self) {
            _ = try await exporter.export(
                storyboard: board,
                maxSpoilerProgress: 1.0,
                temporaryDirectory: cancelTempDir,
                minimumFreeBytes: Int64.max / 2
            )
        }

        // Cancel mid-export and verify zero partial/temporary .mp4 files remain.
        let taskRef = Mutex<Task<URL, Error>?>(nil)
        let task = Task {
            try await exporter.export(
                storyboard: board,
                maxSpoilerProgress: 1.0,
                temporaryDirectory: cancelTempDir
            ) { pct in
                if pct > 0.05 {
                    taskRef.withLock { $0?.cancel() }
                }
            }
        }
        taskRef.withLock { $0 = task }

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: cancelTempDir.path)
        #expect(leftovers.isEmpty)
    }

    @Test func clearedExportFromWorldGalleryFlowExcludesSpoilersNotesAndEbooksAndTitleStillsExport() async throws {
        let (lib, bookId, root) = try await makeLibraryWithBook()
        defer { try? FileManager.default.removeItem(at: root) }

        try await lib.setReadingState(bookId, locator: #"{"spineIndex":1,"progression":0.5}"#, progress: 0.50)

        let early = try await lib.saveWorldAsset(
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "tirimo",
            kind: .place,
            title: "Tirimo",
            spoilerThreshold: 0.15,
            chapterIndex: 0,
            imageData: Fx.png,
            caption: "Quiet mountain comm.",
            clearedForExport: true
        )
        let later = try await lib.saveWorldAsset(
            bookId: bookId,
            editionHash: "ed-1",
            entryKey: "castrima",
            kind: .place,
            title: "CastrimaSpoiler",
            spoilerThreshold: 0.85,
            chapterIndex: 1,
            imageData: Fx.png,
            caption: "Late book spoiler.",
            clearedForExport: true
        )
        try await lib.setReview(bookId: bookId, rating: 5, note: "PRIVATE_REVIEW_SHOULD_NEVER_EXPORT")

        let exportDir = root.appending(path: "ExportOut", directoryHint: .isDirectory)
        let result = try await lib.exportClearedWorldCollection(
            bookId: bookId,
            toDirectory: exportDir,
            stricterLimit: 0.40,
            includeFinishedEdition: true // unfinished book: must NOT unlock later
        )
        #expect(result.exportedAssetCount == 1)
        #expect(result.manifest.assets.map(\.id) == [early.id])
        let html = try String(contentsOf: result.indexHTMLURL, encoding: .utf8)
        let json = try String(contentsOf: result.manifestURL, encoding: .utf8)
        #expect(!html.contains(later.title) && !json.contains(later.title))
        #expect(!html.contains("PRIVATE_REVIEW_SHOULD_NEVER_EXPORT") && !json.contains("PRIVATE_REVIEW_SHOULD_NEVER_EXPORT"))

        // Generated title stills work as valid 4-shot storyboard inputs and reject spoiler violations.
        let stillsDir = root.appending(path: "TitleStills", directoryHint: .isDirectory)
        var titleShots: [TrailerShot] = []
        for idx in 0..<4 {
            let url = try TrailerVideoExporter.generateTitleStill(
                title: "The Fifth Season",
                subtitle: "Chapter \(idx + 1)",
                seed: idx,
                to: stillsDir.appending(path: "title-\(idx).png")
            )
            titleShots.append(TrailerShot(
                order: idx,
                assetId: "title-\(idx)",
                title: "Card \(idx + 1)",
                caption: "Title card \(idx + 1)",
                imageURL: url,
                spoilerThreshold: idx == 3 ? 0.90 : 0.10,
                durationSeconds: 3.0
            ))
        }
        let violatingBoard = TrailerStoryboard(bookId: bookId, bookTitle: "The Fifth Season", aspectRatio: .vertical9x16, shots: titleShots)
        let exporter = TrailerVideoExporter()
        await #expect(throws: TrailerExportError.self) {
            _ = try await exporter.export(storyboard: violatingBoard, maxSpoilerProgress: 0.50, temporaryDirectory: stillsDir)
        }
    }
}
