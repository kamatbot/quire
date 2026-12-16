// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import ReaderKit
import Synchronization
import SwiftUI

/// Average colour of a cover thumbnail, computed once per cover on the CPU off the main actor and kept in memory.
enum CoverTint {
    private static let cache = Mutex<[String: Color]>([:])

    @concurrent static func color(for book: BookSummary, library: Library) async -> Color? {
        guard let sha = book.coverSHA else { return nil }
        if let hit = cache.withLock({ $0[sha] }) { return hit }
        guard let image = await CoverCache.shared.awaitImage(for: library.coverURL(sha: sha, size: .grid)),
              let rgb = CoverTintMath.averageRGB(of: image) else { return nil }
        let color = Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)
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
    /// Trackpad two-finger swipes arrive as scroll events, not drags: watched while the stage is on screen, used
    /// only when they land inside it (its frame in window coordinates, top-left origin).
    @State private var wheelMonitor: Any?
    @State private var stageFrame: CGRect = .zero
    /// This swipe's axis, fixed by its first movement: nil undecided, false vertical (left to the page's scroll view).
    @State private var wheelHorizontal: Bool? = false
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
            HairBar(value: book.progress ?? 0, height: 3, track: Nocturne.wash.opacity(0.13),
                    fill: AnyShapeStyle(LinearGradient(colors: [Color(red: 0.886, green: 0.925, blue: 0.973), Nocturne.gold],
                                                       startPoint: .leading, endPoint: .trailing)))
                .frame(width: 220)
                .padding(.vertical, 4)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { actions(book) }
                VStack(spacing: 10) { actions(book) }
            }
            Rectangle().fill(Nocturne.wash.opacity(0.06)).frame(height: 1).padding(.top, 16)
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
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { stageFrame = $0 }
        .onAppear { startWheel(step: step) }
        .onChange(of: wide) { stopWheel(); startWheel(step: step) }
        .onDisappear { stopWheel() }
    }

    /// One trackpad swipe moves the stage like a drag and settles on release. Returns true when the event is used up.
    private func wheel(_ e: NSEvent, step: CGFloat) -> Bool {
        if e.momentumPhase != [] { return wheelHorizontal == true } // the swipe's coast after release: swallow, don't move
        if e.phase == .began || e.phase == .mayBegin {
            // A new swipe counts only if it starts over the stage; one already under way keeps going wherever it drifts.
            // Events without a window carry a screen point; find the window under it.
            let window = e.window ?? NSApp.windows.first { $0.isVisible && $0.frame.contains(e.locationInWindow) }
            guard let window, let view = window.contentView else { wheelHorizontal = false; return false }
            let p = view.convert(e.window == nil ? window.convertPoint(fromScreen: e.locationInWindow) : e.locationInWindow, from: nil)
            let inside = stageFrame.contains(CGPoint(x: p.x, y: view.isFlipped ? p.y : view.bounds.height - p.y))
            wheelHorizontal = inside ? nil : false
        }
        guard e.phase != [] else { return false } // a mouse wheel: leave it to the page
        if wheelHorizontal == nil, e.scrollingDeltaX != 0 || e.scrollingDeltaY != 0 {
            wheelHorizontal = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY)
        }
        guard wheelHorizontal == true else { return false }
        if e.phase == .ended || e.phase == .cancelled { settle(drag, step: step) } else { drag += e.scrollingDeltaX }
        return true
    }

    private func startWheel(step: CGFloat) {
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { wheel($0, step: step) ? nil : $0 }
    }

    private func stopWheel() {
        if let m = wheelMonitor { NSEvent.removeMonitor(m) }
        wheelMonitor = nil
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

/// Reading-only hero stage: one featured in-progress book with cover-derived glow, woven copper look-back ribbon,
/// chapter eyebrow, Resume and Catch me up actions (`design/hold-your-place/README.md`).
struct ReadingFeatureSection: View {
    let book: BookSummary
    let library: Library
    let open: (String) -> Void
    let catchUp: (BookSummary) -> Void

    @State private var availableWidth: CGFloat = 0 // narrow until measured
    @State private var loadedTint: (id: String, color: Color)?
    @State private var loadedChapter: (id: String, label: String?)?
    @State private var loadedBackdrop: (id: String, image: CGImage)?
    @State private var coverHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct CoverKey: Hashable {
        var id: String
        var coverSHA: String?
    }

    private func lookBack() {
        catchUp(book)
    }

    private var wide: Bool { availableWidth >= 740 }
    private var jacketWidth: CGFloat {
        wide ? min(275, max(188, availableWidth * 0.24)) : min(182, max(132, availableWidth * 0.37))
    }
    private var activeChapterLabel: String? {
        loadedChapter?.id == book.id ? loadedChapter?.label : nil
    }
    private var activeGlow: (primary: Color, secondary: Color)? {
        guard let loadedTint, loadedTint.id == book.id else { return nil }
        return Nocturne.stageGlow(loadedTint.color)
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if wide {
                    HStack(alignment: .center, spacing: 28) {
                        pedestal
                            .frame(width: max(jacketWidth + 40, (availableWidth - 28) * 0.46))
                        copyColumn
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 28)
                } else {
                    VStack(alignment: .center, spacing: 24) {
                        pedestal
                        copyColumn
                    }
                    .padding(.vertical, 20)
                }
            }
            .frame(maxWidth: .infinity)
            .background(alignment: .top) { sceneBackdrop.padding(.horizontal, -400).padding(.top, -200) } // bleed under the sidebar and toolbar, like All Books
            Rectangle()
                .fill(Nocturne.wash.opacity(0.11))
                .frame(height: 1)
                .padding(.top, 12)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { updateWidth($0) }
        .task(id: "\(book.id)|\(book.progress ?? -1)") { // chapter label follows progress; tint and backdrop below do not
            let targetID = book.id
            async let manifestTask = try? library.manifest(of: targetID)
            async let locatorTask = try? library.readingLocator(of: targetID)
            let (manifest, locator) = await (manifestTask, locatorTask)
            guard !Task.isCancelled else { return }
            loadedChapter = (targetID, ChapterLabelResolver.chapterLabel(manifest: manifest, locatorJSON: locator, format: book.format))
        }
        .task(id: CoverKey(id: book.id, coverSHA: book.coverSHA)) {
            let targetID = book.id
            let coverSHA = book.coverSHA

            async let tintTask = CoverTint.color(for: book, library: library)
            async let backdropTask: CGImage? = {
                guard let coverSHA else { return nil }
                return await CoverCache.shared.awaitImage(for: library.coverURL(sha: coverSHA, size: .grid), maxPixel: 400)
            }()

            let (tint, backdrop) = await (tintTask, backdropTask)
            guard !Task.isCancelled else { return }

            let updateVisuals = {
                loadedTint = tint.map { (targetID, $0) }
                loadedBackdrop = backdrop.map { (targetID, $0) }
            }
            if reduceMotion {
                updateVisuals()
            } else {
                withAnimation(.easeInOut(duration: 0.32)) { updateVisuals() }
            }
        }
    }

    private func updateWidth(_ width: CGFloat) {
        let snapped = max(280, (width / 8).rounded() * 8)
        let crossedThreshold = (width >= 740) != (availableWidth >= 740)
        if crossedThreshold || abs(snapped - availableWidth) >= 8 {
            availableWidth = crossedThreshold ? width : snapped
        }
    }

    @ViewBuilder private var sceneBackdrop: some View {
        ZStack {
            if let glow = activeGlow {
                RadialGradient(
                    colors: [glow.primary.opacity(0.62), .clear],
                    center: UnitPoint(x: wide ? 0.32 : 0.5, y: 0.36),
                    startRadius: 0,
                    endRadius: max(320, availableWidth * 0.58)
                )
                RadialGradient(
                    colors: [glow.secondary.opacity(0.36), .clear],
                    center: UnitPoint(x: wide ? 0.64 : 0.5, y: 0.24),
                    startRadius: 0,
                    endRadius: max(280, availableWidth * 0.48)
                )
            }
            if let loadedBackdrop, loadedBackdrop.id == book.id {
                Image(decorative: loadedBackdrop.image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 18)
                    .opacity(0.16)
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.22),
                                .init(color: .black, location: 0.72),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.35),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }

    private var pedestal: some View {
        ZStack(alignment: .bottom) {
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [.black.opacity(0.55), .clear],
                        center: .center,
                        startRadius: 0,
                        endRadius: jacketWidth * 0.62
                    )
                )
                .frame(width: jacketWidth * 1.15, height: 22)
                .blur(radius: 6)
                .offset(y: -14)
                .allowsHitTesting(false)

            // Keep cover and ribbon as sibling controls so tapping/dragging the ribbon never triggers the cover open.
            ZStack(alignment: .bottomTrailing) {
                Button {
                    open(book.id)
                } label: {
                    CoverImage(book: book, library: library, size: .detail, maxPixel: 600)
                        .frame(width: jacketWidth, height: jacketWidth * 1.5)
                        .background(alignment: .trailing) {
                            ZStack(alignment: .trailing) {
                                Nocturne.ivory.frame(width: 7).offset(x: 6)
                                Rectangle().fill(Color.black.opacity(0.14)).frame(width: 1).offset(x: 3)
                            }
                        }
                        .overlay {
                            HStack(spacing: 0) {
                                LinearGradient(
                                    colors: [.black.opacity(0.32), .white.opacity(0.12), .black.opacity(0.18), .clear],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: 14)
                                Spacer()
                            }
                            .allowsHitTesting(false)
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                        }
                        .shadow(color: .black.opacity(0.58), radius: 22, x: 10, y: 16)
                }
                .buttonStyle(.plain)
                .offset(y: (!reduceMotion && coverHovered) ? -3 : 0)
                .onHover { coverHovered = $0 }
                .padding(.bottom, 28) // Reserve bottom room for the ribbon tail
                .accessibilityLabel("Open \(CoverCell.accessibilityLabel(book))")

                CopperRibbon(onTrigger: lookBack)
                .padding(.trailing, max(0, jacketWidth * 0.16 - 8))
            }
            .rotation3DEffect(
                .degrees(reduceMotion ? 0 : (coverHovered ? 6 : 10)),
                axis: (0, 1, 0),
                perspective: 0.5
            )
            .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.8), value: coverHovered)
        }
    }

    private var copyColumn: some View {
        let titleSize: CGFloat = wide ? min(50, max(38, availableWidth * 0.042)) : min(34, max(30, availableWidth * 0.065))
        return VStack(alignment: wide ? .leading : .center, spacing: 10) {
            Text((activeChapterLabel ?? "Reading Now").uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(1.6)
                .foregroundStyle(Color(light: Nocturne.goldText, dark: Color(red: 0.957, green: 0.800, blue: 0.576)))
                .lineLimit(1)

            // Reserve two-line title height so switching books does not shift the results grid below.
            Text(" \n ")
                .font(.system(size: titleSize, weight: .regular, design: .serif))
                .hidden()
                .frame(maxWidth: .infinity) // the overlay gets this width: without it the title wraps inside one space
                .overlay(alignment: wide ? .leading : .center) {
                    Text(book.title)
                        .font(.system(size: titleSize, weight: .regular, design: .serif))
                        .tracking(-0.8)
                        .foregroundStyle(Color(light: Nocturne.textPrimary, dark: Color(red: 0.980, green: 0.965, blue: 0.933)))
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                        .multilineTextAlignment(wide ? .leading : .center)
                }

            if !book.authors.isEmpty {
                Text(book.authors)
                    .font(.system(size: 15))
                    .foregroundStyle(Color(light: Nocturne.textSecondary, dark: Color(red: 0.698, green: 0.722, blue: 0.757)))
                    .lineLimit(1)
            }

            Button(action: lookBack) {
                VStack(alignment: wide ? .leading : .center, spacing: 8) {
                    HairBar(
                        value: book.progress ?? 0,
                        height: 3,
                        track: Nocturne.wash.opacity(0.13),
                        fill: AnyShapeStyle(Nocturne.gold)
                    )
                    HStack(spacing: 12) {
                        Text(activeChapterLabel ?? "In progress")
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(percent(book.progress ?? 0))
                            .monospacedDigit()
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(Nocturne.textSecondary)
                }
                .frame(maxWidth: 460)
                .padding(.vertical, 6)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Look back without moving your place, \(percent(book.progress ?? 0)) read")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { featureActions }
                VStack(spacing: 10) { featureActions }
            }
            .padding(.top, 6)

            Text("Pull the ribbon to look back without losing your place.")
                .font(.system(size: 12))
                .foregroundStyle(Nocturne.textTertiary)
                .padding(.top, 4)
        }
        .frame(maxWidth: 580, alignment: wide ? .leading : .center)
    }

    @ViewBuilder private var featureActions: some View {
        Button {
            open(book.id)
        } label: {
            Label("Resume", systemImage: "book.pages")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(red: 0.086, green: 0.106, blue: 0.129))
                .padding(.horizontal, 22)
                .frame(height: 48)
                .background(Color(red: 0.980, green: 0.953, blue: 0.894), in: .capsule)
                .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        }
        .buttonStyle(.plain)

        Button(action: lookBack) {
            Label("Catch me up", systemImage: "clock.arrow.circlepath")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color(light: Nocturne.textPrimary, dark: Color(red: 0.980, green: 0.965, blue: 0.933)))
                .padding(.horizontal, 18)
                .frame(height: 48)
                .nocturneGlass(cornerRadius: 24)
        }
        .buttonStyle(.plain)
    }
}

/// Woven copper swallowtail bookmark ribbon with tap and downward pull-to-look-back gesture.
struct CopperRibbon: View {
    let onTrigger: () -> Void

    @State private var pull = RibbonPullState()
    @GestureState private var dragging = false
    @State private var suppressTapUntil: ContinuousClock.Instant?
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let offset = reduceMotion ? 0 : pull.visibleOffset + (hovering && pull.phase == .idle ? 4 : 0)
        let stretch = reduceMotion ? 1 : pull.stretch

        Button {
            if let suppressTapUntil, ContinuousClock.now < suppressTapUntil { return }
            onTrigger()
        } label: {
            SwallowtailRibbonShape()
                .fill(
                    LinearGradient(
                        stops: pull.isArmed
                            ? [
                                .init(color: Color(red: 0.855, green: 0.545, blue: 0.255), location: 0),
                                .init(color: Color(red: 1.000, green: 0.839, blue: 0.557), location: 0.14),
                                .init(color: Color(red: 0.992, green: 0.788, blue: 0.447), location: 0.5),
                                .init(color: Color(red: 1.000, green: 0.839, blue: 0.557), location: 0.88),
                                .init(color: Color(red: 0.769, green: 0.439, blue: 0.196), location: 1)
                            ]
                            : [
                                .init(color: Color(red: 0.725, green: 0.353, blue: 0.161), location: 0),
                                .init(color: Color(red: 1.000, green: 0.698, blue: 0.376), location: 0.10),
                                .init(color: Color(red: 0.910, green: 0.549, blue: 0.275), location: 0.30),
                                .init(color: Color(red: 0.925, green: 0.569, blue: 0.275), location: 0.80),
                                .init(color: Color(red: 1.000, green: 0.753, blue: 0.459), location: 0.93),
                                .init(color: Color(red: 0.639, green: 0.290, blue: 0.149), location: 1)
                            ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(width: 32, height: 68)
                .overlay(alignment: .bottom) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color(red: 0.286, green: 0.149, blue: 0.082))
                        .padding(.bottom, 18)
                }
                .shadow(color: Color(red: 0.11, green: 0.06, blue: 0.04).opacity(0.6), radius: 4, y: 3)
                .scaleEffect(x: 1, y: stretch, anchor: .top)
                .offset(y: offset)
                .frame(width: 48, height: 72, alignment: .top)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .simultaneousGesture(
            DragGesture(minimumDistance: RibbonPullState.minimumDistance)
                .updating($dragging) { _, state, _ in state = true }
                .onChanged { value in
                    pull.update(translation: value.translation)
                }
                .onEnded { value in
                    let result: RibbonPullEndResult
                    if reduceMotion {
                        result = pull.end(translation: value.translation)
                    } else {
                        result = withAnimation(.spring(response: 0.28, dampingFraction: 0.76)) {
                            pull.end(translation: value.translation)
                        }
                    }
                    if result.suppressTap {
                        suppressTapUntil = ContinuousClock.now + .milliseconds(260)
                    }
                    if result.shouldOpen {
                        onTrigger()
                    }
                }
        )
        .onChange(of: dragging) { // also fires when scrolling cancels the drag and onEnded never runs
            if !dragging { pull = RibbonPullState() }
        }
        .accessibilityLabel("Look back without moving your place")
        .accessibilityHint("Tap or pull down to revisit earlier chapters")
    }
}

private struct SwallowtailRibbonShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.80))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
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
                HairBar(value: card.progress, height: 2, track: Nocturne.wash.opacity(0.1), fill: AnyShapeStyle(Nocturne.gold))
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

/// Sidebar footer: ring with minutes read today; tap opens Reading Stats, context menu picks the goal.
struct DailyGoalView: View {
    let library: Library
    var onTap: () -> Void = {}
    @Bindable private var log = ReadingLog.shared
    @State private var today = [0, 0] // seconds read today, current streak

    var body: some View {
        let goal = log.goalMinutes * 60
        let done = today[0]
        let streak = today[1]
        let status = done >= goal ? "Goal met" : "\((goal - done + 59) / 60)m left"
        Button(action: onTap) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().stroke(Nocturne.wash.opacity(0.12), lineWidth: 4)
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
        .contextMenu {
            Picker("Daily Goal", selection: $log.goalMinutes) {
                ForEach(ReadingLog.goalChoices, id: \.self) { Text("\($0) minutes").tag($0) }
            }
            .pickerStyle(.inline)
        }
        // ponytail: keyed on the date too, so the first redraw after midnight starts the new day; no timer.
        .task(id: "\(log.goalMinutes) \(Calendar.current.startOfDay(for: .now))") {
            do {
                for try await next in library.observeDailyGoal(goalMinutes: log.goalMinutes) { today = next }
            } catch {}
        }
        .accessibilityLabel("Daily reading goal, \(done / 60) of \(log.goalMinutes) minutes")
    }
}

