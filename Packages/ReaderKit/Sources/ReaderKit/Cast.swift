// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import ImageIO

/// The cast sheet: up to six portraits painted on one Gemini image (one image's price), cut apart onto their cards.
extension Companion {
    static let castSize = 6

    /// Places, groups and things stay out of the cast: it is people.
    // ponytail: role-word heuristic on the X-Ray role; ask the model "is this a person" if it misfires.
    static func isPerson(_ card: XRayCard) -> Bool {
        let role = card.role.lowercased()
        return !["place", "city", "town", "island", "isles", "land", "location", "group", "system", "object", "thing",
                 "item", "organization", "order", "ship", "house", "—"].contains { role.contains($0) }
    }

    /// Paints `looks` (role and description, at most six) on one 3×2 sheet and saves panel n as `names[n]`'s portrait.
    @concurrent func drawCast(_ looks: [(role: String, look: String)], names: [String], key: String) async throws {
        let sheet = try await Gemini.image(Self.castPrompt(looks), aspect: "3:2", key: key)
        guard let image = Self.image(sheet.data) else { throw Gemini.Failure(message: "The cast sheet could not be read.") }
        let panels = Self.castPanels(image)
        for (name, rect) in zip(names, panels) {
            guard let crop = image.cropping(to: rect), let jpeg = Self.jpeg(crop) else { continue }
            let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".jpg")
            try jpeg.write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            try await savePortrait(from: tmp, name: name)
        }
    }

    /// One sheet, six square panels on plain gutters so the app can cut it exactly. No names or title (see `portraitPrompt`).
    static func castPrompt(_ looks: [(role: String, look: String)]) -> String {
        let panels = (0..<castSize).map { n in
            n < looks.count ? "Panel \(n + 1) (\(looks[n].role)): \(looks[n].look)"
                            : "Panel \(n + 1): leave it completely blank, plain cream, no picture."
        }.joined(separator: "\n")
        return """
        A contact sheet of character portraits for a novel: one image divided into a grid of 3 columns and 2 rows of \
        six equal square panels, read left to right then top to bottom. The panels are separated by straight, plain, \
        uniform cream-white gutters about 3% of the image width, with the same plain cream margin around the outside. \
        Each panel is its own photorealistic portrait of a different person:
        \(panels)

        Every portrait: head and shoulders, three-quarter view, eye level, the subject centred and filling the panel, one \
        person only, never crossing into the gutters, all shot the same way. \(Companion.realism) Each person clearly \
        different from the others in age, face and clothing as described. No text, numbers, letters, captions, frames, \
        signatures or watermarks anywhere. Not the likeness of any real person or actor.
        """
    }

    /// The six panels of a sheet, left to right then top to bottom: the spans between the light gutter rows and columns,
    /// or an even 3×2 grid (trimmed 3% each side) when the gutters can't be found.
    static func castPanels(_ image: CGImage) -> [CGRect] {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        func light(_ x: Int, _ y: Int) -> Bool { // cream or white: bright and nearly grey
            let i = (y * w + x) * 4, r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2])
            return min(r, g, b) > 205 && max(r, g, b) - min(r, g, b) < 40
        }
        func spans(_ gutter: [Bool], min: Int) -> [Range<Int>] {
            var out: [Range<Int>] = [], start: Int?
            for (i, g) in (gutter + [true]).enumerated() {
                if !g, start == nil { start = i }
                if g, let s = start { if i - s >= min { out.append(s..<i) }; start = nil }
            }
            return out
        }
        if drawn {
            let cols = (0..<w).map { x in (0..<h).filter { light(x, $0) }.count * 100 >= h * 96 }
            let rows = (0..<h).map { y in (0..<w).filter { light($0, y) }.count * 100 >= w * 96 }
            let xs = spans(cols, min: w / 8), ys = spans(rows, min: h / 5)
            if xs.count == 3, ys.count == 2 {
                return ys.flatMap { y in xs.map { x in CGRect(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count) } }
            }
        }
        let cw = Double(w) / 3, ch = Double(h) / 2, inset = Double(w) * 0.03
        return (0..<castSize).map { n in
            CGRect(x: Double(n % 3) * cw + inset, y: Double(n / 3) * ch + inset, width: cw - 2 * inset, height: ch - 2 * inset).integral
        }
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

import SwiftUI

/// Full-screen cast: every person in the Card file as a big torn-paper cutout of their portrait on a dark stage, with a
/// speech bubble for name, role and a line about them. Tap one to bring them forward with everything known and Ask.
/// Draw Cast (bottom, in thumb reach) paints six missing portraits on one Gemini image.
struct CastView: View {
    let companion: CompanionModel
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface
    @State private var focused: String?
    @State private var addingKey = false
    @State private var shareCardPNG: Data?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var people: [XRayCard] { companion.lore.filter(Companion.isPerson) }
    private static let stage = Color(red: 0.13, green: 0.10, blue: 0.09)
    private static let paper = Color(red: 0.98, green: 0.96, blue: 0.91)
    private static let ink = Color(red: 0.16, green: 0.12, blue: 0.10)

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let cols = size.width > size.height ? 3 : 2
            let rows = stride(from: 0, to: people.count, by: cols).map { Array(people.enumerated())[$0..<min($0 + cols, people.count)] }
            // Up to six fill the screen; more scroll.
            let cell = CGSize(width: size.width / CGFloat(cols), height: max(340, (size.height - 210) / CGFloat(max(rows.count, 1))))
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(rows.indices, id: \.self) { r in
                        HStack(spacing: 0) { // a short last row sits centred
                            ForEach(rows[r], id: \.element.id) { n, card in figure(card, n: n, cell: cell) }
                        }
                        .zIndex(Double(rows.count - r)) // a row's bubbles stay above the next row's portraits
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 80).padding(.bottom, 130)
            }
            .scrollIndicators(.hidden)
            .overlay { if people.isEmpty { empty } }
            .overlay { if let card = people.first(where: { $0.name == focused }) { spotlight(card, size: size) } }
        }
        .background { Self.stage.ignoresSafeArea() }
        .overlay(alignment: .top) {
            VStack(spacing: 4) {
                Text("The Cast of \(companion.bookTitle)").font(typeface.font(size: 22).weight(.semibold)).foregroundStyle(Self.paper)
                    .lineLimit(1)
                Text(companion.boundaryLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Self.paper.opacity(0.8))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Self.paper.opacity(0.14), in: .capsule)
            }
            .padding(.horizontal, 140).padding(.top, 18)
        }
        .overlay(alignment: .topLeading) {
            Button { if focused != nil { focused = nil } else { companion.showingCast = false } } label: {
                Image(systemName: "xmark").frame(width: 32, height: 32)
            }
            .buttonStyle(.glass).buttonBorderShape(.circle)
            .accessibilityLabel(focused == nil ? "Close cast" : "Back to the cast")
            .padding(16)
        }
        .overlay(alignment: .topTrailing) {
            if companion.library != nil && focused == nil {
                HStack(spacing: 8) {
                    Button {
                        companion.openSceneComposer(kind: .scene, title: "\(companion.bookTitle) Cast Scene")
                    } label: {
                        Label("Create Scene", systemImage: "wand.and.stars")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule)

                    Button {
                        companion.showingWorldGallery = true
                    } label: {
                        Label("World Gallery", systemImage: "photo.on.rectangle.angled")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule)

                    Button {
                        companion.showingTrailerStudio = true
                    } label: {
                        Image(systemName: "film").frame(width: 28, height: 28)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.circle)
                    .accessibilityLabel("Book Trailer Studio")
                }
                .padding(16)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !people.isEmpty && focused == nil {
                Button {
                    let entries = people.prefix(6).map { card in
                        let data = companion.portraits[card.name].flatMap { try? Data(contentsOf: $0) }
                        return CastShareCard.Entry(id: card.id, name: card.name, role: card.role, imageData: data)
                    }
                    shareCardPNG = ShareCardRenderer.renderPNG(CastShareCard(bookTitle: companion.bookTitle, entries: entries))
                } label: {
                    Image(systemName: "square.and.arrow.up").frame(width: 32, height: 32)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel("Share cast card")
                .padding(16)
            }
        }
        .safeAreaInset(edge: .bottom) { bottom }
        .sheet(isPresented: Binding(get: { shareCardPNG != nil }, set: { if !$0 { shareCardPNG = nil } })) {
            if let shareCardPNG { ShareCardPreviewSheet(title: "Cast Card", pngData: shareCardPNG) }
        }
        .sheet(isPresented: Bindable(companion).showingWorldGallery) {
            if let library = companion.library {
                BookWorldGalleryView(library: library, bookId: companion.bookId, title: companion.bookTitle)
            }
        }
        .sheet(isPresented: Bindable(companion).showingTrailerStudio) {
            if let library = companion.library {
                BookTrailerStudioView(library: library, bookId: companion.bookId, title: companion.bookTitle)
            }
        }
        .sheet(item: Bindable(companion).sceneComposerTarget) { target in
            if let library = companion.library {
                SceneComposerSheet(
                    library: library,
                    target: target,
                    clearedAssets: companion.clearedWorldAssets
                ) { _ in
                    Task { await companion.refreshClearedWorldAssets() }
                }
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.25), value: focused)
        .preferredColorScheme(.dark)
    }

    /// One character in the collage: the cutout, tilted, with the bubble overlapping its lower corner.
    private func figure(_ card: XRayCard, n: Int, cell: CGSize) -> some View {
        let side = min(cell.width * 0.78, cell.height * 0.64)
        let left = n.isMultiple(of: 2)
        return ZStack(alignment: left ? .bottomTrailing : .bottomLeading) {
            cutout(card, side: side, seed: n)
                .rotationEffect(.degrees(left ? -3 : 2.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: left ? .topLeading : .topTrailing)
                .padding(.horizontal, cell.width * 0.06)
            bubble(card, tailLeft: left, full: false)
                .frame(width: min(cell.width * 0.66, 300), alignment: .leading)
                .rotationEffect(.degrees(left ? 1.5 : -1.5))
                .padding(.horizontal, cell.width * 0.04)
        }
        .frame(width: cell.width, height: cell.height)
        .offset(y: cell.height * (n % 3 == 1 ? 0.04 : n % 3 == 2 ? -0.02 : 0)) // staggered, not a grid
        .contentShape(.rect)
        .onTapGesture { focused = card.name }
        .opacity(focused == card.name ? 0 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows everything known about \(card.name)")
    }

    private func cutout(_ card: XRayCard, side: CGFloat, seed: Int) -> some View {
        let shape = TornPaper(seed: seed)
        return ZStack {
            Self.paper.opacity(0.12)
            if let url = companion.portraits[card.name] {
                AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: { ProgressView() }
            } else if companion.drawingPortrait == card.name || companion.castStatus != nil {
                ProgressView().tint(Self.paper)
            } else {
                Image(systemName: "person.fill").font(.system(size: side * 0.45)).foregroundStyle(Self.paper.opacity(0.25))
            }
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .padding(7)
        .background(Self.paper, in: TornPaper(seed: seed + 11)) // the paper rim the portrait was cut from
        .shadow(color: .black.opacity(0.55), radius: 14, y: 8)
        .accessibilityHidden(true)
    }

    private func bubble(_ card: XRayCard, tailLeft: Bool, full: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(card.name).font(typeface.font(size: full ? 28 : 19).weight(.bold))
            Text(card.role).font(.system(full ? .body : .footnote, design: .serif).italic()).opacity(0.65)
            Text(card.summary).font(full ? typeface.companionFont : .system(.subheadline, design: .serif))
                .lineLimit(full ? nil : 3).lineSpacing(full ? 4 : 1).fixedSize(horizontal: false, vertical: true)
            if full {
                HStack(spacing: 8) {
                    Button("Ask about \(card.name)", systemImage: "pencil") {
                        focused = nil; companion.showingCast = false; companion.whoIs(card.name)
                    }
                    .buttonStyle(.glassProminent).buttonBorderShape(.capsule)
                    .disabled(companion.isWorking)
                    Button("Preview Passage", systemImage: "book.pages") {
                        focused = nil
                        Task { await companion.previewPassage(matching: card.name, label: card.name) }
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    if companion.library != nil {
                        Button("Create Scene", systemImage: "wand.and.stars") {
                            focused = nil
                            companion.openSceneComposer(
                                entryKey: SceneComposerService.entryKey(for: card.name),
                                kind: .portrait,
                                title: card.name,
                                summary: "\(card.role). \(card.summary)"
                            )
                        }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    }
                }
                .padding(.top, 10)
                Text("Save Passage / Return — previewing holds your reading place.")
                    .font(.caption2)
                    .opacity(0.65)
            }
        }
        .foregroundStyle(Self.ink)
        .padding(.horizontal, full ? 22 : 16).padding(.top, (full ? 18 : 12) + 16).padding(.bottom, full ? 18 : 12)
        .background(SpeechBubble(tailLeft: tailLeft).fill(Self.paper).shadow(color: .black.opacity(0.35), radius: 8, y: 4))
    }

    /// The tapped character, big and centred, with everything known about them.
    private func spotlight(_ card: XRayCard, size: CGSize) -> some View {
        let side = min(size.width * 0.62, size.height * 0.45)
        return ZStack {
            Color.black.opacity(0.6).ignoresSafeArea().onTapGesture { focused = nil }
            VStack(spacing: -24) {
                cutout(card, side: side, seed: 3).rotationEffect(.degrees(-2))
                bubble(card, tailLeft: false, full: true).frame(maxWidth: min(size.width * 0.8, 560)).rotationEffect(.degrees(1))
            }
            .padding(.bottom, 60)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
    }

    private var empty: some View {
        Text(companion.findingLore ? (companion.status ?? "Finding the characters…")
             : Companion.unavailableReason ?? "No characters stand out yet in what you've read.")
            .font(typeface.companionFont).foregroundStyle(Self.ink).multilineTextAlignment(.center)
            .padding(24).frame(maxWidth: 420)
            .background(SpeechBubble(tailLeft: true).fill(Self.paper))
    }

    @ViewBuilder private var bottom: some View {
        let canDraw = Gemini.key != nil && Companion.unavailableReason == nil && !people.isEmpty && focused == nil
        let needsKey = Gemini.key == nil && Companion.unavailableReason == nil && !people.isEmpty && focused == nil
        if canDraw || needsKey || companion.castStatus != nil || companion.portraitError != nil {
            VStack(spacing: 10) {
                if let status = companion.castStatus {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text(status).font(.caption).foregroundStyle(.secondary) }
                        .padding(.horizontal, 12).padding(.vertical, 8).glassEffect(.regular, in: .capsule)
                } else if let error = companion.portraitError {
                    Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        .padding(.horizontal, 12).padding(.vertical, 8).glassEffect(.regular, in: .capsule)
                }
                if canDraw {
                    let missing = people.filter { companion.portraits[$0.name] == nil }.count
                    let n = min(missing, Companion.castSize)
                    Button(missing == 0 ? "Redraw Cast" : n == 1 ? "Draw Portrait" : "Draw \(n) Portraits", systemImage: "person.3") {
                        Task { if let key = Gemini.key { await companion.drawCast(key: key) } }
                    }
                    .buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.large)
                    .disabled(companion.isWorking || companion.castStatus != nil || companion.drawingPortrait != nil)
                } else if needsKey {
                    Button("Add a Gemini Key to Draw Portraits", systemImage: "key") { addingKey = true }
                        .buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.large)
                }
            }
            .sheet(isPresented: $addingKey) { GeminiKeySheet() }
            .padding(.bottom, 8)
        }
    }
}

/// A square with slightly ragged edges, as if cut or torn from a magazine. Same seed, same edge.
struct TornPaper: Shape {
    let seed: Int

    func path(in r: CGRect) -> Path {
        var rng = UInt64(truncatingIfNeeded: seed &* 2654435761 &+ 12345)
        func jitter() -> CGFloat { // xorshift: fixed per seed, so the edge doesn't wobble on redraw
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
            return CGFloat(rng % 1000) / 1000 - 0.5
        }
        let steps = 14, amp = min(r.width, r.height) * 0.012
        let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        var p = Path()
        p.move(to: corners[0])
        for side in 0..<4 {
            let a = corners[side], b = corners[(side + 1) % 4]
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let o = i == steps ? 0 : jitter() * amp * 2 // corners stay put
                let nx = side % 2 == 0 ? 0 : o, ny = side % 2 == 0 ? o : 0
                p.addLine(to: CGPoint(x: a.x + (b.x - a.x) * t + nx, y: a.y + (b.y - a.y) * t + ny))
            }
        }
        p.closeSubpath()
        return p
    }
}

/// A rounded speech bubble with its tail on the top edge, pointing up at the speaker's portrait.
struct SpeechBubble: Shape {
    let tailLeft: Bool

    func path(in r: CGRect) -> Path {
        let body = CGRect(x: r.minX, y: r.minY + 16, width: r.width, height: r.height - 16)
        var p = Path(roundedRect: body, cornerRadius: 22)
        let x = tailLeft ? body.minX + 40 : body.maxX - 40
        p.move(to: CGPoint(x: x - 13, y: body.minY + 1))
        p.addQuadCurve(to: CGPoint(x: x + (tailLeft ? -14 : 14), y: r.minY), control: CGPoint(x: x - 3, y: body.minY - 6))
        p.addQuadCurve(to: CGPoint(x: x + 13, y: body.minY + 1), control: CGPoint(x: x + 3, y: body.minY - 8))
        p.closeSubpath()
        return p
    }
}
