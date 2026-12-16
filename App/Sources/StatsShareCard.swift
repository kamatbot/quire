// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI

/// Nocturne "Reading Wrapped" share card rendered from `ReadingStatsSummary`.
struct ReadingStatsShareCard: View {
    let summary: ReadingStatsSummary
    let goalMinutes: Int

    private var hoursText: String {
        let hours = Double(summary.totalSeconds) / 3600.0
        return hours >= 10 ? String(format: "%.0f hrs", hours) : String(format: "%.1f hrs", hours)
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.10, blue: 0.14), Color(red: 0.04, green: 0.05, blue: 0.07)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [CardInk.gold.opacity(0.18), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 360
            )

            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("READING LOG")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(2)
                        .foregroundStyle(CardInk.gold)
                    Text("My Reading") // the card shows all-time stats, not the selected timeframe
                        .font(.system(size: 30, weight: .semibold, design: .serif))
                        .foregroundStyle(CardInk.primary)
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    statTile("Total Read", hoursText, "clock.fill")
                    statTile("Current Streak", "\(summary.currentStreak)d", "flame.fill")
                    statTile("Best Streak", "\(summary.longestStreak)d", "trophy.fill")
                    statTile("Finished", "\(summary.booksFinishedTotal)", "checkmark.seal.fill")
                }

                if !summary.topAuthors.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("TOP AUTHORS")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(1.6)
                            .foregroundStyle(CardInk.secondary)
                        ForEach(Array(summary.topAuthors.prefix(3).enumerated()), id: \.element.id) { index, author in
                            HStack {
                                Text("\(index + 1). \(author.name)")
                                    .font(.system(size: 15, weight: .medium, design: .serif))
                                    .foregroundStyle(CardInk.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(author.count) \(author.count == 1 ? "book" : "books")")
                                    .font(.system(size: 13).monospacedDigit())
                                    .foregroundStyle(CardInk.secondary)
                            }
                        }
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(CardInk.rule, lineWidth: 1))
                }

                if !summary.topTags.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(summary.topTags.prefix(4)) { tag in
                            Text(tag.name)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(CardInk.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.08), in: .capsule)
                        }
                    }
                }

                Spacer(minLength: 0)

                Rectangle().fill(CardInk.rule).frame(height: 1)

                HStack {
                    Text("\(goalMinutes) min daily goal · \(summary.booksFinishedThisYear) finished this year")
                        .font(.system(size: 12))
                        .foregroundStyle(CardInk.secondary)
                    Spacer()
                    Text("Tracked in Quire")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CardInk.gold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(CardInk.gold.opacity(0.14), in: .capsule)
                }
            }
            .padding(32)
            .background(Color.white.opacity(0.04), in: .rect(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(CardInk.rule, lineWidth: 1))
            .padding(24)
        }
        .frame(width: 540, height: 675)
    }

    private func statTile(_ label: String, _ value: String, _ icon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(label, systemImage: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(CardInk.gold)
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(CardInk.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(CardInk.rule, lineWidth: 1))
    }
}

enum WrappedCardFormat: String, CaseIterable, Identifiable, Sendable {
    case story
    case square

    var id: Self { self }

    var label: String {
        switch self {
        case .story: "9:16 Story"
        case .square: "1:1 Square"
        }
    }

    var size: CGSize {
        switch self {
        case .story: CGSize(width: 540, height: 960)
        case .square: CGSize(width: 540, height: 540)
        }
    }
}

// PNGs have a fixed dark background, even when the app or ImageRenderer uses light mode.
private enum CardInk {
    static let primary = Color(red: 1, green: 0.97, blue: 0.89)
    static let secondary = Color(red: 0.79, green: 0.84, blue: 0.84)
    static let gold = Color(red: 0.96, green: 0.80, blue: 0.51)
    static let rule = Color.white.opacity(0.17)
}

/// Offline export card for Monthly & Annual Reading Wrapped (9:16 Story or 1:1 Square).
struct WrappedShareCard: View {
    let report: ReadingWrappedReport
    let format: WrappedCardFormat
    var includeBookTitles: Bool = false
    var byline: String? = nil
    var quote: String? = nil
    var quoteAttribution: String? = nil
    var includePersonality: Bool = false

    private var cleanByline: String? {
        guard let trimmed = byline?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private var cleanQuote: String? {
        guard let trimmed = quote?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private var isStory: Bool { format == .story }

    private var showTitles: Bool { includeBookTitles && !report.finishedBooks.isEmpty }
    private var compact: Bool { !isStory && (showTitles || cleanQuote != nil) }

    var body: some View {
        VStack(spacing: isStory ? 22 : (compact ? 11 : 16)) {
            VStack(spacing: 6) {
                heading("MY READING RECAP")
                Text(report.period.label)
                    .font(.system(size: compact ? 36 : 49, weight: .semibold, design: .serif))
                    .lineLimit(1).minimumScaleFactor(0.6)
                if let cleanByline {
                    Text(cleanByline)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(CardInk.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }

            // Let the illustration yield space to the selected text on dense square cards.
            Bookplate().layoutPriority(-1)

            VStack(spacing: compact ? 8 : 14) {
                HStack(spacing: 0) {
                    metric("Time read", formattedMinutes(report.activeReadingMinutes))
                    metric("Active days", "\(report.activeDays)")
                    metric("Books finished", "\(report.finishedCount)")
                }
                if report.activeListeningMinutes > 0 {
                    Label("\(formattedMinutes(report.activeListeningMinutes)) listening", systemImage: "headphones")
                        .font(.system(size: compact ? 13 : 16, weight: .medium))
                        .foregroundStyle(CardInk.secondary)
                }
            }

            if includePersonality {
                VStack(spacing: 5) {
                    Text(report.personality.title)
                        .font(.system(size: compact ? 22 : 29, weight: .medium, design: .serif).italic())
                        .foregroundStyle(CardInk.gold)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    if isStory {
                        Text(report.personality.summary)
                            .font(.system(size: 16))
                            .foregroundStyle(CardInk.secondary)
                            .lineLimit(2).minimumScaleFactor(0.8)
                    }
                }
            }

            if showTitles {
                VStack(spacing: isStory ? 6 : 3) {
                    heading("FROM MY SHELF")
                    ForEach(report.finishedBooks.prefix(isStory ? 6 : 3)) { book in
                        Text(book.title)
                            .font(.system(size: isStory ? 20 : 16, design: .serif))
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
            }

            if let cleanQuote {
                VStack(spacing: 5) {
                    Text("“\(cleanQuote)”")
                        .font(.system(size: isStory ? 22 : 18, design: .serif).italic())
                        .lineLimit(isStory ? 7 : 4).minimumScaleFactor(0.75)
                    if let quoteAttribution, !quoteAttribution.isEmpty {
                        Text("— \(quoteAttribution)")
                            .font(.system(size: isStory ? 15 : 13))
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .foregroundStyle(CardInk.secondary)
                    }
                }
            }

            HStack(spacing: 14) {
                Rectangle().fill(CardInk.gold.opacity(0.5)).frame(height: 1)
                Text("Quire")
                    .font(.system(size: 21, weight: .semibold, design: .serif))
                    .foregroundStyle(CardInk.gold)
                Rectangle().fill(CardInk.gold.opacity(0.5)).frame(height: 1)
            }
        }
        .foregroundStyle(CardInk.primary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 34)
        .padding(.vertical, isStory ? 52 : 28)
        .frame(width: format.size.width, height: format.size.height)
        .overlay(Rectangle().strokeBorder(CardInk.gold.opacity(0.46)).padding(12))
        .background(RadialGradient(
            colors: [Color(red: 0.11, green: 0.29, blue: 0.31), Color(red: 0.03, green: 0.08, blue: 0.13)],
            center: UnitPoint(x: 0.5, y: 0.35), startRadius: 0, endRadius: isStory ? 490 : 340
        ))
    }

    private func heading(_ label: String) -> some View {
        Text(label)
            .font(.system(size: isStory ? 14 : 11, weight: .bold))
            .tracking(2.5)
            .foregroundStyle(CardInk.gold)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: compact ? 32 : 42, weight: .medium, design: .serif))
                .minimumScaleFactor(0.5)
            Text(label)
                .font(.system(size: compact ? 14 : 16, weight: .medium))
                .foregroundStyle(CardInk.secondary)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity)
    }

    /// A rising moon and an open book, drawn in a centered 300 × 200 coordinate space.
    private struct Bookplate: View {
        var body: some View {
            Canvas { context, size in
                let scale = min(size.width / 300, size.height / 200)
                guard size.height >= 44 else { return }
                context.translateBy(x: size.width / 2, y: size.height / 2)
                context.scaleBy(x: scale, y: scale)
                let gold = GraphicsContext.Shading.color(CardInk.gold)
                let moon = Path(ellipseIn: CGRect(x: -46, y: -66, width: 92, height: 92))
                context.fill(moon, with: .linearGradient(
                    Gradient(colors: [CardInk.primary, CardInk.gold]),
                    startPoint: CGPoint(x: 0, y: -66), endPoint: CGPoint(x: 0, y: 26)
                ))
                for radius in [55, 63] as [CGFloat] {
                    context.stroke(Path(ellipseIn: CGRect(x: -radius, y: -20 - radius,
                                                          width: 2 * radius, height: 2 * radius)),
                                   with: .color(CardInk.gold.opacity(0.5)), lineWidth: 0.7)
                }
                for direction in [-1, 1] as [CGFloat] {
                    var side = context
                    side.scaleBy(x: direction, y: 1)
                    for (x, y, r): (CGFloat, CGFloat, CGFloat) in [(83, -46, 8), (115, -14, 4), (60, -78, 3)] {
                        var star = Path()
                        star.move(to: CGPoint(x: x, y: y - r))
                        star.addLine(to: CGPoint(x: x + r / 2, y: y))
                        star.addLine(to: CGPoint(x: x, y: y + r))
                        star.addLine(to: CGPoint(x: x - r / 2, y: y))
                        star.closeSubpath()
                        side.fill(star, with: gold)
                    }
                    for i in (0...4).reversed() {
                        let offset = CGFloat(i * 6)
                        var page = Path()
                        page.move(to: CGPoint(x: 0, y: 45 + offset))
                        page.addQuadCurve(to: CGPoint(x: 87 + offset, y: 4 + offset * 1.5),
                                          control: CGPoint(x: 28, y: -5 + offset))
                        page.addLine(to: CGPoint(x: 114 + offset, y: 45 + offset * 1.4))
                        page.addQuadCurve(to: CGPoint(x: 0, y: 82),
                                          control: CGPoint(x: 52, y: 34 + offset * 1.4))
                        page.closeSubpath()
                        side.fill(page, with: .color(Color(red: 0.05, green: 0.16, blue: 0.19)))
                        side.stroke(page, with: gold, lineWidth: i == 4 ? 3 : 1.4)
                    }
                }
            }
        }
    }

    private func formattedMinutes(_ minutes: Int) -> String {
        let hours = minutes / 60
        let rem = minutes % 60
        if hours > 0 {
            return rem > 0 ? "\(hours)h \(rem)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }
}

/// Offline export card for Reader Type portrait.
struct PortraitShareCard: View {
    let personality: ReaderPersonality
    var periodLabel: String? = nil
    var byline: String? = nil

    private var cleanByline: String? {
        guard let trimmed = byline?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.10, blue: 0.14), Color(red: 0.04, green: 0.05, blue: 0.07)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [CardInk.gold.opacity(0.22), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 360
            )

            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(periodLabel.map { "READER TYPE · \($0.uppercased())" } ?? "READER TYPE")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(2)
                        .foregroundStyle(CardInk.gold)
                    Text(personality.title)
                        .font(.system(size: 32, weight: .semibold, design: .serif))
                        .foregroundStyle(CardInk.primary)
                    if let cleanByline {
                        Text(cleanByline)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(CardInk.secondary)
                    }
                }

                Text(personality.summary)
                    .font(.system(size: 17, design: .serif))
                    .foregroundStyle(CardInk.primary.opacity(0.92))
                    .lineSpacing(4)

                if !personality.reasons.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("WHY THIS FITS")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(1.6)
                            .foregroundStyle(CardInk.gold)
                        ForEach(Array(personality.reasons.prefix(3).enumerated()), id: \.offset) { _, reason in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "sparkle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(CardInk.gold)
                                    .padding(.top, 2)
                                Text(reason)
                                    .font(.system(size: 14))
                                    .foregroundStyle(CardInk.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(CardInk.rule, lineWidth: 1))
                }

                Spacer(minLength: 0)

                Rectangle().fill(CardInk.rule).frame(height: 1)

                HStack {
                    Text("Explainable from local activity")
                        .font(.system(size: 12))
                        .foregroundStyle(CardInk.secondary)
                    Spacer()
                    Text("Quire Portrait")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CardInk.gold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(CardInk.gold.opacity(0.14), in: .capsule)
                }
            }
            .padding(32)
            .background(Color.white.opacity(0.04), in: .rect(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(CardInk.rule, lineWidth: 1))
            .padding(24)
        }
        .frame(width: 540, height: 675)
    }
}

/// Offline export card for local-only Shelf Roast.
struct ShelfRoastShareCard: View {
    let roast: ShelfRoast

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.11, green: 0.08, blue: 0.10), Color(red: 0.04, green: 0.05, blue: 0.07)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [CardInk.gold.opacity(0.18), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 360
            )

            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("SHELF ROAST")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(2)
                        .foregroundStyle(CardInk.gold)
                    Text(roast.headline)
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(CardInk.primary)
                        .lineLimit(2)
                }

                Text(roast.line)
                    .font(.system(size: 18, design: .serif))
                    .foregroundStyle(CardInk.primary.opacity(0.92))
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)

                if !roast.booksReferenced.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("SELECTED TITLES")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(1.6)
                            .foregroundStyle(CardInk.secondary)
                        ForEach(Array(roast.booksReferenced.prefix(6).enumerated()), id: \.offset) { idx, title in
                            Text("\(idx + 1). \(title)")
                                .font(.system(size: 13, weight: .medium, design: .serif))
                                .foregroundStyle(CardInk.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(CardInk.rule, lineWidth: 1))
                }

                Spacer(minLength: 0)

                Rectangle().fill(CardInk.rule).frame(height: 1)

                HStack {
                    Text(roast.disclaimer)
                        .font(.system(size: 10))
                        .foregroundStyle(CardInk.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text("Quire")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CardInk.gold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(CardInk.gold.opacity(0.14), in: .capsule)
                }
            }
            .padding(32)
            .background(Color.white.opacity(0.04), in: .rect(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(CardInk.rule, lineWidth: 1))
            .padding(24)
        }
        .frame(width: 540, height: 675)
    }
}
