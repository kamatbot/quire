// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI
import UserNotifications

/// "Finish a Book" / Rescue surface: ranks unfinished books by estimated remaining time & staleness.
struct RescueBooksView: View {
    let library: Library
    let openBook: (String) -> Void
    let catchUp: (BookSummary) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage(QuirePreferenceKeys.readingRemindersEnabled) private var readingRemindersEnabled = false

    @State private var selectedBucket: RescueTimeBucket = .all
    @State private var candidates: [RescueBookCandidate] = []
    @State private var loaded = false
    @State private var scheduledReminderBookIds: Set<String> = []
    @State private var reminderStatusMessage: String?
    @State private var reminderBookTarget: RescueBookCandidate?
    @State private var reminderDate = Calendar.current.date(bySettingHour: 20, minute: 0, second: 0, of: .now) ?? .now

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                bucketChips
                Divider().overlay(Nocturne.glassBorder)
                if let reminderStatusMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "bell.badge")
                            .foregroundStyle(Nocturne.goldText)
                        Text(reminderStatusMessage)
                            .font(.caption)
                            .foregroundStyle(Nocturne.textSecondary)
                        Spacer()
                        Button("Dismiss") { self.reminderStatusMessage = nil }
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .background(Nocturne.panel.opacity(0.6))
                }
                content
            }
            .background(Nocturne.obsidian)
            .navigationTitle("Finish a Book")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: selectedBucket) {
                await loadCandidates()
            }
            .task {
                await refreshScheduledReminderIDs()
            }
            .sheet(item: $reminderBookTarget) { candidate in
                reminderPickerSheet(for: candidate)
            }
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 540, idealHeight: 620)
    }

    private var bucketChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(RescueDisplayHelpers.orderedBuckets, id: \.self) { bucket in
                    let active = selectedBucket == bucket
                    Button(RescueDisplayHelpers.label(for: bucket)) {
                        selectedBucket = bucket
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(active ? Nocturne.gold : .gray)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var content: some View {
        if !loaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if candidates.isEmpty {
            ContentUnavailableView {
                Label("No books in this view", systemImage: "books.vertical")
            } description: {
                Text(selectedBucket == .all
                     ? "Started, unfinished books will appear here so you can pick up where you left off."
                     : "No unfinished books with reliable pace estimates fit “\(RescueDisplayHelpers.label(for: selectedBucket))”.")
            } actions: {
                if selectedBucket != .all {
                    Button("Show All") { selectedBucket = .all }
                        .buttonStyle(.borderedProminent)
                        .tint(Nocturne.gold)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(candidates) { candidate in
                        rescueCard(candidate)
                    }
                }
                .padding(20)
            }
        }
    }

    private func rescueCard(_ candidate: RescueBookCandidate) -> some View {
        let isReminded = scheduledReminderBookIds.contains(candidate.book.id)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                CoverImage(book: candidate.book, library: library, maxPixel: 180)
                    .frame(width: 58)
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 4)

                VStack(alignment: .leading, spacing: 5) {
                    Text(candidate.book.title)
                        .font(.system(.headline, design: .serif, weight: .semibold))
                        .foregroundStyle(Nocturne.textPrimary)
                        .lineLimit(2)

                    if !candidate.book.authors.isEmpty {
                        Text(candidate.book.authors)
                            .font(.subheadline)
                            .foregroundStyle(Nocturne.textSecondary)
                            .lineLimit(1)
                    }

                    HStack(spacing: 8) {
                        Text(candidate.reasonLabel)
                        if let timeText = RescueDisplayHelpers.formattedRemainingTime(for: candidate) {
                            Text("· \(timeText)")
                                .foregroundStyle(Nocturne.goldText)
                        }
                        if let pageText = RescueDisplayHelpers.formattedRemainingPages(for: candidate) {
                            Text("· \(pageText)")
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Nocturne.textSecondary)

                    Text(RescueDisplayHelpers.shortReadingPlan(for: candidate))
                        .font(.caption)
                        .foregroundStyle(Nocturne.textTertiary)
                        .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    cardActionButtons(candidate, isReminded: isReminded)
                }
                VStack(alignment: .leading, spacing: 8) {
                    cardActionButtons(candidate, isReminded: isReminded)
                }
            }
        }
        .padding(16)
        .background(Nocturne.panel.opacity(0.75), in: .rect(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }

    @ViewBuilder
    private func cardActionButtons(_ candidate: RescueBookCandidate, isReminded: Bool) -> some View {
        Button {
            dismiss()
            openBook(candidate.book.id)
        } label: {
            Label("Resume", systemImage: "play.fill")
                .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(SilverPillStyle())

        Button {
            dismiss()
            catchUp(candidate.book)
        } label: {
            Label("Catch Me Up", systemImage: "sparkles")
                .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(GoldPillStyle())

        if isReminded {
            Button {
                cancelReminder(for: candidate.book.id)
            } label: {
                Label("Reminder On", systemImage: "bell.fill")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(Nocturne.gold)
        } else {
            Button {
                reminderDate = nextDefaultReminderDate()
                reminderBookTarget = candidate
            } label: {
                Label("Remind Me", systemImage: "bell")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
        }

        Spacer(minLength: 0)

        Button("Dismiss") {
            Task {
                try? await library.dismissRescueSuggestion(bookId: candidate.book.id)
                candidates.removeAll { $0.book.id == candidate.book.id }
            }
        }
        .font(.caption)
        .buttonStyle(.borderless)
        .foregroundStyle(Nocturne.textSecondary)
    }

    private func reminderPickerSheet(for candidate: RescueBookCandidate) -> some View {
        NavigationStack {
            Form {
                Section {
                    Text(candidate.book.title)
                        .font(.headline)
                    DatePicker("Reminder Time", selection: $reminderDate, displayedComponents: [.date, .hourAndMinute])
                } footer: {
                    Text("Local notification only. Works offline and never leaves this device.")
                }

                if !readingRemindersEnabled {
                    Section {
                        Toggle("Enable Reading Reminders", isOn: $readingRemindersEnabled)
                    }
                }
            }
            .navigationTitle("Schedule Reminder")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { reminderBookTarget = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let selectedDate = reminderDate
                        reminderBookTarget = nil
                        Task { await scheduleReminder(for: candidate, at: selectedDate) }
                    }
                    .disabled(!readingRemindersEnabled && false)
                }
            }
        }
        .frame(width: 380, height: 240)
    }

    private func loadCandidates() async {
        do {
            let result = try await library.unfinishedRescueCandidates(bucket: selectedBucket)
            if !Task.isCancelled {
                candidates = result
                loaded = true
            }
        } catch {
            loaded = true
        }
    }

    private func nextDefaultReminderDate() -> Date {
        let now = Date.now
        let todayEightPM = Calendar.current.date(bySettingHour: 20, minute: 0, second: 0, of: now) ?? now.addingTimeInterval(3600)
        if todayEightPM > now {
            return todayEightPM
        }
        return Calendar.current.date(byAdding: .day, value: 1, to: todayEightPM) ?? now.addingTimeInterval(3600)
    }

    private func reminderIdentifier(for bookId: String) -> String {
        "quire.rescue.\(bookId)"
    }

    private func refreshScheduledReminderIDs() async {
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        let prefix = "quire.rescue."
        let ids = pending.map(\.identifier).filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        scheduledReminderBookIds = Set(ids)
    }

    private func scheduleReminder(for candidate: RescueBookCandidate, at date: Date) async {
        let center = UNUserNotificationCenter.current()
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            guard granted else {
                reminderStatusMessage = "Notifications are disabled in System Settings. Enable notifications to schedule local reading reminders."
                return
            }
            readingRemindersEnabled = true
            let content = UNMutableNotificationContent()
            content.title = "Time to read"
            content.body = "Pick up \(candidate.book.title) where you left off."
            content.sound = .default
            content.userInfo = ["bookId": candidate.book.id]

            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            let request = UNNotificationRequest(
                identifier: reminderIdentifier(for: candidate.book.id),
                content: content,
                trigger: trigger
            )
            try await center.add(request)
            scheduledReminderBookIds.insert(candidate.book.id)
            reminderStatusMessage = "Reminder scheduled for \(candidate.book.title)."
        } catch {
            reminderStatusMessage = "Couldn’t schedule reminder locally: \(error.localizedDescription)"
        }
    }

    private func cancelReminder(for bookId: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [reminderIdentifier(for: bookId)])
        scheduledReminderBookIds.remove(bookId)
        reminderStatusMessage = "Reminder cancelled."
    }
}
