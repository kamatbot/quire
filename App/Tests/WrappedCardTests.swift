// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI
import Testing

@MainActor
@Test(arguments: WrappedCardFormat.allCases)
func wrappedImageHasReadableTitleInBothAppearances(format: WrappedCardFormat) throws {
    let books = (1...6).map { number in
        let title = "A Book From the Shelf, Volume \(number)"
        return WrappedFinishedBook(
            id: title, title: title, authors: "Writer", workKey: title, localBookId: nil,
            coverSHA: nil, completionDate: nil, datePrecision: .none, rating: nil, source: .history
        )
    }
    let report = ReadingWrappedReport(
        period: .month(year: 2026, month: 9), activeReadingSeconds: 31600,
        activeListeningSeconds: 2700, activeDays: 18, readingSessionCount: 30,
        listeningSessionCount: 1, finishedBooks: books, personality: .evaluate(
            readingSessionCount: 30, lateNightSessionCount: 25, morningSessionCount: 5,
            activeDays: 18, daysWithAtLeastTenMinutes: 12, finishedCount: 6
        )
    )
    let card = WrappedShareCard(
        report: report, format: format, includeBookTitles: true, byline: "Ada",
        quote: String(repeating: "A line worth saving. ", count: 13),
        quoteAttribution: "Author, Book", includePersonality: true
    )
    for scheme in [ColorScheme.light, .dark] {
        let renderer = ImageRenderer(content: card.environment(\.colorScheme, scheme))
        renderer.scale = 2
        renderer.isOpaque = true
        let image = try #require(renderer.nsImage)
        let data = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: data))
        #expect(bitmap.pixelsWide == 1080)
        #expect(bitmap.pixelsHigh == (format == .story ? 1920 : 1080))
        // Sample inside the title area, away from the border and the gold ornament.
        // A system-adaptive foreground previously turned dark on the dark PNG.
        let top = format == .story ? 150 : 92
        var brightSamples = 0
        for y in stride(from: top, to: top + 82, by: 4) {
            for x in stride(from: 160, to: 920, by: 4) {
                if let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   pixel.greenComponent > 0.85 {
                    brightSamples += 1
                }
            }
        }
        #expect(brightSamples > 70)
    }
}
