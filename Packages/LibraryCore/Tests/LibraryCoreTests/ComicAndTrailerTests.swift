// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Testing
@testable import LibraryCore

@Suite struct ComicAndTrailerTests {
    private func makeCBZBook(in lib: Library, pages: [(String, Data)]) async throws -> (bookId: String, fileURL: URL) {
        let url = Fixtures.tempDir().appending(path: "comic-\(UUID().uuidString).cbz")
        try Fixtures.zip(pages, to: url)
        guard case .imported(let bookId) = await lib.importFiles([url]).first else {
            throw TestFailure(description: "Failed to import test CBZ")
        }
        return (bookId, url)
    }

    @Test func cbzPageCountAndPageImageData() throws {
        let p0 = Fixtures.png(width: 100, height: 150, seed: 1)
        let p1 = Fixtures.png(width: 100, height: 150, seed: 2)
        let p2 = Fixtures.png(width: 100, height: 150, seed: 3)
        let url = Fixtures.tempDir().appending(path: "pages.cbz")
        try Fixtures.zip([
            ("pages/10.png", p2),
            ("pages/1.png", p0),
            ("pages/2.png", p1),
            ("__MACOSX/pages/1.png", Data("junk".utf8)),
        ], to: url)

        let cbz = try CBZ(url: url)
        #expect(cbz.pageCount == 3)
        #expect(try cbz.pageImageData(at: 0) == p0)
        #expect(try cbz.pageImageData(at: 1) == p1)
        #expect(try cbz.pageImageData(at: 2) == p2)

        #expect(throws: EPUBError.self) { try cbz.pageImageData(at: -1) }
        #expect(throws: EPUBError.self) { try cbz.pageImageData(at: 3) }
    }

    @Test func comicPreferencesPersistIndependentlyOfReadingState() async throws {
        let lib = try Library(root: Fixtures.tempDir())
        let (bookId, _) = try await makeCBZBook(in: lib, pages: [
            ("1.png", Fixtures.png(seed: 1)),
            ("2.png", Fixtures.png(seed: 2)),
        ])

        // Defaults before any save.
        let initial = try await lib.comicPreference(for: bookId)
        #expect(initial.bookId == bookId)
        #expect(initial.direction == .ltr)
        #expect(initial.spreadMode == .auto)
        #expect(initial.panelFocusEnabled == false)
        #expect(initial.panelIndex == 0)
        #expect(initial.zoomScale == 1.0)
        #expect(initial.customCrop == nil)

        // Set page locator & progress in readingState.
        let pageLocator = #"{"spineIndex":1,"progression":0.5}"#
        try await lib.setReadingState(bookId, locator: pageLocator, progress: 0.5)

        // Save comic preferences; readingState must remain untouched.
        let pref = ComicReadingPreference(
            bookId: bookId,
            direction: .rtl,
            spreadMode: .double,
            panelFocusEnabled: true,
            panelIndex: 4,
            zoomScale: 2.25,
            customCrop: ComicNormalizedRect(x: 0.1, y: 0.2, width: 0.5, height: 0.4)
        )
        try await lib.saveComicPreference(pref, now: Date(timeIntervalSince1970: 1_700_000_000))

        let loaded = try await lib.comicPreference(for: bookId)
        #expect(loaded.direction == .rtl)
        #expect(loaded.spreadMode == .double)
        #expect(loaded.panelFocusEnabled == true)
        #expect(loaded.panelIndex == 4)
        #expect(loaded.zoomScale == 2.25)
        #expect(loaded.customCrop == ComicNormalizedRect(x: 0.1, y: 0.2, width: 0.5, height: 0.4))
        #expect(loaded.updatedAt == 1_700_000_000)

        #expect(try await lib.readingLocator(of: bookId) == pageLocator)
        let progress = try await lib.pool.read { db in
            try Double.fetchOne(db, sql: "SELECT progress FROM readingState WHERE bookId = ?", arguments: [bookId])
        }
        #expect(progress == 0.5)

        // Moving page locator does not overwrite comic preference.
        try await lib.setReadingState(bookId, locator: #"{"spineIndex":0,"progression":0.0}"#, progress: 0.1)
        let afterPageMove = try await lib.comicPreference(for: bookId)
        #expect(afterPageMove == loaded)
    }

    @Test func trailerStoryboardOperationsAndExportValidation() throws {
        let dir = Fixtures.tempDir()
        var imageURLs: [URL] = []
        for idx in 0..<4 {
            let url = dir.appending(path: "shot-\(idx).png")
            try Fixtures.png(seed: idx).write(to: url)
            imageURLs.append(url)
        }

        let initialShots = (0..<4).map { idx in
            TrailerShot(
                id: "s-\(idx)",
                order: idx,
                assetId: "a-\(idx)",
                title: "Shot \(idx)",
                caption: "Caption for shot \(idx).",
                imageURL: imageURLs[idx],
                spoilerThreshold: Double(idx + 1) * 0.1,
                durationSeconds: 3.0
            )
        }

        let storyboard = TrailerStoryboard(
            bookId: "b1",
            bookTitle: "Dune",
            aspectRatio: .vertical9x16,
            shots: initialShots
        )
        #expect(TrailerStoryboard.targetTotalSeconds == 12.0)
        #expect(TrailerStoryboard.requiredShotCount == 4)
        #expect(!storyboard.hasUnlicensedAudio)
        #expect(TrailerAspectRatio.vertical9x16.pixelSize == (720, 1280))
        #expect(TrailerAspectRatio.square1x1.pixelSize == (720, 720))

        // Valid export at maxSpoilerProgress 0.5.
        let valid = storyboard.validateForExport(maxSpoilerProgress: 0.5)
        #expect(valid.isValid)
        #expect(valid.issues.isEmpty)

        // Pure moveShot preserves original storyboard and normalizes order.
        let reordered = storyboard.moveShot(fromIndex: 3, toIndex: 0)
        #expect(storyboard.shots.map(\.id) == ["s-0", "s-1", "s-2", "s-3"])
        #expect(reordered.shots.map(\.id) == ["s-3", "s-0", "s-1", "s-2"])
        #expect(reordered.shots.map(\.order) == [0, 1, 2, 3])

        let restricted = reordered.limited(to: 0.2)
        #expect(restricted.shots.map(\.assetId) == ["a-0", "a-1"])
        #expect(restricted.shots.map(\.order) == [0, 1])
        #expect(!restricted.validateForExport(maxSpoilerProgress: 0.2).isValid)
        var corrupt = storyboard
        corrupt.shots[1].spoilerThreshold = .nan
        #expect(!corrupt.validateForExport(maxSpoilerProgress: 1).isValid)
        #expect(corrupt.limited(to: 1).shots.count == 3)

        // Pure replaceShot catches spoiler, missing image, empty caption, and over-long caption.
        let badReplacement = TrailerShot(
            id: "s-bad",
            order: 99,
            assetId: "a-bad",
            title: "Late Twist",
            caption: "",
            imageURL: dir.appending(path: "does-not-exist.png"),
            spoilerThreshold: 0.9,
            durationSeconds: 3.0
        )
        let withBadShot = reordered.replaceShot(at: 1, with: badReplacement)
        #expect(withBadShot.shots[1].order == 1)
        let badResult = withBadShot.validateForExport(maxSpoilerProgress: 0.5)
        #expect(!badResult.isValid)
        #expect(badResult.issues.contains(.spoilerViolation(shotIndex: 1, shotTitle: "Late Twist", threshold: 0.9, limit: 0.5)))
        #expect(badResult.issues.contains(.missingImage(shotIndex: 1, shotTitle: "Late Twist")))
        #expect(badResult.issues.contains(.emptyCaption(shotIndex: 1, shotTitle: "Late Twist")))

        // Over-long caption check.
        let longShot = TrailerShot(
            id: "s-long",
            order: 0,
            assetId: "a-long",
            title: "Verbose",
            caption: String(repeating: "x", count: TrailerStoryboard.maxCaptionLength + 1),
            imageURL: imageURLs[0],
            spoilerThreshold: 0.1,
            durationSeconds: 3.0
        )
        let withLongCaption = storyboard.replaceShot(at: 0, with: longShot)
        let longResult = withLongCaption.validateForExport(maxSpoilerProgress: 1.0)
        #expect(longResult.issues.contains(.captionTooLong(
            shotIndex: 0,
            shotTitle: "Verbose",
            length: TrailerStoryboard.maxCaptionLength + 1,
            maxLength: TrailerStoryboard.maxCaptionLength
        )))

        // Pure removeShot catches shot count mismatch and total duration mismatch.
        let removed = storyboard.removeShot(at: 2)
        #expect(removed.shots.map(\.order) == [0, 1, 2])
        let removedResult = removed.validateForExport(maxSpoilerProgress: 1.0)
        #expect(removedResult.issues.contains(.invalidShotCount(actual: 3, expected: 4)))
        #expect(removedResult.issues.contains(.invalidTotalDuration(actual: 9.0, expected: 12.0)))
    }
}
