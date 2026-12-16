// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Charts
import LibraryCore
import ReaderKit
import SwiftUI
import UserNotifications

struct ReadingStatsView: View {
    let library: Library

    enum Timeframe: String, CaseIterable, Identifiable {
        case week = "7 Days"
        case month = "30 Days"
        case year = "12 Months"

        var id: Self { self }
    }

    enum RecapPeriodKind: String, CaseIterable, Identifiable {
        case month = "Month"
        case year = "Year"

        var id: Self { self }
    }

    private struct WrappedSheetSeed: Identifiable {
        let id = UUID()
        let period: WrappedPeriod
    }

    // iPad thumb reach: the share action sits in the bottom bar; the Mac keeps the toolbar.
    private var shareCardPlacement: ToolbarItemPlacement {
        .primaryAction
    }

    @Bindable private var log = ReadingLog.shared
    @AppStorage(QuirePreferenceKeys.hidePersonality) private var hidePersonality = false
    @AppStorage(QuirePreferenceKeys.hideRoast) private var hideRoast = false
    @AppStorage(QuirePreferenceKeys.hideGarden) private var hideGarden = false
    @AppStorage(QuirePreferenceKeys.journalResurfacingEnabled) private var journalResurfacingEnabled = true
    @AppStorage(QuirePreferenceKeys.readingRemindersEnabled) private var readingRemindersEnabled = false
    @State private var stats = ReadingStatsSummary()
    @State private var loaded = false
    @State private var timeframe = Timeframe.week
    @State private var shareCardPNG: Data?
    @State private var recapKind = RecapPeriodKind.month
    private static var recapCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .current
        return calendar
    }
    @State private var historyYears: [Int] = []
    @State private var recapMonth = Self.recapCalendar.component(.month, from: .now)
    @State private var recapYear = Self.recapCalendar.component(.year, from: .now)
    @State private var wrappedSheetSeed: WrappedSheetSeed?
    @State private var showShelfRoast = false
    @State private var showReadingGarden = false
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var availableYears: [Int] {
        let current = Self.recapCalendar.component(.year, from: .now)
        return Set((current - 10)...current).union(historyYears).union([recapYear]).sorted(by: >)
    }

    private var selectedWrappedPeriod: WrappedPeriod {
        switch recapKind {
        case .month: .month(year: recapYear, month: recapMonth)
        case .year: .year(year: recapYear)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                headerRow
                goalAndStreaksCard
                recapAndRoastCard
                if !hideGarden {
                    readingGardenCard
                }
                chartCard
                bookMetricsGrid
                if !stats.topAuthors.isEmpty || !stats.topTags.isEmpty {
                    rankingsSection
                }
            }
            .padding(sizeClass == .compact ? 16 : 28)
            .frame(maxWidth: 1000, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Nocturne.obsidian)
        .toolbar(removing: .title)
        .modifier(ColumnTitle(title: "Reading Stats", subtitle: formattedDuration(stats.totalSeconds), root: true))
        .toolbar {
            ToolbarItem(placement: shareCardPlacement) {
                Button("Share Card", systemImage: "square.and.arrow.up") {
                    shareCardPNG = ShareCardRenderer.renderPNG(
                        ReadingStatsShareCard(summary: stats, goalMinutes: log.goalMinutes)
                    )
                }
            }
        }
        .sheet(isPresented: Binding(get: { shareCardPNG != nil }, set: { if !$0 { shareCardPNG = nil } })) {
            if let shareCardPNG {
                ShareCardPreviewSheet(title: "Reading Stats Card", pngData: shareCardPNG)
            }
        }
        .sheet(item: $wrappedSheetSeed) { seed in
            ReadingWrappedSheet(library: library, initialPeriod: seed.period)
        }
        .sheet(isPresented: $showShelfRoast) {
            ShelfRoastSheet(library: library)
        }
        .sheet(isPresented: $showReadingGarden) {
            GardenView(library: library)
        }
        .onChange(of: readingRemindersEnabled) { _, enabled in
            if !enabled {
                Task {
                    let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
                    let ids = pending.map(\.identifier).filter { $0.hasPrefix("quire.rescue.") }
                    if !ids.isEmpty {
                        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
                    }
                }
            }
        }
        .task {
            do {
                for try await years in library.observeHistoryYears() { historyYears = years }
            } catch {}
        }
        .task(id: log.goalMinutes) {
            let goal = log.goalMinutes
            do {
                for try await next in library.observeReadingStats(goalMinutes: goal) {
                    stats = next
                    loaded = true
                }
            } catch {}
        }
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Reading Stats")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Nocturne.textPrimary)
            if loaded {
                Text(" · \(formattedDuration(stats.totalSeconds)) total")
                    .font(.system(size: 22))
                    .foregroundStyle(Nocturne.textSecondary)
            }
            Spacer()
        }
    }

    private var goalAndStreaksCard: some View {
        let goalSeconds = max(1, log.goalMinutes) * 60
        let today = stats.todaySeconds
        let progress = min(1.0, Double(today) / Double(goalSeconds))
        let status = today >= goalSeconds ? "Goal met" : "\((goalSeconds - today + 59) / 60)m left"

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 24) {
                goalRing(progress: progress, todaySeconds: today, status: status)
                Divider().overlay(Nocturne.glassBorder)
                streakAndTotalMetrics
                Spacer(minLength: 0)
                goalPicker
            }
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 16) {
                    goalRing(progress: progress, todaySeconds: today, status: status)
                    Spacer(minLength: 0)
                    goalPicker
                }
                Divider().overlay(Nocturne.glassBorder)
                streakAndTotalMetrics
            }
        }
        .padding(20)
        .statsCard()
    }

    private func goalRing(progress: Double, todaySeconds: Int, status: String) -> some View {
        HStack(spacing: 16) {
            ZStack {
                Circle().stroke(Nocturne.wash.opacity(0.12), lineWidth: 7)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(Nocturne.gold, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.smooth(duration: 0.3), value: progress)
                VStack(spacing: 1) {
                    Text("\(todaySeconds / 60)")
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Nocturne.textPrimary)
                    Text("min")
                        .font(.caption2)
                        .foregroundStyle(Nocturne.textSecondary)
                }
            }
            .frame(width: 68, height: 68)

            VStack(alignment: .leading, spacing: 4) {
                Text("Today’s Goal")
                    .font(.headline)
                    .foregroundStyle(Nocturne.textPrimary)
                Text("\(todaySeconds / 60) of \(log.goalMinutes) min · \(status)")
                    .font(.subheadline)
                    .foregroundStyle(todaySeconds >= log.goalMinutes * 60 ? Nocturne.goldText : Nocturne.textSecondary)
            }
        }
    }

    private var streakAndTotalMetrics: some View {
        HStack(spacing: 24) {
            metricBlock(value: "\(stats.currentStreak)", label: stats.currentStreak == 1 ? "Day Streak" : "Day Streak", icon: "flame.fill", tint: Nocturne.gold)
            metricBlock(value: "\(stats.longestStreak)", label: "Best Streak", icon: "trophy.fill", tint: Nocturne.goldText)
            metricBlock(value: formattedDuration(stats.totalSeconds), label: "Total Read", icon: "clock.fill", tint: Nocturne.textPrimary)
        }
    }

    private func metricBlock(value: String, label: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(label, systemImage: icon)
                .font(.caption)
                .foregroundStyle(Nocturne.textSecondary)
            Text(value)
                .font(.title2.weight(.semibold).monospacedDigit())
                .foregroundStyle(tint)
        }
    }

    private var goalPicker: some View {
        Menu {
            Picker("Daily Goal", selection: $log.goalMinutes) {
                ForEach(ReadingLog.goalChoices, id: \.self) { minutes in
                    Text("\(minutes) minutes / day").tag(minutes)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label("\(log.goalMinutes) min goal", systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.medium))
        }
        .buttonStyle(.bordered)
        .tint(Nocturne.gold)
    }

    private var recapAndRoastCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Monthly & Annual Recap")
                        .font(.headline)
                        .foregroundStyle(Nocturne.textPrimary)
                    Text("Interactive reading story, PNG card export, and optional sharing.")
                        .font(.subheadline)
                        .foregroundStyle(Nocturne.textSecondary)
                }
                Spacer()
                Menu {
                    Toggle("Hide Reader Type", isOn: $hidePersonality)
                    Toggle("Hide Shelf Roast", isOn: $hideRoast)
                    Toggle("Hide Reading Garden", isOn: $hideGarden)
                    Divider()
                    Toggle("Daily Line Resurfacing", isOn: $journalResurfacingEnabled)
                    Toggle("Reading Reminders", isOn: $readingRemindersEnabled)
                } label: {
                    Label("Preferences", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    recapSelectors
                    Spacer(minLength: 8)
                    recapActionButtons
                }
                VStack(alignment: .leading, spacing: 12) {
                    recapSelectors
                    recapActionButtons
                }
            }
        }
        .padding(20)
        .statsCard()
    }

    private var readingGardenCard: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Reading Garden")
                    .font(.headline)
                    .foregroundStyle(Nocturne.textPrimary)
                Text("Non-shrinking flora grown from your reading sessions, finished books, and series.")
                    .font(.subheadline)
                    .foregroundStyle(Nocturne.textSecondary)
            }
            Spacer(minLength: 8)
            Button {
                showReadingGarden = true
            } label: {
                Label("Open Garden", systemImage: "leaf")
                    .frame(minHeight: 36)
            }
            .buttonStyle(.bordered)
            .tint(.green)
        }
        .padding(20)
        .statsCard()
    }

    private var recapSelectors: some View {
        HStack(spacing: 10) {
            Picker("Period Type", selection: $recapKind) {
                ForEach(RecapPeriodKind.allCases) { kind in
                    Text(kind.rawValue).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 160)

            if recapKind == .month {
                Picker("Month", selection: $recapMonth) {
                    ForEach(1...12, id: \.self) { m in
                        Text(Self.recapCalendar.monthSymbols[m - 1]).tag(m)
                    }
                }
                .pickerStyle(.menu)
            }

            Picker("Year", selection: $recapYear) {
                ForEach(availableYears, id: \.self) { year in
                    Text(String(year)).tag(year)
                }
            }
            .pickerStyle(.menu)
        }
    }

    private var recapActionButtons: some View {
        HStack(spacing: 10) {
            Button {
                wrappedSheetSeed = WrappedSheetSeed(period: selectedWrappedPeriod)
            } label: {
                Label("Open Recap", systemImage: "sparkles")
                    .frame(minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .tint(Nocturne.gold)

            if !hideRoast {
                Button {
                    showShelfRoast = true
                } label: {
                    Label("Roast my shelf", systemImage: "flame")
                        .frame(minHeight: 36)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    chartHeader
                    Spacer()
                    timeframePicker.frame(maxWidth: 280)
                }
                VStack(alignment: .leading, spacing: 10) {
                    chartHeader
                    timeframePicker
                }
            }

            chartBody
                .frame(height: 220)
        }
        .padding(20)
        .statsCard()
    }

    private var chartHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Reading Time")
                .font(.headline)
                .foregroundStyle(Nocturne.textPrimary)
            Text(periodSummary)
                .font(.subheadline)
                .foregroundStyle(Nocturne.textSecondary)
        }
    }

    private var timeframePicker: some View {
        Picker("Timeframe", selection: $timeframe) {
            ForEach(Timeframe.allCases) { tf in
                Text(tf.rawValue).tag(tf)
            }
        }
        .pickerStyle(.segmented)
    }

    private var periodSummary: String {
        switch timeframe {
        case .week:
            let total = stats.last7Days.reduce(0) { $0 + $1.seconds }
            return "\(formattedDuration(total)) in the last 7 days"
        case .month:
            let total = stats.last30Days.reduce(0) { $0 + $1.seconds }
            return "\(formattedDuration(total)) in the last 30 days"
        case .year:
            let total = stats.monthlyHours.reduce(0) { $0 + $1.seconds }
            return "\(formattedDuration(total)) in the last 12 months"
        }
    }

    @ViewBuilder
    private var chartBody: some View {
        switch timeframe {
        case .week:
            dailyChart(points: stats.last7Days, strideDays: 1, format: .dateTime.weekday(.abbreviated))
        case .month:
            dailyChart(points: stats.last30Days, strideDays: 5, format: .dateTime.month(.abbreviated).day())
        case .year:
            Chart(stats.monthlyHours) { point in
                BarMark(
                    x: .value("Month", point.date, unit: .month),
                    y: .value("Hours", point.hours)
                )
                .foregroundStyle(Nocturne.gold.gradient)
                .cornerRadius(4)
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .month, count: 2)) { _ in
                    AxisGridLine().foregroundStyle(Nocturne.wash.opacity(0.08))
                    AxisValueLabel(format: .dateTime.month(.abbreviated))
                        .foregroundStyle(Nocturne.textSecondary)
                }
            }
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine().foregroundStyle(Nocturne.wash.opacity(0.08))
                    AxisValueLabel {
                        if let h = value.as(Double.self) {
                            Text("\(h.formatted(.number.precision(.fractionLength(0...1))))h")
                                .foregroundStyle(Nocturne.textSecondary)
                        }
                    }
                }
            }
        }
    }

    private func dailyChart(points: [DailyReadingPoint], strideDays: Int, format: Date.FormatStyle) -> some View {
        Chart {
            ForEach(points) { point in
                BarMark(
                    x: .value("Day", point.date, unit: .day),
                    y: .value("Minutes", point.minutes)
                )
                .foregroundStyle(point.seconds >= log.goalMinutes * 60 ? Nocturne.gold : Nocturne.gold.opacity(0.55))
                .cornerRadius(4)
            }
            RuleMark(y: .value("Goal", Double(log.goalMinutes)))
                .foregroundStyle(Nocturne.goldText.opacity(0.55))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: strideDays)) { _ in
                AxisGridLine().foregroundStyle(Nocturne.wash.opacity(0.08))
                AxisValueLabel(format: format)
                    .foregroundStyle(Nocturne.textSecondary)
            }
        }
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine().foregroundStyle(Nocturne.wash.opacity(0.08))
                AxisValueLabel {
                    if let m = value.as(Double.self) {
                        Text("\(Int(m))m")
                            .foregroundStyle(Nocturne.textSecondary)
                    }
                }
            }
        }
    }

    private var bookMetricsGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 14)], spacing: 14) {
            summaryStatCard(
                title: "Finished This Year",
                value: "\(stats.booksFinishedThisYear)",
                icon: "calendar.badge.checkmark"
            )
            summaryStatCard(
                title: "Finished All Time",
                value: "\(stats.booksFinishedTotal)",
                icon: "checkmark.circle.fill"
            )
            summaryStatCard(
                title: "Currently Reading",
                value: "\(stats.booksReadingCount)",
                icon: "book.fill"
            )
        }
    }

    private func summaryStatCard(title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.medium))
                .foregroundStyle(Nocturne.textSecondary)
            Text(value)
                .font(.system(size: 28, weight: .semibold).monospacedDigit())
                .foregroundStyle(Nocturne.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .statsCard()
    }

    private var rankingsSection: some View {
        let columns = sizeClass == .compact ? [GridItem(.flexible())] : [GridItem(.flexible()), GridItem(.flexible())]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            if !stats.topAuthors.isEmpty {
                rankingCard(title: "Most-Owned Authors", icon: "person.2.fill", items: stats.topAuthors)
            }
            if !stats.topTags.isEmpty {
                rankingCard(title: "Most-Used Tags", icon: "tag.fill", items: stats.topTags)
            }
        }
    }

    private func rankingCard(title: String, icon: String, items: [StatRank]) -> some View {
        let peak = max(1, items.map(\.count).max() ?? 1)
        return VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(Nocturne.textPrimary)
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(item.name)
                            .font(.subheadline)
                            .foregroundStyle(Nocturne.textPrimary)
                            .lineLimit(1)
                        Spacer()
                        Text("\(item.count) \(item.count == 1 ? "book" : "books")")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Nocturne.textSecondary)
                    }
                    GeometryReader { geo in
                        Capsule()
                            .fill(Nocturne.wash.opacity(0.08))
                            .overlay(alignment: .leading) {
                                Capsule()
                                    .fill(Nocturne.gold.opacity(0.75))
                                    .frame(width: max(8, geo.size.width * CGFloat(item.count) / CGFloat(peak)))
                            }
                    }
                    .frame(height: 5)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .statsCard()
    }

    private func formattedDuration(_ seconds: Int) -> String {
        let minutes = seconds / 60
        let hours = minutes / 60
        let remMinutes = minutes % 60
        if hours > 0 {
            return remMinutes > 0 ? "\(hours)h \(remMinutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }
}

private extension View {
    func statsCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return background(Nocturne.panel.opacity(0.72), in: shape)
            .overlay(shape.strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }
}
