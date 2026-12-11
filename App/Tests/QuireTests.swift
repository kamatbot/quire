// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import ImageIO
import LibraryCore
import SwiftUI
import Testing
import UniformTypeIdentifiers

@MainActor @Suite struct QuireTests {
    private func tempDir() -> URL {
        let url = URL.temporaryDirectory.appending(path: "QuireTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "timed out waiting for \(what)")
    }

    @Test func windowLoadsOnDemandEvictsAndFollowsChanges() async throws {
        let library = try Library(root: tempDir())
        try library.seedSyntheticBooks(2_000)
        let window = BookWindow(library: library, query: BookQuery())
        let run = Task { await window.run() }
        defer { run.cancel() }

        try await until("count") { window.count == 2_000 }
        #expect(window[1_500] == nil) // nothing fetched that no cell asked for
        window.prefetch(1_500)
        try await until("page") { window[1_500] != nil }
        let expected = try await library.books(BookQuery(), offset: 1_500, limit: 1).first
        #expect(window[1_500] == expected)

        // Scrolling through the whole library keeps only a bounded number of pages.
        for i in stride(from: 0, to: 2_000, by: BookWindow.pageSize) {
            window.prefetch(i)
            try await until("page \(i)") { window[i] != nil }
        }
        #expect(window.loadedPageCount <= BookWindow.maxPages)

        // A committed change refreshes the total and the loaded rows in place.
        let last = try #require(window[1_999])
        try await library.deleteBook(last.id)
        try await until("delete") { window.count == 1_999 }
        try await until("row refresh") { window[1_998] != nil && window[1_999] == nil }

        // Recently Added caps the total even though the query itself matches every book.
        let recent = BookWindow(library: library, query: BookQuery(sort: .dateAdded), recentOnly: true)
        let recentRun = Task { await recent.run() }
        defer { recentRun.cancel() }
        try await until("recent") { recent.hasLoaded }
        var sidebar = library.observeSidebar().makeAsyncIterator()
        let counts = try #require(try await sidebar.next())
        #expect(recent.count == counts.recentlyAdded && (700...721).contains(recent.count)) // seeded one per hour back from now
    }

    @Test func coverCacheDecodesCachesAndHonoursCancellation() async throws {
        let dir = tempDir()
        let url = dir.appending(path: "cover.png")
        let ctx = try #require(CGContext(data: nil, width: 40, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(dest))

        let cache = CoverCache(costLimit: 1 << 20)
        // A cell that scrolled away before its decode started: no work, nothing cached.
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await cache.image(for: url)
        }
        #expect(await cancelled.value == nil)
        #expect(cache.cached(url) == nil)

        let image = try #require(await cache.image(for: url))
        #expect(image.width == 40 && image.height == 60)
        #expect(cache.cached(url) === image)
        #expect(await cache.image(for: dir.appending(path: "missing.heic")) == nil)
    }

    @Test func stageGlowStaysMoody() {
        // Neon magenta, near-black and grey all land inside the clamp bands, hue kept.
        for (r, g, b) in [(1.0, 0.0, 1.0), (0.02, 0.02, 0.03), (0.5, 0.5, 0.5)] {
            let glow = Nocturne.stageGlow(Color(.sRGB, red: r, green: g, blue: b)).primary.resolve(in: EnvironmentValues())
            let (h, s, v) = Nocturne.hsb(Double(glow.red), Double(glow.green), Double(glow.blue))
            #expect((0.239...0.481).contains(s) && (0.259...0.421).contains(v), "\(r),\(g),\(b) → s \(s) b \(v)")
            if r == 1 { #expect(abs(h - 5.0 / 6) < 0.02) }
        }
        #expect(Nocturne.hsb(1, 0, 0) == (0, 1, 1))
    }
}
