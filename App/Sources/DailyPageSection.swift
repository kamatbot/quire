// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import ReaderKit
import SwiftUI

/// Daily Return-Visit section shown at the top of the `Reading` scope.
/// Suppresses every optional module when nil or disabled, and never blocks offline Resume Reading.
struct DailyPageSection: View {
    let library: Library
    let fallbackCurrentBook: BookSummary?
    let showLeadCard: Bool
    let open: (String) -> Void
    let catchUp: (BookSummary) -> Void
    let openRescue: () -> Void
    let openAskLibrary: () -> Void
    let openGarden: () -> Void

    @Bindable private var log = ReadingLog.shared
    @AppStorage(QuirePreferenceKeys.hideGarden) private var hideGarden = false
    @AppStorage(QuirePreferenceKeys.journalResurfacingEnabled) private var journalResurfacingEnabled = true
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var snapshot = DailyPageSnapshot()
    @State private var quoteLine: DailySavedLine?
    @State private var loaded = false
    @State private var refreshNonce = 0

    private var leadBook: BookSummary? {
        snapshot.currentBook ?? fallbackCurrentBook
    }

    private var estimatedMinutesForLeadBook: Int? {
        guard let leadBook,
              snapshot.currentBook?.id == leadBook.id,
              let mins = snapshot.estimatedRemainingMinutes,
              mins > 0 else {
            return nil
        }
        return mins
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showLeadCard, let book = leadBook {
                leadBookCard(book)
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    dailyGoalCard
                    Spacer(minLength: 8)
                    quickActionPills
                }
                VStack(alignment: .leading, spacing: 10) {
                    dailyGoalCard
                    quickActionPills
                }
            }

            if !showLeadCard, leadBook != nil, estimatedMinutesForLeadBook != nil {
                HStack(spacing: 10) {
                    if let mins = estimatedMinutesForLeadBook {
                        Label(RescueDisplayHelpers.formatMinutes(mins), systemImage: "hourglass")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Nocturne.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Nocturne.wash.opacity(0.06), in: .capsule)
                    }
                }
            }

            if journalResurfacingEnabled, let line = snapshot.resurfacedLine {
                savedLineCard(line)
            }

            if let neglected = snapshot.neglectedBook {
                neglectedBookCard(neglected)
            }
        }
        .padding(.vertical, 4)
        .sheet(item: $quoteLine) { QuoteCardPreview(library: library, line: $0) }
        .task(id: RefreshTaskKey(
            goalMinutes: log.goalMinutes,
            resurfacing: journalResurfacingEnabled,
            fallbackId: fallbackCurrentBook?.id,
            nonce: refreshNonce
        )) {
            await loadSnapshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: Library.copiesChanged)) { _ in
            refreshNonce += 1
        }
    }

    private struct RefreshTaskKey: Hashable {
        var goalMinutes: Int
        var resurfacing: Bool
        var fallbackId: String?
        var nonce: Int
    }

    private func loadSnapshot() async {
        let goalSeconds = max(1, log.goalMinutes) * 60
        do {
            let next = try await library.dailyPageSnapshot(
                dailyGoalSeconds: goalSeconds,
                includeResurfacedLine: journalResurfacingEnabled
            )
            guard !Task.isCancelled else { return }
            snapshot = next
            loaded = true
        } catch {
            loaded = true
        }
    }

    // MARK: - Subviews

    private func leadBookCard(_ book: BookSummary) -> some View {
        HStack(spacing: 14) {
            CoverImage(book: book, library: library, maxPixel: 180)
                .frame(width: 56)
                .shadow(color: .black.opacity(0.35), radius: 8, y: 4)

            VStack(alignment: .leading, spacing: 6) {
                Text("CONTINUE READING")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1.4)
                    .foregroundStyle(Nocturne.goldText)

                Text(book.title)
                    .font(.system(.headline, design: .serif, weight: .semibold))
                    .foregroundStyle(Nocturne.textPrimary)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    if !book.authors.isEmpty {
                        Text(book.authors)
                            .lineLimit(1)
                    }
                    if let progress = book.progress, progress > 0 {
                        Text("· \(Int((progress * 100).rounded()))%")
                            .monospacedDigit()
                    }
                    if let mins = estimatedMinutesForLeadBook {
                        Text("· \(RescueDisplayHelpers.formatMinutes(mins))")
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(Nocturne.textSecondary)

                HStack(spacing: 8) {
                    Button {
                        open(book.id)
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(SilverPillStyle())

                    Button {
                        catchUp(book)
                    } label: {
                        Label("Catch Me Up", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(GoldPillStyle())
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .dailyCard()
    }

    private var dailyGoalCard: some View {
        let goalSeconds = max(1, snapshot.dailyGoalSeconds)
        let todaySeconds = snapshot.todaySeconds
        let progress = min(1.0, Double(todaySeconds) / Double(goalSeconds))
        let todayMinutes = todaySeconds / 60
        let goalMinutes = max(1, goalSeconds / 60)
        let status = todaySeconds >= goalSeconds ? "Goal met" : "\(max(1, (goalSeconds - todaySeconds + 59) / 60))m left"

        return HStack(spacing: 12) {
            ZStack {
                Circle().stroke(Nocturne.wash.opacity(0.12), lineWidth: 4.5)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(Nocturne.gold, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(todayMinutes)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Nocturne.textPrimary)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                Text("Today’s Goal · \(todayMinutes) / \(goalMinutes) min")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Nocturne.textPrimary)
                HStack(spacing: 6) {
                    Text(status)
                        .foregroundStyle(todaySeconds >= goalSeconds ? Nocturne.goldText : Nocturne.textSecondary)
                    if snapshot.currentStreak > 0 {
                        Text("· \(snapshot.currentStreak)-day streak")
                            .foregroundStyle(Nocturne.goldText)
                    }
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .dailyCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Today's reading goal, \(todayMinutes) of \(goalMinutes) minutes, \(status)")
    }

    private var quickActionPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button(action: openRescue) {
                    Label("Finish a Book", systemImage: "bookmark.circle")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 34)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(Nocturne.gold)

                Button(action: openAskLibrary) {
                    Label("Ask Library", systemImage: "text.magnifyingglass")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 34)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(.gray)

                if !hideGarden {
                    Button(action: openGarden) {
                        Label("Reading Garden", systemImage: "leaf")
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 34)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(.green)
                }
            }
        }
    }

    private func savedLineCard(_ line: DailySavedLine) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "quote.opening").font(.caption)
                Text("SAVED LINE")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1.4)
                Spacer()
                Button { quoteLine = line } label: {
                    Label("Quote Card", systemImage: "text.quote")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 36)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Preview this line as a Quote Card")
            }
            .foregroundStyle(Nocturne.goldText)

            Button {
                ReaderDetourBridge.shared.queue(
                    bookId: line.bookId,
                    locatorJSON: line.locator,
                    searchFallback: line.quoteText,
                    isDetour: true
                )
                open(line.bookId)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("“\(line.quoteText)”")
                        .font(.system(.callout, design: .serif))
                        .foregroundStyle(Nocturne.textPrimary.opacity(0.94))
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                    HStack {
                        Text(line.bookAuthors.isEmpty ? line.bookTitle : "\(line.bookTitle) · \(line.bookAuthors)")
                            .font(.caption)
                            .foregroundStyle(Nocturne.textSecondary)
                            .lineLimit(1)
                        Spacer()
                        Text("Revisit")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Nocturne.textTertiary)
                            .fixedSize()
                    }
                }.contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dailyCard()
    }

    private func neglectedBookCard(_ candidate: RescueBookCandidate) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                neglectedInfo(candidate)
                Spacer(minLength: 8)
                neglectedActions(candidate)
            }
            VStack(alignment: .leading, spacing: 10) {
                neglectedInfo(candidate)
                neglectedActions(candidate)
            }
        }
        .padding(14)
        .dailyCard()
    }

    private func neglectedInfo(_ candidate: RescueBookCandidate) -> some View {
        HStack(spacing: 12) {
            CoverImage(book: candidate.book, library: library, maxPixel: 120)
                .frame(width: 38)

            VStack(alignment: .leading, spacing: 3) {
                Text("PICK BACK UP")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1.4)
                    .foregroundStyle(Nocturne.goldText)
                Text(candidate.book.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Nocturne.textPrimary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(candidate.reasonLabel)
                    if let time = RescueDisplayHelpers.formattedRemainingTime(for: candidate) {
                        Text("· \(time)")
                    }
                }
                .font(.caption)
                .foregroundStyle(Nocturne.textSecondary)
                .lineLimit(1)
            }
        }
    }

    private func neglectedActions(_ candidate: RescueBookCandidate) -> some View {
        HStack(spacing: 8) {
            Button {
                open(candidate.book.id)
            } label: {
                Text("Resume")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(Nocturne.gold)

            Button("Finish a Book", action: openRescue)
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)

            Button {
                Task {
                    try? await library.dismissRescueSuggestion(bookId: candidate.book.id)
                    refreshNonce += 1
                }
            } label: {
                Text("Dismiss")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Nocturne.textSecondary)
        }
    }
}

private extension View {
    func dailyCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return background(Nocturne.panel.opacity(0.72), in: shape)
            .overlay(shape.strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }
}
