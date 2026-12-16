// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import ReaderKit

@Suite struct EditionTests {
    private static let editionPapers: [ReaderSettings.Paper] = [.oatLaid, .seaGlass, .petal, .indigo, .silverleaf, .juniper]

    /// Worst contrast of `ink` against every pixel of the finished, JPEG-encoded tile (full 1024x1024, no stride).
    private func worst(_ ink: String, _ p: ReaderSettings.Paper) throws -> (ratio: Double, pixel: String) {
        let jpeg = try #require(PaperTextures.data(named: p.rawValue + ".jpg"))
        let t = try #require(PaperTextures.pixels(of: jpeg))
        #expect(t.width == 1024 && t.height == 1024)
        let lin = (0..<256).map { i -> Double in let s = Double(i) / 255; return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
        let l = { (h: String) -> Double in let c = ReaderSettings.Palette.rgb(h).map { lin[Int($0)] }; return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] }
        let li = l(ink)
        var (lo, hi, loAt, hiAt) = (2.0, -1.0, 0, 0)
        for i in stride(from: 0, to: t.rgba.count, by: 4) {
            let y = 0.2126 * lin[Int(t.rgba[i])] + 0.7152 * lin[Int(t.rgba[i + 1])] + 0.0722 * lin[Int(t.rgba[i + 2])]
            if y < lo { (lo, loAt) = (y, i) }
            if y > hi { (hi, hiAt) = (y, i) }
        }
        // Contrast against a fixed ink only falls towards the pixel luminance closest to it: the darkest or brightest pixel.
        let at = abs(lo - li) < abs(hi - li) ? loAt : hiAt
        let hex = "#" + (0..<3).map { String(format: "%02X", t.rgba[at + $0]) }.joined()
        return (ReaderSettings.Palette.contrast(ink, hex), hex)
    }

    @Test func editionPapersClearAAAForInkAndAAForRubricOnEveryPixel() throws {
        for p in Self.editionPapers {
            let ink = try #require(p.palette).foreground
            let rubric = try #require(p.rubric)
            let a = try worst(ink, p), b = try worst(rubric, p)
            print("CONTRAST \(p.rawValue) ink \(ink) min \(String(format: "%.2f", a.ratio)) at \(a.pixel); rubric \(p.rubric!) min \(String(format: "%.2f", b.ratio)) at \(b.pixel)")
            #expect(a.ratio >= 7, "\(p) ink \(a.ratio)")
            #expect(b.ratio >= 4.5, "\(p) rubric \(b.ratio)")
        }
    }

    @Test func oldSettingsDecodeWithPlainChapters() throws {
        let s = try JSONDecoder().decode(ReaderSettings.self, from: Data(#"{"paper":"laid","fontSize":22}"#.utf8))
        #expect(s.chapterStyle == .plain && s.paper == .laid && s.fontSize == 22)
        #expect(try JSONDecoder().decode(ReaderSettings.self, from: Data(#"{"chapterStyle":"nonsense"}"#.utf8)).chapterStyle == .plain)
        #expect(ReaderSettings.Paper.allCases.prefix(10).map(\.rawValue) == ["smooth", "cotton", "washi", "laid", "vellum", "stone", "felt", "linen", "suede", "obsidian"])
    }

    @Test func editionAppliesAsOneChangeAndMatchesBack() {
        for e in ReaderSettings.Edition.allCases {
            var s = ReaderSettings()
            s.fontSize = 31; s.spacing = .loose; s.margins = .wide
            s.apply(e)
            #expect(s.edition == e && s.fontSize == 31 && s.spacing == .loose && s.margins == .wide)
            s.dropCap.toggle()
            #expect(s.edition == nil)
            let again = try! JSONDecoder().decode(ReaderSettings.self, from: JSONEncoder().encode({ var t = s; t.apply(e); return t }()))
            #expect(again.edition == e)
        }
    }

    @Test func chapterStyleReachesThePageUnlessPublisherFaceAndDarkPapersStayDark() {
        var s = ReaderSettings()
        s.apply(.firstFolio)
        let json = s.scriptJSON(systemDark: false)
        #expect(json.contains(#""chapter":"calligraphy""#) && json.contains(##""rubric":"#7C3920""##))
        s.typeface = .publisher
        #expect(s.scriptJSON(systemDark: false).contains(#""chapter":"plain""#))
        s = ReaderSettings()
        #expect(s.scriptJSON(systemDark: false).contains(##""rubric":"#1D1D1F""##))
        s.matchSystem = true
        s.apply(.blueHour)
        #expect(s.effectivePaper(systemDark: true) == .indigo && s.effectivePaper(systemDark: false) == .cotton)
        #expect(ReaderSettings.Paper.indigo.palette!.isDark && ReaderSettings.Paper.juniper.palette!.isDark)
        #expect(BundledFonts.data(named: "PinyonScript-Regular.ttf") != nil)
    }
}
