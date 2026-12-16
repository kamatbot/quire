// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import SwiftUI

/// Nocturne Stage library look (design/nocturne-stage-ux-guide/UX-GUIDE.md §3): obsidian room, glass panels, gold accents.
/// Library chrome only; the reader keeps its own themes. Tokens follow the app appearance: dark is Nocturne,
/// light is the Book Clubs paper look. Cover art (cloths, ivory, silverInk) is the same in both.
enum Nocturne {
    private static func rgb(_ v: Int) -> Color {
        Color(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
    static let obsidian = Color(light: rgb(0xF7F5EF), dark: Color(red: 0.051, green: 0.063, blue: 0.086)) // dark #0D1016
    static let panel = Color(light: rgb(0xFFFEFA), dark: Color(red: 0.078, green: 0.094, blue: 0.133)) // dark #141822, under glass at 0.68–0.72
    /// Hover/selected washes, hairlines, tracks: white on dark, black on light.
    static let wash = Color(light: .black, dark: .white)
    static let glassBorder = Color(light: .black.opacity(0.10), dark: .white.opacity(0.11))
    static let glassHighlight = Color(light: .black.opacity(0.06), dark: .white.opacity(0.18))
    static let textPrimary = Color(light: rgb(0x182E30), dark: Color(red: 0.953, green: 0.957, blue: 0.965)) // dark #F3F4F6
    static let textSecondary = Color(light: rgb(0x646963), dark: Color(red: 0.612, green: 0.639, blue: 0.698)) // dark #9CA3B2
    static let textTertiary = Color(light: rgb(0x8A8F88), dark: Color(red: 0.424, green: 0.455, blue: 0.518)) // dark #6C7484
    static let gold = Color(red: 0.875, green: 0.694, blue: 0.337) // #DFB156
    static let goldText = Color(light: rgb(0x92622E), dark: Color(red: 0.922, green: 0.788, blue: 0.490)) // dark #EBC97D
    static let silver = LinearGradient(colors: [Color(red: 0.933, green: 0.957, blue: 0.988), Color(red: 0.784, green: 0.867, blue: 0.957)],
                                       startPoint: .top, endPoint: .bottom) // #EEF4FC → #C8DDF4
    static let silverInk = Color(red: 0.043, green: 0.063, blue: 0.094) // #0B1018
    static let syncGreen = Color(red: 0.204, green: 0.827, blue: 0.600) // #34D399
    static let ivory = Color(red: 0.957, green: 0.937, blue: 0.894) // #F4EFE4, placeholder cover type

    /// Collector Cloth placeholder editions, top → bottom.
    static let cloths: [(Color, Color)] = [
        (hex(0x22384F), hex(0x152232)), (hex(0x1F4037), hex(0x142822)), (hex(0x4A433B), hex(0x2C2722)),
        (hex(0x51314E), hex(0x2E1A2D)), (hex(0x23324D), hex(0x141D2E)), (hex(0x2B3345), hex(0x181D29)),
        (hex(0x52272D), hex(0x2E1418)), (hex(0x2C443B), hex(0x192722)),
    ]

    /// Stable across launches (String.hashValue is seeded per process).
    static func cloth(for title: String) -> (Color, Color) {
        cloths[title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % cloths.count]
    }

    /// Cover-tinted room glow. Dark: moody twilight, saturation clamped 0.24…0.48, brightness 0.26…0.42, so a neon
    /// cover never washes out the room. Light: pale tint, saturation 0.10…0.22, brightness 0.88…0.95.
    /// The secondary wash is 0.04 darker.
    static func stageGlow(_ cover: Color) -> (primary: Color, secondary: Color) {
        let c = cover.resolve(in: EnvironmentValues())
        let (h, s, b) = hsb(Double(c.red), Double(c.green), Double(c.blue))
        func tint(_ sat: ClosedRange<Double>, _ bri: ClosedRange<Double>, _ drop: Double) -> (Color, Color) {
            let sa = min(max(s, sat.lowerBound), sat.upperBound), br = min(max(b, bri.lowerBound), bri.upperBound)
            return (Color(hue: h, saturation: sa, brightness: br), Color(hue: h, saturation: sa, brightness: br - drop))
        }
        let d = tint(0.24...0.48, 0.26...0.42, 0.04), l = tint(0.10...0.22, 0.88...0.95, 0.04)
        return (Color(light: l.0, dark: d.0), Color(light: l.1, dark: d.1))
    }

    static func hsb(_ r: Double, _ g: Double, _ b: Double) -> (h: Double, s: Double, b: Double) {
        let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        guard d > 0 else { return (0, 0, mx) }
        var h = mx == r ? (g - b) / d : mx == g ? (b - r) / d + 2 : (r - g) / d + 4
        h /= 6
        if h < 0 { h += 1 }
        return (h, d / mx, mx)
    }

    private static func hex(_ v: Int) -> Color {
        Color(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

extension View {
    /// Smoked-obsidian glass: rail, inspector drawer, header pills. Hairline border on top.
    func nocturneGlass(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background(Nocturne.panel.opacity(0.72), in: shape)
            .glassEffect(.regular, in: shape)
            .overlay(shape.strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }
}

/// Ice-frosted silver capsule: Resume Reading, Read.
/// The Quire mark: app-icon logo and serif wordmark. Mac header; iPad library column.
struct QuireMark: View {
    var body: some View {
        HStack(spacing: 10) {
            Image("QuireLogo").resizable().interpolation(.high)
                .frame(width: 30, height: 30)
                .clipShape(.rect(cornerRadius: 7, style: .continuous))
            Text("Quire").font(.system(size: 22, weight: .semibold, design: .serif)).foregroundStyle(Nocturne.textPrimary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A library column's title. On iPad (regular width) the sidebar's root list shows the Quire mark instead, so the
/// brand stays visible with the sidebar hidden; the list's name and count move to the sidebar title.
struct ColumnTitle: ViewModifier {
    let title: String
    let subtitle: String
    let root: Bool

    func body(content: Content) -> some View {
        content.navigationTitle(title).navigationSubtitle(subtitle)
    }
}

struct SilverPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Nocturne.silverInk)
            .padding(.horizontal, 18).frame(minHeight: 36)
            .background(Nocturne.silver, in: .capsule)
            .shadow(color: .white.opacity(0.18), radius: 10)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// Translucent antique-gold capsule: Catch Me Up.
struct GoldPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Nocturne.goldText)
            .padding(.horizontal, 18).frame(minHeight: 36)
            .background(Nocturne.gold.opacity(configuration.isPressed ? 0.24 : 0.14), in: .capsule)
            .overlay(Capsule().strokeBorder(Nocturne.gold.opacity(0.45), lineWidth: 1))
    }
}
