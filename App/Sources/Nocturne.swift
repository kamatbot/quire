// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import SwiftUI

/// Nocturne Stage library look: obsidian room, glass panels, gold accents.
/// Library only; the reader keeps its own themes.
enum Nocturne {
    static let obsidian = Color(red: 0.051, green: 0.063, blue: 0.086) // #0D1016
    static let panel = Color(red: 0.078, green: 0.094, blue: 0.133) // #141822, under glass at 0.68–0.72
    static let glassBorder = Color.white.opacity(0.11)
    static let glassHighlight = Color.white.opacity(0.18)
    static let textPrimary = Color(red: 0.953, green: 0.957, blue: 0.965) // #F3F4F6
    static let textSecondary = Color(red: 0.612, green: 0.639, blue: 0.698) // #9CA3B2
    static let textTertiary = Color(red: 0.424, green: 0.455, blue: 0.518) // #6C7484
    static let gold = Color(red: 0.875, green: 0.694, blue: 0.337) // #DFB156
    static let goldText = Color(red: 0.922, green: 0.788, blue: 0.490) // #EBC97D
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

    /// Twilight glow from a sampled cover colour, kept moody so a neon cover never washes out the room:
    /// saturation clamped to 0.24…0.48, brightness to 0.26…0.42. The secondary wash is 0.04 darker.
    static func stageGlow(_ cover: Color) -> (primary: Color, secondary: Color) {
        let c = cover.resolve(in: EnvironmentValues())
        let (h, s, b) = hsb(Double(c.red), Double(c.green), Double(c.blue))
        let sat = min(max(s, 0.24), 0.48), bri = min(max(b, 0.26), 0.42)
        return (Color(hue: h, saturation: sat, brightness: bri), Color(hue: h, saturation: sat, brightness: bri - 0.04))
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
/// The Quire mark: app-icon logo and serif wordmark, in the header.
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

/// A library column's title.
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
