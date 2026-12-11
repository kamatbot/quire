// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreText
import Foundation
import SwiftUI

/// Global reading settings, persisted as JSON in UserDefaults and applied live through reader.js.
struct ReaderSettings: Codable, Equatable {
    enum Theme: String, Codable, CaseIterable, Identifiable {
        case white, sepia, gray, dark, black, custom
        var id: Self { self }
        var name: String { rawValue.capitalized }
    }

    /// Page surface. Every paper but `smooth` is a photographed, seamless texture (`Papers/<rawValue>.jpg`, served to
    /// the page as `quire://paper/<rawValue>.jpg`) that brings its own colour and ink, replacing the theme's.
    enum Paper: String, Codable, CaseIterable, Identifiable {
        case smooth, cotton, washi, laid, vellum, stone, felt, linen, suede, obsidian
        var id: Self { self }
        var name: String {
            switch self {
            case .smooth: "Smooth"
            case .cotton: "Cotton Rag"
            case .washi: "Washi"
            case .laid: "Laid Folio"
            case .vellum: "Antique Vellum"
            case .stone: "Nordic Stone"
            case .felt: "Charcoal Felt"
            case .linen: "Midnight Linen"
            case .suede: "Espresso Suede"
            case .obsidian: "Obsidian"
            }
        }
        var blurb: String {
            switch self {
            case .smooth: "Flat theme colour, no texture."
            case .cotton: "Bright cream cotton rag."
            case .washi: "Japanese washi with long visible fibres."
            case .laid: "Ivory laid paper with fine ribbing and chain lines."
            case .vellum: "Warm, aged antique vellum."
            case .stone: "Cool grey stone paper, matte."
            case .felt: "Dark charcoal cotton felt."
            case .linen: "Deep navy linen weave."
            case .suede: "Dark brown archival suede."
            case .obsidian: "Near-black fine grain."
            }
        }
        /// The texture's own colours: its average colour as background, ink with WCAG AAA (7:1) against every part
        /// of the texture. Links take the ink (they stay underlined). Nil for `smooth`, which uses the theme.
        var palette: Palette? {
            let c: (String, String)? = switch self {
            case .smooth: nil
            case .cotton: ("#EFEBE0", "#1E1B18")
            case .washi: ("#EDE7D8", "#211E1A")
            case .laid: ("#EDE6D8", "#221E19")
            case .vellum: ("#E5DBC6", "#2A2118")
            case .stone: ("#E2E2DD", "#1C1D1F")
            case .felt: ("#272828", "#E6E2DA")
            case .linen: ("#1C2127", "#DCE3EE")
            case .suede: ("#362C24", "#EADFD1")
            case .obsidian: ("#161617", "#DEDAD2")
            }
            return c.map { Palette(background: $0.0, foreground: $0.1, link: $0.1) }
        }
    }

    /// Resolved colours of a theme (`#RRGGBB`, validated).
    struct Palette: Equatable {
        var background, foreground, link: String
        /// Dark background: picks dark chrome and drives "Match system".
        var isDark: Bool {
            let v = UInt32(background.dropFirst(), radix: 16) ?? 0
            let c = [v >> 16, v >> 8, v].map { Double($0 & 0xFF) / 255 }
            return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] < 0.5
        }
        var color: Color { Color(hex: background) }

        static func rgb(_ hex: String) -> [Double] {
            let v = UInt32(hex.dropFirst(), radix: 16) ?? 0
            return [v >> 16, v >> 8, v].map { Double($0 & 0xFF) }
        }
        static func mix(_ a: String, _ b: String, _ t: Double) -> String {
            "#" + zip(rgb(a), rgb(b)).map { String(format: "%02X", Int(($0 + ($1 - $0) * t).rounded())) }.joined()
        }
        /// WCAG 2 contrast ratio between two `#RRGGBB` colours.
        static func contrast(_ a: String, _ b: String) -> Double {
            func lum(_ h: String) -> Double {
                let c = rgb(h).map { v -> Double in let s = v / 255; return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
                return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
            }
            let (x, y) = (lum(a), lum(b))
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
    }

    enum TapZones: String, Codable, CaseIterable, Identifiable {
        case rightForward, leftForward, bothForward
        var id: Self { self }
        var name: String {
            switch self {
            case .rightForward: "Right side"
            case .leftForward: "Left side"
            case .bothForward: "Both sides"
            }
        }
    }

    enum Typeface: String, Codable, CaseIterable, Identifiable {
        case publisher, newYork, literata, ebGaramond, sourceSerif, newsreader, charter, iowan, athelas, georgia, palatino,
             seravek, atkinson, sanFrancisco
        var id: Self { self }
        var name: String {
            switch self {
            case .publisher: "Original"
            case .newYork: "New York"
            case .literata: "Literata"
            case .ebGaramond: "EB Garamond"
            case .sourceSerif: "Source Serif"
            case .newsreader: "Newsreader"
            case .charter: "Charter"
            case .iowan: "Iowan"
            case .athelas: "Athelas"
            case .georgia: "Georgia"
            case .palatino: "Palatino"
            case .seravek: "Seravek"
            case .atkinson: "Atkinson Hyperlegible"
            case .sanFrancisco: "San Francisco"
            }
        }
        /// Fonts shipped in the package (OFL, `Fonts/`): family name and file stem (`<stem>.ttf`, `<stem>-Italic.ttf`).
        var bundled: (family: String, file: String)? {
            switch self {
            case .literata: ("Literata", "Literata")
            case .ebGaramond: ("EB Garamond", "EBGaramond")
            case .sourceSerif: ("Source Serif 4", "SourceSerif4")
            case .newsreader: ("Newsreader", "Newsreader")
            case .atkinson: ("Atkinson Hyperlegible Next", "AtkinsonHyperlegibleNext")
            default: nil
            }
        }
        /// CSS font-family; nil keeps the publisher's fonts. System ones ship with macOS; bundled ones
        /// use a private family name (reader.js declares it), so a book's own font of the same name never wins.
        var css: String? {
            if let b = bundled { return "'Quire \(b.file)', Georgia, serif" }
            switch self {
            case .newYork: return "ui-serif, 'New York', Georgia, serif"
            case .charter: return "Charter, Georgia, serif"
            case .iowan: return "'Iowan Old Style', Georgia, serif"
            case .athelas: return "Athelas, Georgia, serif"
            case .georgia: return "Georgia, serif"
            case .palatino: return "Palatino, 'Palatino Linotype', serif"
            case .seravek: return "Seravek, system-ui, sans-serif"
            case .sanFrancisco: return "system-ui, -apple-system, sans-serif"
            default: return nil
            }
        }
        /// The same face in SwiftUI (settings previews, the companion's answers).
        func font(size: CGFloat) -> Font {
            switch self {
            case .publisher, .newYork: return .system(size: size, design: .serif)
            case .sanFrancisco: return .system(size: size)
            case .iowan: return .custom("Iowan Old Style", size: size)
            default:
                if bundled != nil { BundledFonts.register() }
                return .custom(bundled?.family ?? name, size: size)
            }
        }
    }

    enum Spacing: String, Codable, CaseIterable, Identifiable {
        case tight, normal, loose
        var id: Self { self }
        var lineHeight: Double { [1.3, 1.5, 1.8][Self.allCases.firstIndex(of: self)!] }
    }

    /// Paragraph first-line indent and the gap between paragraphs. `book` leaves the publisher's styling alone.
    enum ParagraphStyle: String, Codable, CaseIterable, Identifiable {
        case book, none, small, large
        var id: Self { self }
        /// In em; nil for `book`.
        var indent: Double? { [nil, 0, 1, 2][Self.allCases.firstIndex(of: self)!] }
        var spacing: Double? { [nil, 0, 0.5, 1][Self.allCases.firstIndex(of: self)!] }
    }

    enum Margins: String, Codable, CaseIterable, Identifiable {
        case narrow, normal, wide
        var id: Self { self }
        var points: Double { [20, 48, 96][Self.allCases.firstIndex(of: self)!] }
    }

    enum Columns: String, Codable, CaseIterable, Identifiable {
        case one, two, auto
        var id: Self { self }
    }

    enum PageTurn: String, Codable, CaseIterable, Identifiable {
        case curl, slide, scroll, instant
        var id: Self { self }
    }

    static let fontSizes = 12.0...72.0

    var theme = Theme.white
    var paper = Paper.smooth
    var matchSystem = false
    var typeface = Typeface.newYork
    var fontSize = 19.0
    var spacing = Spacing.normal
    var margins = Margins.normal
    var indent = ParagraphStyle.book
    var paragraphSpacing = ParagraphStyle.book
    var columns = Columns.auto
    var justify = true
    /// Three-line initial on the first paragraph of each chapter; never with the publisher's own typeface.
    var dropCap = true
    var hyphenate = true
    var pageTurn = PageTurn.curl
    var tapZones = TapZones.rightForward
    static let defaultCustomBackground = "#FBF8F1", defaultCustomText = "#2B2B2B"
    var customBackground = defaultCustomBackground
    var customText = defaultCustomText

    func palette(_ t: Theme) -> Palette {
        switch t {
        case .white: Palette(background: "#FFFFFF", foreground: "#1D1D1F", link: "#0A6CFF")
        case .sepia: Palette(background: "#F4ECD8", foreground: "#3B2F1E", link: "#8A4B12")
        case .gray: Palette(background: "#D8D9DD", foreground: "#1D1D1F", link: "#0A57CC")
        case .dark: Palette(background: "#1C1C1E", foreground: "#E5E5EA", link: "#5AA2FF")
        case .black: Palette(background: "#000000", foreground: "#C7C7CC", link: "#4C8FE0")
        // Links take the text colour: always readable on a background the user picked (links stay underlined).
        case .custom: Palette(background: customBackground, foreground: customText, link: customText)
        }
    }

    /// "Match system": dark system → keep a dark choice or use Dark; light system → keep a light choice or use White.
    func effectiveTheme(systemDark: Bool) -> Theme {
        guard matchSystem else { return theme }
        let dark = palette(theme).isDark
        if systemDark { return dark ? theme : .dark }
        return dark ? .white : theme
    }

    /// "Match system" for textured papers, same rule: keep one of the right lightness, else Obsidian (dark) / Cotton Rag.
    func effectivePaper(systemDark: Bool) -> Paper {
        guard matchSystem, let p = paper.palette, p.isDark != systemDark else { return paper }
        return systemDark ? .obsidian : .cotton
    }

    func effectivePalette(systemDark: Bool) -> Palette {
        effectivePaper(systemDark: systemDark).palette ?? palette(effectiveTheme(systemDark: systemDark))
    }

    /// `#RRGGBB` (uppercased) or nil. Custom colours end up inside CSS, so nothing else gets through.
    static func validHex(_ s: String) -> String? {
        s.count == 7 && s.first == "#" && s.dropFirst().allSatisfy({ "0123456789abcdefABCDEF".contains($0) }) ? s.uppercased() : nil
    }

    /// Settings object consumed by reader.js (`window.__quireSettings`).
    func scriptJSON(systemDark: Bool, comic: Bool = false) -> String {
        let t = effectivePalette(systemDark: systemDark)
        let obj: [String: Any] = [
            "paper": effectivePaper(systemDark: systemDark).rawValue, "bg": t.background, "fg": t.foreground, "link": t.link, "tap": tapZones.rawValue,
            "font": typeface.css ?? NSNull(), "face": typeface.bundled?.file ?? NSNull(), "size": fontSize, "lineHeight": spacing.lineHeight,
            "justify": justify, "hyphens": hyphenate, "dropCap": dropCap && typeface != .publisher, "dark": t.isDark,
            "indent": indent.indent ?? NSNull(), "paraSpacing": paragraphSpacing.spacing ?? NSNull(),
            "columns": comic ? "1" : ["one": "1", "two": "2", "auto": "auto"][columns.rawValue]!, // comics: one page per screen
            "mode": pageTurn == .scroll ? "scroll" : "paged", "slide": pageTurn == .slide, "curl": pageTurn == .curl,
            "mx": comic ? 0 : margins.points, "my": comic ? 0 : 52,
        ]
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// The Aa panel's "Page layout", mapped onto `columns` and `pageTurn` (nothing extra is persisted).
    enum PageLayout: String, CaseIterable, Identifiable {
        case spread, single, scroll
        var id: Self { self }
    }

    var pageLayout: PageLayout {
        get { pageTurn == .scroll ? .scroll : columns == .one ? .single : .spread }
        set {
            if newValue == .scroll { pageTurn = .scroll; return }
            columns = newValue == .single ? .one : .auto
            if pageTurn == .scroll { pageTurn = .curl }
        }
    }

    static let defaultsKey = "ReaderKit.settings"

    static func load(from defaults: UserDefaults) -> ReaderSettings {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? ReaderSettings()
    }

    func save(to defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey)
    }
}

extension ReaderSettings {
    /// Persisted data: each field falls back to its default when missing (older versions) or malformed.
    init(from decoder: any Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        theme = v(.theme, theme)
        let paperName: String = v(.paper, "") // "antique" was the procedural forerunner of Antique Vellum
        paper = Paper(rawValue: paperName == "antique" ? "vellum" : paperName) ?? paper
        matchSystem = v(.matchSystem, matchSystem)
        typeface = v(.typeface, typeface)
        fontSize = min(max(v(.fontSize, fontSize), Self.fontSizes.lowerBound), Self.fontSizes.upperBound)
        spacing = v(.spacing, spacing)
        margins = v(.margins, margins)
        indent = v(.indent, indent)
        paragraphSpacing = v(.paragraphSpacing, paragraphSpacing)
        columns = v(.columns, columns)
        justify = v(.justify, justify)
        dropCap = v(.dropCap, dropCap)
        hyphenate = v(.hyphenate, hyphenate)
        pageTurn = v(.pageTurn, pageTurn)
        tapZones = v(.tapZones, tapZones)
        customBackground = Self.validHex(v(.customBackground, "")) ?? customBackground
        customText = Self.validHex(v(.customText, "")) ?? customText
    }
}

/// Registers the bundled fonts with this process once, for SwiftUI. (The page gets them from `quire://font/`: the
/// web content process can't see fonts registered here.)
enum BundledFonts {
    nonisolated(unsafe) private static var done = false
    static func register() {
        guard !done else { return }
        done = true
        let urls = ReaderSettings.Typeface.allCases.compactMap(\.bundled).flatMap { b in
            [b.file, b.file + "-Italic"].compactMap { Bundle.module.url(forResource: $0, withExtension: "ttf", subdirectory: "Fonts") }
        }
        CTFontManagerRegisterFontURLs(urls as CFArray, .process, true, nil)
    }

    /// `Literata.ttf` / `Literata-Italic.ttf` for `quire://font/<name>`, only for the shipped files.
    static func data(named name: String) -> Data? {
        let stems = ReaderSettings.Typeface.allCases.compactMap(\.bundled?.file).flatMap { [$0, $0 + "-Italic"] }
        guard name.hasSuffix(".ttf"), stems.contains(String(name.dropLast(4))),
              let url = Bundle.module.url(forResource: String(name.dropLast(4)), withExtension: "ttf", subdirectory: "Fonts")
        else { return nil }
        return try? Data(contentsOf: url)
    }
}

/// The paper textures for `quire://paper/<name>.jpg` (only the shipped ones) and for the paper swatches.
enum PaperTextures {
    static func url(_ p: ReaderSettings.Paper) -> URL? {
        p == .smooth ? nil : Bundle.module.url(forResource: p.rawValue, withExtension: "jpg", subdirectory: "Papers")
    }

    static func data(named name: String) -> Data? {
        guard name.hasSuffix(".jpg"), let p = ReaderSettings.Paper(rawValue: String(name.dropLast(4))), let u = url(p) else { return nil }
        return try? Data(contentsOf: u)
    }
}

extension Color {
    init(hex: String) {
        let v = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    /// `#RRGGBB` in sRGB; wide-gamut picks are clamped.
    var hex: String {
        let r = resolve(in: EnvironmentValues())
        return "#" + [r.red, r.green, r.blue].map { String(format: "%02X", Int((min(max(Double($0), 0), 1) * 255).rounded())) }.joined()
    }
}
