// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import ReaderKit

@MainActor
struct ReaderUXTests {
    @Test func pageLayoutMapsOntoColumnsAndPageTurn() {
        var s = ReaderSettings()
        #expect(s.pageLayout == .spread)
        s.columns = .two
        #expect(s.pageLayout == .spread) // a saved "two" shows as Spread
        s.pageLayout = .single
        #expect(s.columns == .one && s.pageLayout == .single)
        s.pageLayout = .scroll
        #expect(s.pageTurn == .scroll && s.pageLayout == .scroll && s.columns == .one)
        s.pageLayout = .single
        #expect(s.pageTurn == .curl && s.columns == .one) // leaving Scroll restores paging
        s.pageLayout = .scroll
        s.pageLayout = .spread
        #expect(s.pageTurn == .curl && s.columns == .auto)
        s.pageTurn = .instant
        s.pageLayout = .spread
        #expect(s.pageTurn == .instant) // Instant survives when not coming from Scroll
    }

    @Test func pageTurnDefaultsToCurlAndKeepsSavedChoice() throws {
        #expect(ReaderSettings().pageTurn == .curl)
        #expect(try JSONDecoder().decode(ReaderSettings.self, from: Data("{}".utf8)).pageTurn == .curl)
        let old = try JSONDecoder().decode(ReaderSettings.self, from: Data(#"{"pageTurn":"slide"}"#.utf8))
        #expect(old.pageTurn == .slide)
        #expect(old.scriptJSON(systemDark: false).contains(#""curl":false"#))
        #expect(old.scriptJSON(systemDark: false).contains(#""slide":true"#))
        #expect(ReaderSettings().scriptJSON(systemDark: false).contains(#""curl":true"#))
    }

    @Test func dropCapSettingDecodesWithFallbackAndSkipsPublisherFont() throws {
        let old = try JSONDecoder().decode(ReaderSettings.self, from: Data(#"{"theme":"sepia","fontSize":22}"#.utf8))
        #expect(old.dropCap && old.theme == .sepia && old.fontSize == 22)
        let bad = try JSONDecoder().decode(ReaderSettings.self, from: Data(#"{"dropCap":"yes"}"#.utf8))
        #expect(bad.dropCap)
        var s = ReaderSettings()
        #expect(s.scriptJSON(systemDark: false).contains(#""dropCap":true"#))
        s.typeface = .publisher
        #expect(s.scriptJSON(systemDark: false).contains(#""dropCap":false"#))
        s.typeface = .newYork
        s.dropCap = false
        #expect(s.scriptJSON(systemDark: false).contains(#""dropCap":false"#))
    }

    @Test func bookmarkToggleAddsRemovesAndSurvivesReopen() async throws {
        let h = try await Harness(Fx.novel())
        var m = try await h.open()
        await m.next(); await m.next()
        #expect(m.pageBookmarks.isEmpty)

        await m.toggleBookmark()
        #expect(m.bookmarks.count == 1)
        #expect(await waitUntil { m.pageBookmarks.count == 1 })
        let b = try #require(m.bookmarks.first)
        #expect(b.text.hasPrefix(String(m.position.text.prefix(10))) && b.text.count <= 80)
        #expect(b.locator.spineIndex == 0 && b.chapter == "Chapter 1")

        // Another page: no bookmark there; coming back, the icon state returns.
        await m.next()
        #expect(await waitUntil { m.pageBookmarks.isEmpty })
        await m.previous()
        #expect(await waitUntil { m.pageBookmarks.count == 1 })

        // Survives reopening; jumping lands on the bookmarked page.
        await m.flush()
        m = try await h.open()
        #expect(m.bookmarks.count == 0 || m.bookmarks.count == 1)
        #expect(await waitUntil { m.bookmarks.count == 1 })
        await m.go(to: m.bookmarks[0])
        #expect(m.position.page == 2)
        #expect(await waitUntil { m.pageBookmarks.count == 1 })

        await m.toggleBookmark()
        #expect(m.bookmarks.isEmpty)
        #expect(await waitUntil { m.pageBookmarks.isEmpty })
        m = try await h.open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(m.bookmarks.isEmpty)
    }

    @Test func dropCapMarksFirstRealParagraphOnly() async throws {
        let long = String(repeating: "word ", count: 40)
        let book = Fx.epub([
            ("a.xhtml", Fx.xhtml("<h1>Title</h1><p>Short.</p><p>\(long)</p>")),
            ("b.xhtml", Fx.xhtml("<h1>Title</h1><blockquote><p>\(long)</p></blockquote><p>\(long)</p>")),
            ("c.xhtml", Fx.xhtml("<p>\(long)</p><p>\(long)</p>")),
        ])
        let m = try await Harness(book).open()
        let marked = "return String(document.querySelectorAll('p.quire-dc').length) + ':' + (document.querySelector('p.quire-dc')?.textContent.slice(0, 4) ?? '')"
        #expect(await js(m, marked) == "1:word") // a short dateline after the heading is skipped; the long paragraph gets the initial
        await m.load(1, .start)
        #expect(await js(m, marked) == "1:word") // the blockquote paragraph is skipped; the next plain one is picked
        await m.load(2, .start)
        #expect(await js(m, marked) == "1:word")
        #expect(await js(m, "return String(getComputedStyle(document.querySelector('p.quire-dc'), '::first-letter').fontWeight)") == "600")
    }

    @Test func spreadGutterOnlyWithTwoColumnsAndDropCapKeepsAnchors() async throws {
        let h = try await Harness(Fx.novel())
        let m = try await h.open(size: CGSize(width: 1200, height: 800))
        let gutter = "return getComputedStyle(document.documentElement, '::after').content"
        #expect(await js(m, "return getComputedStyle(document.body).columnCount") == "2")
        #expect(await js(m, gutter) != "none")
        await m.next()
        let anchor = try #require(m.position.anchor)
        m.settings.pageLayout = .single
        await m.pushSettings()
        #expect(await js(m, gutter) == "none")
        #expect(await m.call("return String(Reader.isVisible(a))", ["a": anchor]) == "true")
        m.settings.dropCap = false
        await m.pushSettings()
        #expect(await m.call("return String(Reader.isVisible(a))", ["a": anchor]) == "true")
    }

    @Test func chapterTicksAreTopLevelStarts() async throws {
        let m = try await Harness(Fx.novel()).open()
        #expect(m.chapterTicks.count == 2) // chapters 2 and 3; the first starts at 0
        #expect(m.chapterTicks == m.chapterTicks.sorted() && m.chapterTicks.allSatisfy { $0 > 0 && $0 < 1 })
        // 500 chapters on a 228 pt track (200 pt between the insets): one tick per >= 6 pt, first and spacing kept.
        let xs = ChapterTicks.positions((1...500).map { Double($0) / 501 }, width: 228)
        #expect(xs.count <= 200 / 6 + 1 && xs.count > 20)
        #expect(zip(xs, xs.dropFirst()).allSatisfy { $1 - $0 >= 6 })
    }
}

struct PaperTests {
    @Test func paperDecodesWithFallbackAndReachesScript() throws {
        func paper(_ j: String) throws -> ReaderSettings.Paper { try JSONDecoder().decode(ReaderSettings.self, from: Data(j.utf8)).paper }
        #expect(try paper(#"{"theme":"sepia"}"#) == .smooth)
        #expect(try paper(#"{"paper":"gold"}"#) == .smooth)
        #expect(try paper(#"{"paper":"laid"}"#) == .laid)
        #expect(try paper(#"{"paper":"antique"}"#) == .vellum)
        var s = ReaderSettings()
        #expect(s.scriptJSON(systemDark: false).contains(#""paper":"smooth""#))
        s.paper = .suede
        #expect(s.scriptJSON(systemDark: false).contains(#""paper":"suede""#))
    }

    @Test func texturedPapersBringAAAColoursAndShipTheirTexture() {
        var s = ReaderSettings()
        #expect(ReaderSettings.Paper.smooth.palette == nil && PaperTextures.url(.smooth) == nil)
        for p in ReaderSettings.Paper.allCases where p != .smooth {
            let q = p.palette!
            #expect(ReaderSettings.Palette.contrast(q.foreground, q.background) >= 7, "\(p)")
            #expect(PaperTextures.data(named: p.rawValue + ".jpg") != nil, "\(p)")
            s.paper = p
            #expect(s.effectivePalette(systemDark: false) == q)
        }
        #expect(PaperTextures.data(named: "smooth.jpg") == nil)
        #expect(PaperTextures.data(named: "../reader.js") == nil)
    }

    @Test func matchSystemSwapsAPaperOfTheWrongLightness() {
        var s = ReaderSettings()
        s.matchSystem = true
        s.paper = .washi
        #expect(s.effectivePaper(systemDark: false) == .washi)
        #expect(s.effectivePaper(systemDark: true) == .obsidian)
        s.paper = .linen
        #expect(s.effectivePaper(systemDark: true) == .linen)
        #expect(s.effectivePaper(systemDark: false) == .cotton)
        s.paper = .smooth
        #expect(s.effectivePalette(systemDark: true) == s.palette(.dark))
    }
}

@Suite struct BundledFontTests {
    @Test func everyBundledTypefaceShipsBothStylesAndNothingElseIsServed() {
        for f in ReaderSettings.Typeface.allCases {
            guard let b = f.bundled else { continue }
            #expect(BundledFonts.data(named: b.file + ".ttf") != nil, "\(b.file)")
            #expect(BundledFonts.data(named: b.file + "-Italic.ttf") != nil, "\(b.file) italic")
            #expect(f.css?.hasPrefix("'Quire \(b.file)'") == true)
        }
        for bad in ["OFL-Literata.txt", "../Literata.ttf", "reader.js", "Literata", "Missing.ttf"] {
            #expect(BundledFonts.data(named: bad) == nil, "\(bad)")
        }
        var s = ReaderSettings()
        s.typeface = .literata
        #expect(s.scriptJSON(systemDark: false).contains(#""face":"Literata""#))
        s.typeface = .georgia
        #expect(s.scriptJSON(systemDark: false).contains(#""face":null"#))
    }
}
