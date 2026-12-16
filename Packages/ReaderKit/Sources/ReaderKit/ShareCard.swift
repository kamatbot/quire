// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import SwiftUI
import UniformTypeIdentifiers
import AppKit

/// Transferable PNG image representation for sharing generated Nocturne cards.
public struct ShareCardImage: Transferable, Sendable {
    public let data: Data

    public init(data: Data) {
        self.data = data
    }

    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.data }
    }
}

/// Renders SwiftUI marketing/social cards into high-resolution PNG bytes on macOS and iOS.
@MainActor
public enum ShareCardRenderer {
    public static func renderPNG<V: View>(
        _ view: V,
        proposedSize: CGSize? = nil,
        scale: CGFloat = 2.0
    ) -> Data? {
        let renderer = ImageRenderer(content: view)
        if let proposedSize {
            renderer.proposedSize = ProposedViewSize(proposedSize)
        }
        renderer.scale = scale
        renderer.isOpaque = true

        guard let nsImage = renderer.nsImage,
              let tiff = nsImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    static func swiftUIImage(from data: Data) -> Image? {
        NSImage(data: data).map(Image.init(nsImage:))
    }
}

private enum CardPalette {
    static let bgTop = Color(red: 0.08, green: 0.10, blue: 0.14)
    static let bgBottom = Color(red: 0.04, green: 0.05, blue: 0.07)
    static let surface = Color.white.opacity(0.05)
    static let border = Color.white.opacity(0.12)
    static let gold = Color(red: 0.87, green: 0.69, blue: 0.34)
    static let ink = Color(red: 0.96, green: 0.95, blue: 0.92)
    static let muted = Color(red: 0.70, green: 0.72, blue: 0.76)
}

/// 1080x1350 Nocturne quote card for a highlight or passage.
public struct QuoteShareCard: View {
    public let quote: String
    public let bookTitle: String
    public let authors: String?
    public let note: String?
    public let coverData: Data?

    public init(quote: String, bookTitle: String, authors: String? = nil, note: String? = nil, coverData: Data? = nil) {
        self.quote = quote
        self.bookTitle = bookTitle
        self.authors = authors
        self.note = note
        self.coverData = coverData
    }

    private var quoteFontSize: CGFloat {
        let len = quote.count
        if len < 90 { return 30 }
        if len < 180 { return 25 }
        if len < 300 { return 21 }
        return 18
    }

    public var body: some View {
        ZStack {
            LinearGradient(colors: [CardPalette.bgTop, CardPalette.bgBottom], startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [CardPalette.gold.opacity(0.16), .clear], center: .topTrailing, startRadius: 20, endRadius: 380)

            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 8) {
                    Image(systemName: "quote.opening")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(CardPalette.gold)
                    Text("HIGHLIGHT")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(2)
                        .foregroundStyle(CardPalette.gold)
                    Spacer()
                }

                Text("“\(quote)”")
                    .font(.system(size: quoteFontSize, weight: .regular, design: .serif))
                    .foregroundStyle(CardPalette.ink)
                    .lineSpacing(5)
                    .lineLimit(11)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    Text(note)
                        .font(.system(size: 14, weight: .regular, design: .serif).italic())
                        .foregroundStyle(CardPalette.muted)
                        .lineLimit(3)
                        .padding(.leading, 12)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(CardPalette.gold.opacity(0.65)).frame(width: 2)
                        }
                }

                Spacer(minLength: 8)

                Rectangle().fill(CardPalette.border).frame(height: 1)

                HStack(spacing: 14) {
                    if let coverData, let cover = ShareCardRenderer.swiftUIImage(from: coverData) {
                        cover
                            .resizable()
                            .scaledToFill()
                            .frame(width: 44, height: 64)
                            .clipShape(.rect(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(CardPalette.border, lineWidth: 1))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(bookTitle)
                            .font(.system(size: 16, weight: .semibold, design: .serif))
                            .foregroundStyle(CardPalette.ink)
                            .lineLimit(2)
                        if let authors, !authors.isEmpty {
                            Text(authors)
                                .font(.system(size: 13))
                                .foregroundStyle(CardPalette.muted)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Text("Read in Quire")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CardPalette.gold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(CardPalette.gold.opacity(0.14), in: .capsule)
                }
            }
            .padding(36)
            .background(CardPalette.surface, in: .rect(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(CardPalette.border, lineWidth: 1))
            .padding(28)
        }
        .frame(width: 540, height: 675)
    }
}

/// Portrait card of the story's painted characters.
struct CastShareCard: View {
    struct Entry: Identifiable {
        let id: String
        let name: String
        let role: String
        let imageData: Data?
    }

    let bookTitle: String
    let entries: [Entry]

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.12, green: 0.09, blue: 0.08), CardPalette.bgBottom], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("DRAMATIS PERSONAE")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(2)
                        .foregroundStyle(CardPalette.gold)
                    Text("The Cast of \(bookTitle)")
                        .font(.system(size: 24, weight: .semibold, design: .serif))
                        .foregroundStyle(CardPalette.ink)
                        .lineLimit(2)
                }

                let shown = Array(entries.prefix(6))
                let cols = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]
                LazyVGrid(columns: cols, spacing: 16) {
                    ForEach(shown) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            Group {
                                if let data = entry.imageData, let img = ShareCardRenderer.swiftUIImage(from: data) {
                                    img.resizable().scaledToFill()
                                } else {
                                    Rectangle()
                                        .fill(Color.white.opacity(0.08))
                                        .overlay {
                                            Image(systemName: "person.fill")
                                                .font(.system(size: 32))
                                                .foregroundStyle(CardPalette.muted.opacity(0.5))
                                        }
                                }
                            }
                            .frame(height: 150)
                            .clipShape(.rect(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(CardPalette.gold.opacity(0.35), lineWidth: 1))

                            Text(entry.name)
                                .font(.system(size: 13, weight: .semibold, design: .serif))
                                .foregroundStyle(CardPalette.ink)
                                .lineLimit(1)
                            Text(entry.role)
                                .font(.system(size: 11, design: .serif).italic())
                                .foregroundStyle(CardPalette.muted)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 0)

                HStack {
                    Text("Painted behind my bookmark")
                        .font(.system(size: 12))
                        .foregroundStyle(CardPalette.muted)
                    Spacer()
                    Text("Painted in Quire")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CardPalette.gold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(CardPalette.gold.opacity(0.14), in: .capsule)
                }
            }
            .padding(32)
        }
        .frame(width: 540, height: 675)
    }
}

/// Landscape antique atlas share card.
struct WorldMapShareCard: View {
    let bookTitle: String
    let mapImage: CGImage

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.11, green: 0.09, blue: 0.08), CardPalette.bgBottom], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("LIVING ATLAS")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(2)
                            .foregroundStyle(CardPalette.gold)
                        Text("The World of \(bookTitle)")
                            .font(.system(size: 22, weight: .semibold, design: .serif))
                            .foregroundStyle(CardPalette.ink)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text("Mapped in Quire")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CardPalette.gold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(CardPalette.gold.opacity(0.14), in: .capsule)
                }

                Image(decorative: mapImage, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(.rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(CardPalette.gold.opacity(0.35), lineWidth: 1.5))
            }
            .padding(28)
        }
        .frame(width: 675, height: 540)
    }
}

struct QuoteCardPresentation: Identifiable {
    let id = UUID()
    let title: String
    let pngData: Data
}

enum QuoteShareSupport {
    /// Formats a plain-text quote share excluding any private user note by default.
    static func quoteOnlyShareText(quote: String, bookTitle: String, authors: String?) -> String {
        let cleanQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuote.isEmpty else { return "" }
        let cleanTitle = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAuthors = authors?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var attribution = cleanTitle
        if !cleanAuthors.isEmpty {
            attribution = attribution.isEmpty ? cleanAuthors : "\(attribution) — \(cleanAuthors)"
        }
        if attribution.isEmpty {
            return "“\(cleanQuote)”"
        }
        return "“\(cleanQuote)”\n— \(attribution)"
    }

    @MainActor
    static func quoteCardPresentation(
        quote: String,
        bookTitle: String,
        authors: String?,
        coverData: Data?
    ) -> QuoteCardPresentation? {
        let card = QuoteShareCard(
            quote: quote,
            bookTitle: bookTitle,
            authors: authors,
            coverData: coverData
        )
        guard let pngData = ShareCardRenderer.renderPNG(card) else { return nil }
        return QuoteCardPresentation(
            title: "Quote Card",
            pngData: pngData
        )
    }

    @MainActor
    static func quoteWithNoteImagePresentation(
        quote: String,
        bookTitle: String,
        authors: String?,
        note: String,
        coverData: Data?
    ) -> QuoteCardPresentation? {
        let card = QuoteShareCard(
            quote: quote,
            bookTitle: bookTitle,
            authors: authors,
            note: note,
            coverData: coverData
        )
        guard let pngData = ShareCardRenderer.renderPNG(card) else { return nil }
        return QuoteCardPresentation(
            title: "Quote + Note Card",
            pngData: pngData
        )
    }
}

/// Preview sheet showing a rendered PNG card with native ShareLink.
public struct ShareCardPreviewSheet: View {
    public let title: String
    public let pngData: Data
    @Environment(\.dismiss) private var dismiss

    public init(title: String, pngData: Data) {
        self.title = title
        self.pngData = pngData
    }

    public var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
            }
            if let image = ShareCardRenderer.swiftUIImage(from: pngData) {
                image
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 420)
                    .clipShape(.rect(cornerRadius: 16))
                    .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
            }
            ShareLink(
                item: ShareCardImage(data: pngData),
                preview: SharePreview(title, image: ShareCardRenderer.swiftUIImage(from: pngData) ?? Image(systemName: "photo"))
            ) {
                Label("Share Image", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(20)
        .frame(minWidth: 420)
    }
}
