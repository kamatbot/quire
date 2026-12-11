// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreImage
import LibraryCore
import ReaderKit
import Synchronization
import SwiftUI

/// Average colour of a cover thumbnail, computed once per cover (CIAreaAverage) off the main actor and kept in memory.
enum CoverTint {
    private static let cache = Mutex<[String: Color]>([:])
    private nonisolated(unsafe) static let context = CIContext() // thread-safe; creating it is the slow part, so only once

    @concurrent static func color(for book: BookSummary, library: Library) async -> Color? {
        guard let sha = book.coverSHA else { return nil }
        if let hit = cache.withLock({ $0[sha] }) { return hit }
        guard let image = await CoverCache.shared.image(for: library.coverURL(sha: sha, size: .grid)) else { return nil }
        let ci = CIImage(cgImage: image)
        guard let out = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: ci.extent)])?
            .outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        context.render(out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let color = Color(.sRGB, red: Double(px[0]) / 255, green: Double(px[1]) / 255, blue: Double(px[2]) / 255)
        cache.withLock { $0[sha] = color }
        return color
    }
}

private func percent(_ p: Double) -> String { p.formatted(.percent.precision(.fractionLength(0))) }

/// Hairline progress bar: the fill is the full bar squeezed to `value`, so no geometry reader.
private struct HairBar: View {
    let value: Double
    let height: CGFloat
    let track: Color
    let fill: AnyShapeStyle
    var body: some View {
        Capsule().fill(track).frame(height: height)
            .overlay { Capsule().fill(fill).scaleEffect(x: max(0.001, min(1, value)), anchor: .leading) }
    }
}

/// Top of the shelf: the Focus Stage, up to five in-progress books on a rotating 3D carousel (UX-GUIDE §6).
struct ReadingNowSection: View {
    let books: [BookSummary] // in progress, most recently read first; at least one
    let count: Int
    let wide: Bool
    let library: Library
    let open: (String) -> Void
    let catchUp: (BookSummary) -> Void
    @State private var focusedIndex = 0
    /// Horizontal finger travel while swiping the stage; springs back to 0 as the focus moves on release.
    @State private var drag: CGFloat = 0
    @State private var hovered: String?
    @State private var glow: (primary: Color, secondary: Color)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Slot d = 0, ±1, ±2: x, scale, Y rotation, opacity, brightness, z.
    private static let slotX: [Double] = [0, 166, 294]
    private static let slotScale: [Double] = [1, 0.83, 0.68]
    private static let slotAngle: [Double] = [0, 15, 22]
    private static let slotOpacity: [Double] = [1, 0.88, 0.58]
    private static let slotBrightness: [Double] = [0, -0.14, -0.28]

    private var index: Int { min(focusedIndex, books.count - 1) }
    private var focused: BookSummary { books[index] }
    private var animation: Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.42, dampingFraction: 0.84)
    }

    var body: some View {
        let book = focused
        VStack(spacing: 8) {
            carousel
            Text(book.title)
                .font(.system(size: wide ? 32 : 24, weight: .medium, design: .serif)).tracking(wide ? -0.8 : -0.6)
                .foregroundStyle(Nocturne.textPrimary).lineLimit(2).multilineTextAlignment(.center)
            Text(meta(book)).font(.system(size: 13)).monospacedDigit().foregroundStyle(Nocturne.textSecondary)
                .lineLimit(1)
            HairBar(value: book.progress ?? 0, height: 3, track: .white.opacity(0.13),
                    fill: AnyShapeStyle(LinearGradient(colors: [Color(red: 0.886, green: 0.925, blue: 0.973), Nocturne.gold],
                                                       startPoint: .leading, endPoint: .trailing)))
                .frame(width: 220)
                .padding(.vertical, 4)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { actions(book) }
                VStack(spacing: 10) { actions(book) }
            }
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1).padding(.top, 16)
        }
        .frame(maxWidth: .infinity)
        .focusable().focusEffectDisabled() // arrows rotate only while the stage itself has focus; the grid keeps its own
        .onKeyPress(.leftArrow) { rotate(-1); return .handled }
        .onKeyPress(.rightArrow) { rotate(1); return .handled }
        .onKeyPress(.return) { open(book.id); return .handled }
        .background(alignment: .top) { ambient.padding(.horizontal, -400).padding(.top, -200).allowsHitTesting(false) }
        .onChange(of: books.map(\.id)) { if focusedIndex >= books.count { focusedIndex = 0 } }
        .task(id: book.coverSHA) {
            guard let c = await CoverTint.color(for: book, library: library) else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.48)) { glow = Nocturne.stageGlow(c) }
        }
        .task(id: books.map(\.id)) { // warm the tint cache so rotating never waits on Core Image
            for other in books.prefix(5) { _ = await CoverTint.color(for: other, library: library) }
        }
    }

    private var ambient: some View {
        GeometryReader { geo in
            let r = geo.size.width * 0.58
            ZStack {
                RadialGradient(colors: [(glow?.primary ?? .clear).opacity(0.48), .clear], center: UnitPoint(x: 0.54, y: 0.18),
                               startRadius: 0, endRadius: r)
                RadialGradient(colors: [(glow?.secondary ?? .clear).opacity(0.34), .clear], center: UnitPoint(x: 0.38, y: 0.12),
                               startRadius: 0, endRadius: r)
            }
        }
        .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.55),
                                     .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
    }

    private func meta(_ book: BookSummary) -> String {
        var parts: [String] = []
        if !book.authors.isEmpty { parts.append(book.authors) }
        if let series = book.series { parts.append(series + (book.seriesIndex.map { " Book \($0.formatted())" } ?? "")) }
        parts.append(percent(book.progress ?? 0))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func actions(_ book: BookSummary) -> some View {
        Button { open(book.id) } label: { Label("Resume Reading", systemImage: "play.fill") }
            .buttonStyle(SilverPillStyle())
        Button { catchUp(book) } label: { Label("Catch Me Up", systemImage: "sparkles") }
            .buttonStyle(GoldPillStyle())
    }

    private func rotate(_ by: Int) { withAnimation(animation) { focusedIndex = (index + by + books.count) % books.count } }

    private var carousel: some View {
        let n = books.count
        let s: CGFloat = wide ? 1 : 130.0 / 164
        let maxD = wide ? 2 : 1
        let step = Self.slotX[1] * s // one book per this much finger travel
        let shift = n > 1 ? max(-Double(n - 1), min(Double(n - 1), Double(drag / step))) : 0
        return ZStack {
            ForEach(Array(books.enumerated()), id: \.element.id) { i, book in
                let r = (i - index + n) % n
                let d = r <= n / 2 ? r : r - n // shortest way round; with 4 books the far one sits at +2
                // Where the book sits mid-swipe, wrapped so a book pushed off one end comes back on the other.
                let p = n > 1 ? (Double(d) + shift + Double(n) * 1.5).truncatingRemainder(dividingBy: Double(n)) - Double(n) / 2 : 0
                slot(book, d: d, p: n % 2 == 0 && p <= -Double(n) / 2 + 0.001 ? p + Double(n) : p, maxD: maxD, s: s)
            }
        }
        .frame(maxWidth: .infinity).frame(height: 274 * s)
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 8)
            .onChanged { drag = $0.translation.width }
            .onEnded { settle($0.predictedEndTranslation.width, step: step) })
    }

    /// Release: move the focus by the books the swipe (with its momentum) covered, and glide the drag back to 0.
    private func settle(_ travel: CGFloat, step: CGFloat) {
        let n = books.count
        let by = max(-(n - 1), min(n - 1, Int((-travel / step).rounded())))
        withAnimation(animation) {
            drag = 0
            if n > 1, by != 0 { focusedIndex = (index + by + n) % n }
        }
    }

    /// The §6.2 table read at a fractional slot, so swiping glides between slots instead of jumping.
    private static func lerp(_ t: [Double], _ a: Double) -> Double {
        let i = min(Int(a), t.count - 2), f = min(a - Double(i), 1)
        return t[i] + (t[i + 1] - t[i]) * f
    }

    private func slot(_ book: BookSummary, d: Int, p: Double, maxD: Int, s: CGFloat) -> some View {
        let a = min(abs(p), Double(maxD)), sign: CGFloat = p < 0 ? -1 : 1
        // Past the last slot a book fades out over half a step (it is about to wrap to the other end).
        let fade = max(0, 1 - (abs(p) - Double(maxD)) * 2)
        let visible = abs(d) <= maxD
        let center = d == 0
        let hover = hovered == book.id && !center
        return Button {
            if center { open(book.id) } else { withAnimation(animation) { focusedIndex = indexOf(book) } }
        } label: {
            CoverImage(book: book, library: library, size: center ? .detail : .grid, maxPixel: center ? 510 : 400)
                .frame(width: 164 * s, height: 246 * s)
                .background(alignment: .trailing) { // page block
                    Nocturne.ivory.frame(width: 5).offset(x: 4).opacity(center ? 1 : 0)
                }
                .brightness(reduceMotion ? 0 : Self.lerp(Self.slotBrightness, a) + (hover ? 0.11 : 0))
                .shadow(color: .black.opacity(center ? 0.6 : 0.35), radius: center ? 26 : 12, y: center ? 20 : 8)
        }
        .buttonStyle(.plain)
        .scaleEffect(reduceMotion ? 1 : Self.lerp(Self.slotScale, a))
        .rotation3DEffect(.degrees(reduceMotion ? 0 : -Double(sign) * Self.lerp(Self.slotAngle, a)), axis: (0, 1, 0), perspective: 0.5)
        .offset(x: sign * Self.lerp(Self.slotX, a) * s)
        .opacity(Self.lerp(Self.slotOpacity, a) * min(fade, 1))
        .zIndex(5 - a)
        .allowsHitTesting(visible)
        .onHover { hovered = $0 ? book.id : (hovered == book.id ? nil : hovered) }
        .accessibilityLabel(CoverCell.accessibilityLabel(book))
        .accessibilityHint(center ? "Opens the book" : "Brings the book to the centre")
    }

    private func indexOf(_ book: BookSummary) -> Int { books.firstIndex { $0.id == book.id } ?? 0 }
}

/// Compact width only: the sidebar's main scopes as a row of chips above the grid.
struct FilterChips: View {
    @Binding var selection: SidebarItem?
    private static let chips: [(String, SidebarItem)] = [("All", .all), ("Reading", .reading), ("Up Next", .upNext), ("Unread", .unread)]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Self.chips, id: \.1) { title, item in
                    let on = (selection ?? .all) == item
                    Button(title) { selection = item }
                        .buttonStyle(.bordered)
                        .tint(on ? Nocturne.gold : .gray)
                        .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .buttonBorderShape(.capsule)
            .padding(.horizontal, 20).padding(.vertical, 6)
        }
    }
}

/// Compact width only: the book read most recently, one tap to continue.
struct ContinuePill: View {
    let book: BookSummary
    let library: Library
    let open: (String) -> Void

    var body: some View {
        Button { open(book.id) } label: {
            HStack(spacing: 12) {
                CoverImage(book: book, library: library).frame(width: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Continue Reading").font(.caption).foregroundStyle(Nocturne.textSecondary)
                    Text(book.title).font(.subheadline.weight(.semibold)).foregroundStyle(Nocturne.textPrimary).lineLimit(1)
                    ProgressView(value: book.progress ?? 0).tint(Nocturne.gold)
                }
                Text(percent(book.progress ?? 0)).font(.caption.monospacedDigit()).foregroundStyle(Nocturne.textSecondary)
            }
            .padding(12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .accessibilityLabel("Continue reading, \(CoverCell.accessibilityLabel(book))")
    }
}

/// Series view, and the Series / Authors / Tags browse grids: a fan of the first three covers on an obsidian card washed
/// with the first cover's colour, name, author (series only) and count, completion bar.
struct SeriesCardView: View {
    let card: SeriesCard
    let library: Library
    var showAuthor = true
    @State private var wash: Color?

    // Front cover straight in the middle, the next two behind it, tilted out to each side.
    private static let fan: [(angle: Double, x: CGFloat)] = [(0, 0), (-8, -56), (8, 56)]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .bottom) {
                ForEach(Array(card.covers.prefix(3).enumerated().reversed()), id: \.element.id) { i, book in
                    CoverImage(book: book, library: library)
                        .frame(width: 100)
                        .shadow(color: .black.opacity(0.45), radius: 10, y: 6)
                        .rotationEffect(.degrees(Self.fan[i].angle), anchor: .bottom)
                        .offset(x: Self.fan[i].x)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 190, alignment: .bottom)
            .padding(.bottom, 8)
            Text(card.name).font(.system(size: 18, weight: .medium, design: .serif)).foregroundStyle(Nocturne.textPrimary).lineLimit(1)
            Text([showAuthor ? card.author : "", "\(card.count) \(card.count == 1 ? "book" : "books")"].filter { !$0.isEmpty }
                .joined(separator: " · "))
                .font(.system(size: 13)).foregroundStyle(Nocturne.textSecondary).lineLimit(1)
            HStack(spacing: 8) {
                HairBar(value: card.progress, height: 2, track: .white.opacity(0.1), fill: AnyShapeStyle(Nocturne.gold))
                Text(percent(card.progress)).font(.caption2.monospacedDigit()).foregroundStyle(Nocturne.textTertiary)
            }
            .padding(.top, 6)
        }
        .padding(16)
        .background {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            ZStack {
                Nocturne.panel.opacity(0.72)
                LinearGradient(colors: [(wash ?? .clear).opacity(0.28), .clear], startPoint: .top, endPoint: .bottom)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Nocturne.glassBorder, lineWidth: 1))
        }
        .contentShape(.rect)
        .task(id: card.covers.first?.coverSHA) {
            if let first = card.covers.first, let c = await CoverTint.color(for: first, library: library) {
                wash = Nocturne.stageGlow(c).primary
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(card.name), \(card.count) \(card.count == 1 ? "book" : "books"), \(percent(card.progress)) read")
    }
}

/// Sidebar footer: ring with minutes read today; the menu picks the goal.
struct DailyGoalView: View {
    @Bindable private var log = ReadingLog.shared

    var body: some View {
        let goal = log.goalMinutes * 60
        let done = log.todaySeconds
        let streak = log.streak
        let status = done >= goal ? "Goal met" : "\((goal - done + 59) / 60)m left"
        Menu {
            Picker("Daily Goal", selection: $log.goalMinutes) {
                ForEach(ReadingLog.goalChoices, id: \.self) { Text("\($0) minutes").tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.12), lineWidth: 4)
                    Circle().trim(from: 0, to: min(1, Double(done) / Double(goal)))
                        .stroke(Nocturne.gold, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(done / 60)").font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(Nocturne.textPrimary)
                }
                .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Daily Reading Goal").font(.subheadline.weight(.medium)).foregroundStyle(Nocturne.textPrimary)
                    Text(streak > 0 ? "\(status) · \(streak)-day streak" : status).font(.caption).foregroundStyle(Nocturne.textSecondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Daily reading goal, \(done / 60) of \(log.goalMinutes) minutes")
    }
}

