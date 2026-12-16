// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreText
import Foundation
import ImageIO
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

/// Global reading settings, persisted as JSON in UserDefaults and applied live through reader.js.
struct ReaderSettings: Codable, Equatable {
    enum Theme: String, Codable, CaseIterable, Identifiable {
        case white, sepia, gray, dark, black, custom
        var id: Self { self }
        var name: String { rawValue.capitalized }
    }

    /// Page surface. Every paper but `smooth` is a photographed, seamless texture (`Papers/<scan>.jpg`) that brings its
    /// own colour and ink, replacing the theme's. The page gets it as `quire://paper/<rawValue>.jpg`: the raw scan for
    /// the original papers, a finished tile (scan filtered and blended onto the paper's ground) for the edition papers.
    enum Paper: String, Codable, CaseIterable, Identifiable {
        case smooth, cotton, washi, laid, vellum, stone, felt, linen, suede, obsidian
        // Edition papers: listed after the originals so the picker's existing order doesn't move.
        case oatLaid, seaGlass, petal, indigo, silverleaf, juniper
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
            case .oatLaid: "Oat Laid"
            case .seaGlass: "Sea Glass"
            case .petal: "Petal"
            case .indigo: "Indigo"
            case .silverleaf: "Silverleaf"
            case .juniper: "Juniper"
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
            case .oatLaid: "Warm oat laid paper, ribbed."
            case .seaGlass: "Pale sea-green washi fibres."
            case .petal: "Blush cotton."
            case .indigo: "Deep indigo linen weave."
            case .silverleaf: "Cool silver-blue matte stone."
            case .juniper: "Deep green suede."
            }
        }
        /// File stem of the scan in `Papers/`.
        var scan: String {
            switch self {
            case .oatLaid: "laid"
            case .seaGlass: "washi"
            case .petal: "cotton"
            case .indigo: "linen"
            case .silverleaf: "stone"
            case .juniper: "suede"
            default: rawValue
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
            case .oatLaid: ("#F5E7C9", "#302017")
            case .seaGlass: ("#DFEBDE", "#112D2A")
            case .petal: ("#FAE0D7", "#382127")
            case .indigo: ("#172642", "#EAE7D9")
            case .silverleaf: ("#E3E9ED", "#162333")
            case .juniper: ("#162F29", "#F1E9D4")
            }
            return c.map { Palette(background: $0.0, foreground: $0.1, link: $0.1) }
        }
        /// The engraved motif on a decorated chapter's plate (reader.js draws it).
        var ornament: String {
            switch self {
            case .oatLaid, .laid, .vellum, .smooth: "compass"
            case .seaGlass, .silverleaf, .washi, .stone, .linen: "sun"
            case .petal, .cotton: "rose"
            case .indigo, .obsidian: "moon"
            case .juniper, .felt, .suede: "sprig"
            }
        }

        /// Display ink (chapter labels), at least 4.5:1 against the paper. Nil for `smooth`: the theme's text colour.
        var rubric: String? {
            switch self {
            case .smooth: nil
            case .cotton, .washi, .laid: "#674728"
            case .vellum: "#6E4121"
            case .stone: "#374962"
            case .felt: "#E8CDB1"
            case .linen: "#BFCFE9"
            case .suede: "#EACBAA"
            case .obsidian: "#DCC8AB"
            case .oatLaid: "#7C3920"
            case .seaGlass: "#164E45"
            case .petal: "#783742"
            case .indigo: "#EEBF7F"
            case .silverleaf: "#284F71"
            case .juniper: "#E2C48A"
            }
        }

        enum Filter { case gray, brightness(Double), contrast(Double) }
        // ponytail: Juniper's depth is .23 (recipe: .47): no ink reaches 7:1 against its brightest fibres at .47. Ink and rubric stay as designed.
        /// How an edition paper's finished tile is made from its scan: filters in order, blended (multiply, or screen)
        /// onto the ground at `depth`. Nil for the originals, which are served as scanned.
        var recipe: (screen: Bool, depth: Double, filters: [Filter])? {
            switch self {
            case .oatLaid: (false, 0.72, [.brightness(0.812), .contrast(1.85)])
            case .seaGlass: (false, 0.7, [.gray, .brightness(0.80), .contrast(2)])
            case .petal: (false, 0.72, [.gray, .brightness(0.73), .contrast(2.4)])
            case .indigo: (true, 0.59, [.gray, .contrast(1.2)])
            case .silverleaf: (false, 0.62, [.gray, .brightness(0.86), .contrast(1.55)])
            case .juniper: (true, 0.23, [.gray, .contrast(1.32)])
            default: nil
            }
        }
    }

    /// How a chapter's short title label is set; `plain` leaves the publisher's heading alone.
    enum ChapterStyle: String, Codable, CaseIterable, Identifiable {
        case plain, italic, roman, calligraphy
        var id: Self { self }
        var name: String { self == .calligraphy ? "Script" : rawValue.capitalized }
    }

    /// A paper, typeface, chapter style and drop cap chosen together. Not stored: `ReaderSettings.edition` is derived.
    enum Edition: String, CaseIterable, Identifiable {
        case firstFolio, tidepool, rosewater, blueHour, daybreak, evergreen
        var id: Self { self }
        var name: String {
            switch self {
            case .firstFolio: "First Folio"
            case .tidepool: "Tidepool"
            case .rosewater: "Rosewater"
            case .blueHour: "Blue Hour"
            case .daybreak: "Daybreak"
            case .evergreen: "Evergreen"
            }
        }
        var blurb: String {
            switch self {
            case .firstFolio: "A warm ribbed sheet, oxblood ink and a calligraphic chapter title."
            case .tidepool: "Sea-green fibres, teal ink and a loose italic chapter line."
            case .rosewater: "Blush cotton and a fine-nib chapter title."
            case .blueHour: "An indigo weave, moonlit type and gold capitals."
            case .daybreak: "Cool matte paper, open letterforms and a quiet chapter opening."
            case .evergreen: "Deep green suede, bone ink and brass capitals."
            }
        }
        var paper: Paper {
            switch self {
            case .firstFolio: .oatLaid
            case .tidepool: .seaGlass
            case .rosewater: .petal
            case .blueHour: .indigo
            case .daybreak: .silverleaf
            case .evergreen: .juniper
            }
        }
        var typeface: Typeface {
            switch self {
            case .firstFolio, .evergreen: .ebGaramond
            case .tidepool: .literata
            case .rosewater: .newsreader
            case .blueHour: .sourceSerif
            case .daybreak: .atkinson
            }
        }
        var chapterStyle: ChapterStyle {
            switch self {
            case .firstFolio, .rosewater: .calligraphy
            case .tidepool: .italic
            case .blueHour, .evergreen: .roman
            case .daybreak: .plain
            }
        }
        var dropCap: Bool { self != .daybreak }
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
        /// CSS font-family; nil keeps the publisher's fonts. System ones ship with both macOS and iPadOS; bundled ones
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
    /// iPad only: vertical drag on a paged page changes screen brightness.
    var brightnessSwipe = true
    static let defaultCustomBackground = "#FBF8F1", defaultCustomText = "#2B2B2B"
    var customBackground = defaultCustomBackground
    var customText = defaultCustomText
    var chapterStyle = ChapterStyle.plain

    /// Picks an edition's paper, typeface, chapter style and drop cap in one change; size, spacing and the rest stay.
    mutating func apply(_ e: Edition) {
        paper = e.paper; typeface = e.typeface; chapterStyle = e.chapterStyle; dropCap = e.dropCap
    }

    /// The edition whose four values all match, else nil (Custom).
    var edition: Edition? {
        Edition.allCases.first { paper == $0.paper && typeface == $0.typeface && chapterStyle == $0.chapterStyle && dropCap == $0.dropCap }
    }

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
        let brightness = false
        let obj: [String: Any] = [
            "paper": effectivePaper(systemDark: systemDark).rawValue, "bg": t.background, "fg": t.foreground, "link": t.link, "tap": tapZones.rawValue, "brightness": brightness,
            "font": typeface.css ?? NSNull(), "face": typeface.bundled?.file ?? NSNull(), "size": fontSize, "lineHeight": spacing.lineHeight,
            "justify": justify, "hyphens": hyphenate, "dropCap": dropCap && typeface != .publisher, "dark": t.isDark,
            // The publisher's own face suppresses custom lettering.
            "chapter": typeface == .publisher ? ChapterStyle.plain.rawValue : chapterStyle.rawValue,
            "rubric": effectivePaper(systemDark: systemDark).rubric ?? t.foreground,
            "ornament": effectivePaper(systemDark: systemDark).ornament,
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
        brightnessSwipe = v(.brightnessSwipe, brightnessSwipe)
        customBackground = Self.validHex(v(.customBackground, "")) ?? customBackground
        customText = Self.validHex(v(.customText, "")) ?? customText
        chapterStyle = v(.chapterStyle, chapterStyle)
    }
}

/// Registers the bundled fonts with this process once, for SwiftUI. (The page gets them from `quire://font/`: the
/// web content process can't see fonts registered here.)
public enum BundledFonts {
    nonisolated(unsafe) private static var done = false
    /// The chapter-label script (`Fonts/PinyonScript-Regular.ttf`, family "Pinyon Script"); one weight, no italic.
    static let script = "PinyonScript-Regular"

    public static func register() {
        guard !done else { return }
        done = true
        let urls = (ReaderSettings.Typeface.allCases.compactMap(\.bundled).flatMap { [$0.file, $0.file + "-Italic"] } + [script])
            .compactMap { Bundle.module.url(forResource: $0, withExtension: "ttf", subdirectory: "Fonts") }
        CTFontManagerRegisterFontURLs(urls as CFArray, .process, true, nil)
    }

    /// `Literata.ttf` / `Literata-Italic.ttf` for `quire://font/<name>`, only for the shipped files.
    static func data(named name: String) -> Data? {
        let stems = ReaderSettings.Typeface.allCases.compactMap(\.bundled?.file).flatMap { [$0, $0 + "-Italic"] } + [script]
        guard name.hasSuffix(".ttf"), stems.contains(String(name.dropLast(4))),
              let url = Bundle.module.url(forResource: String(name.dropLast(4)), withExtension: "ttf", subdirectory: "Fonts")
        else { return nil }
        return try? Data(contentsOf: url)
    }
}

/// The paper textures for `quire://paper/<name>.jpg` (only the shipped ones) and for the paper swatches. The original
/// papers are their scans as shipped; an edition paper is composed from its scan (see `Paper.recipe`) once, then cached.
enum PaperTextures {
    static func url(_ p: ReaderSettings.Paper) -> URL? {
        p == .smooth ? nil : Bundle.module.url(forResource: p.scan, withExtension: "jpg", subdirectory: "Papers")
    }

    private static let cache = Mutex<[ReaderSettings.Paper: Data]>([:])

    static func data(named name: String) -> Data? {
        guard name.hasSuffix(".jpg"), let p = ReaderSettings.Paper(rawValue: String(name.dropLast(4))), let u = url(p) else { return nil }
        guard p.recipe != nil else { return try? Data(contentsOf: u) }
        // ponytail: composed on first use (~tens of ms) on whichever thread asks, under the lock; precompose off-main if a hitch shows.
        return cache.withLock { c in
            if let d = c[p] { return d }
            guard let d = compose(p, scan: u) else { return nil }
            c[p] = d
            return d
        }
    }

    /// RGBA8 sRGB pixels of an image.
    static func pixels(of data: Data) -> (width: Int, height: Int, rgba: [UInt8])? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let (w, h) = (img.width, img.height)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (w, h, rgba) : nil
    }

    /// scan → filters in order (CSS filter maths, clamped after each) → blend onto the ground → out = ground + (blend - ground) * depth.
    private static func compose(_ p: ReaderSettings.Paper, scan: URL) -> Data? {
        guard let r = p.recipe, let bg = p.palette?.background, let raw = try? Data(contentsOf: scan), var t = pixels(of: raw),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let g = ReaderSettings.Palette.rgb(bg).map { $0 / 255 }
        // Plain scalars, no per-pixel arrays: a tile is a million pixels.
        let clamp = { (x: Double) in min(max(x, 0), 1) }
        let (g0, g1, g2) = (g[0], g[1], g[2])
        func out(_ g: Double, _ v: Double) -> UInt8 {
            let b = r.screen ? 1 - (1 - g) * (1 - v) : g * v
            return UInt8((clamp(g + (b - g) * r.depth) * 255).rounded())
        }
        t.rgba.withUnsafeMutableBufferPointer { px in
            for i in stride(from: 0, to: px.count, by: 4) {
                var (v0, v1, v2) = (Double(px[i]) / 255, Double(px[i + 1]) / 255, Double(px[i + 2]) / 255)
                for f in r.filters {
                    switch f {
                    case .gray: let l = 0.2126 * v0 + 0.7152 * v1 + 0.0722 * v2; (v0, v1, v2) = (l, l, l)
                    case .brightness(let k): (v0, v1, v2) = (clamp(v0 * k), clamp(v1 * k), clamp(v2 * k))
                    case .contrast(let c): (v0, v1, v2) = (clamp((v0 - 0.5) * c + 0.5), clamp((v1 - 0.5) * c + 0.5), clamp((v2 - 0.5) * c + 0.5))
                    }
                }
                (px[i], px[i + 1], px[i + 2]) = (out(g0, v0), out(g1, v1), out(g2, v2))
            }
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let image: CGImage? = t.rgba.withUnsafeMutableBytes { buf in
            CGContext(data: buf.baseAddress, width: t.width, height: t.height, bitsPerComponent: 8, bytesPerRow: t.width * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }
        guard let image else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

/// Reader brightness from a vertical drag: up (negative `dragY`) brightens; the full view height spans the whole range.
func adjustedBrightness(_ start: Double, dragY: Double, height: Double) -> Double {
    min(1, max(0.05, start - dragY / max(height, 1)))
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
