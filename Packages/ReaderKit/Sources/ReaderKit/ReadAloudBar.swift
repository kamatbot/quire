// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import SwiftUI

/// Floating thumb-reachable Read Aloud transport bar at the bottom of the reader.
struct ReadAloudBar: View {
    @Bindable var readAloud: ReadAloudController
    @State private var showSettings = false
    @State private var isExpanded = false

    private var sentenceProgressText: String {
        let total = max(1, readAloud.sentenceCount)
        let current = min(readAloud.currentSentenceIndex + 1, total)
        return "\(current)/\(total)"
    }

    private var remainingDurationText: String? {
        guard readAloud.estimatedRemainingSeconds > 0 else { return nil }
        return "\(ReadAloudController.formattedDuration(readAloud.estimatedRemainingSeconds)) left"
    }

    var body: some View {
        VStack(spacing: 8) {
            if isExpanded || (readAloud.isPaused && readAloud.interruptionNotice != nil) {
                expandedCard
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(spacing: 4) {
                if readAloud.sentenceCount > 0 {
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(.snappy(duration: 0.22)) {
                                isExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text("Sentence \(sentenceProgressText)")
                                    .monospacedDigit()
                                    .fontWeight(.medium)
                                if let remaining = remainingDurationText {
                                    Text("· \(remaining)")
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                if let preview = readAloud.currentSentenceText, !isExpanded {
                                    Text("· \(preview)")
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            .padding(.horizontal, 12)
                            .padding(.top, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            remainingDurationText.map { "Sentence \(sentenceProgressText), \($0)" }
                                ?? "Sentence \(sentenceProgressText)"
                        )
                        .accessibilityHint(isExpanded ? "Collapses live sentence text" : "Expands live sentence text")
                    }
                }

                HStack(spacing: 2) {
                    Button {
                        Task { await readAloud.previousSentence() }
                    } label: {
                        Image(systemName: "backward.fill")
                            .frame(width: 42, height: 44)
                    }
                    .disabled(readAloud.currentSentenceIndex <= 0)
                    .accessibilityLabel("Previous sentence")

                    Button {
                        Task { await readAloud.togglePlayPause() }
                    } label: {
                        Image(systemName: readAloud.isPaused ? "play.fill" : "pause.fill")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(readAloud.isPaused ? "Resume read aloud" : "Pause read aloud")

                    Button {
                        Task { await readAloud.nextSentence() }
                    } label: {
                        Image(systemName: "forward.fill")
                            .frame(width: 42, height: 44)
                    }
                    .accessibilityLabel("Next sentence")

                    Divider()
                        .frame(height: 20)
                        .padding(.horizontal, 4)

                    Button {
                        cycleRate()
                    } label: {
                        Text(ReadAloudController.formattedRate(readAloud.rate))
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                            .background(.quaternary.opacity(0.6), in: .capsule)
                    }
                    .frame(minHeight: 44)
                    .accessibilityLabel("Playback speed \(ReadAloudController.formattedRate(readAloud.rate))")

                    if let badge = readAloud.sleepBadgeText {
                        Button {
                            showSettings.toggle()
                        } label: {
                            Label(badge, systemImage: "moon.zzz.fill")
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .padding(.horizontal, 8)
                                .frame(minHeight: 34)
                                .background(.quaternary.opacity(0.6), in: .capsule)
                        }
                        .frame(minHeight: 44)
                        .accessibilityLabel("Sleep timer \(badge)")
                    }

                    Button {
                        showSettings.toggle()
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .frame(width: 42, height: 44)
                    }
                    .accessibilityLabel("Read aloud settings")
                    .popover(isPresented: $showSettings, arrowEdge: .top) {
                        ReadAloudSettingsView(readAloud: readAloud)
                            .frame(width: 340)
                    }

                    Button {
                        readAloud.stop()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 42, height: 44)
                    }
                    .accessibilityLabel("Stop read aloud")
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.bottom, 2)
            .frame(minHeight: 54)
            .glassEffect(in: isExpanded || readAloud.sentenceCount > 0 ? AnyShape(.rect(cornerRadius: 24)) : AnyShape(.capsule))
        }
        .animation(.snappy(duration: 0.22), value: isExpanded)
        .sensoryFeedback(.impact(weight: .light, intensity: 1.0), trigger: readAloud.isPaused)
    }

    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if readAloud.isPaused, let notice = readAloud.interruptionNotice {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(.secondary)
                    Text(notice)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Resume") {
                        readAloud.resume()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            if isExpanded, let sentence = readAloud.currentSentenceText {
                Text(sentence)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Text("Sentence \(sentenceProgressText)")
                    Spacer()
                    if let remaining = remainingDurationText {
                        Text(remaining)
                    }
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 420, alignment: .leading)
        .glassEffect(in: .rect(cornerRadius: 18))
    }

    private func cycleRate() {
        let presets = ReadAloudController.ratePresets
        let next = presets.first(where: { $0 > readAloud.rate + 0.01 }) ?? presets[0]
        readAloud.setRate(next)
    }
}

private struct ReadAloudSettingsView: View {
    @Bindable var readAloud: ReadAloudController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Speed").font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(ReadAloudController.formattedRate(readAloud.rate))
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { Double(readAloud.rate) },
                        set: { readAloud.setRate(Float($0)) }
                    ),
                    in: Double(ReadAloudController.rateRange.lowerBound)...Double(ReadAloudController.rateRange.upperBound),
                    step: 0.05
                )
                .accessibilityLabel("Speech rate")
                HStack(spacing: 6) {
                    ForEach(ReadAloudController.ratePresets, id: \.self) { preset in
                        let selected = abs(readAloud.rate - preset) < 0.03
                        Button {
                            readAloud.setRate(preset)
                        } label: {
                            Text(ReadAloudController.formattedRate(preset))
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .foregroundStyle(selected ? .white : .primary)
                                .background(selected ? Color.accentColor : Color.secondary.opacity(0.15), in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Sleep Timer").font(.subheadline.weight(.semibold))
                    Spacer()
                    if let badge = readAloud.sleepBadgeText {
                        Text(badge)
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Picker(
                    "Sleep Timer",
                    selection: Binding(
                        get: { readAloud.sleepTimer },
                        set: { readAloud.setSleepTimer($0) }
                    )
                ) {
                    ForEach(SleepTimerOption.allCases) { option in
                        Text(option.shortLabel).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Voice").font(.subheadline.weight(.semibold))
                Menu {
                    if NaturalVoice.shared.isInstalled {
                        ForEach(Self.naturalVoices, id: \.id) { voiceButton($0.id, $0.name) }
                        Divider()
                    }
                    ForEach(Self.standardVoices, id: \.id) { voiceButton($0.id, $0.name) }
                } label: {
                    HStack {
                        Text(selectedVoiceLabel)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                naturalVoiceRow
                if let fallback = readAloud.systemVoiceFallbackReason {
                    Label(fallback, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(18)
        .fixedSize(horizontal: false, vertical: true)
    }

    static let naturalVoices = [
        (id: NaturalVoice.maleVoiceID, name: "Natural Male (Recommended)"),
        (id: NaturalVoice.femaleVoiceID, name: "Natural Female (Recommended)"),
    ]
    static let standardVoices = [
        (id: ReadAloudController.standardMaleID, name: "Standard Male"),
        (id: ReadAloudController.standardFemaleID, name: "Standard Female"),
    ]

    private func voiceButton(_ id: String, _ name: String) -> some View {
        Button {
            readAloud.setVoice(id)
        } label: {
            HStack {
                Text(name)
                if readAloud.voiceIdentifier == id {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    /// Download the natural voice, show its progress, retry on failure, or remove it to free space.
    @ViewBuilder private var naturalVoiceRow: some View {
        let natural = NaturalVoice.shared
        switch natural.state {
        case .notInstalled:
            Button("Download Natural Voice (\(NaturalVoice.downloadSizeText))") { natural.download() }
                .font(.footnote)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Retry Download (\(NaturalVoice.downloadSizeText))") { natural.retry() }
                    .font(.footnote.weight(.semibold))
            }
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    ProgressView(value: fraction)
                    Button("Cancel") { natural.cancelDownload() }
                        .font(.footnote)
                }
                Text("Downloading \(Int((fraction * 100).rounded()))% of \(NaturalVoice.downloadSizeText)…")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        case .preparing:
            HStack {
                ProgressView { Text("Preparing Natural Voice (\(NaturalVoice.downloadSizeText))…").font(.footnote) }
                Spacer()
                Button("Cancel") { natural.cancelDownload() }
                    .font(.footnote)
            }
        case .ready:
            HStack {
                Text("Natural Voice installed (\(NaturalVoice.downloadSizeText))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Remove", role: .destructive) {
                    if NaturalVoice.isNatural(readAloud.voiceIdentifier) { readAloud.setVoice(nil) }
                    natural.remove()
                }
                .font(.footnote)
            }
        }
    }

    private var selectedVoiceLabel: String {
        let id = readAloud.voiceIdentifier
        if NaturalVoice.shared.isInstalled, let v = Self.naturalVoices.first(where: { $0.id == id }) { return v.name }
        return Self.standardVoices.first(where: { $0.id == id })?.name ?? "Standard"
    }

}


/// Offered on the first tap of Read Aloud in an English book: download the natural voice, or keep Apple's.
struct NaturalVoiceOffer: View {
    let defaults: UserDefaults
    /// Called once the reader has chosen; the voice is already set. Starts reading.
    let onDone: () -> Void
    @State private var voice = NaturalVoice.maleVoiceID
    @State private var sheetHeight: CGFloat = 360
    private var natural: NaturalVoice { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Natural Voice").font(.title3.weight(.semibold))
            Text("Read Aloud can use a natural-sounding voice that runs on this device. It's a one-time \(NaturalVoice.downloadSizeText) download.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Picker("Voice", selection: $voice) {
                Text("Male").tag(NaturalVoice.maleVoiceID)
                Text("Female").tag(NaturalVoice.femaleVoiceID)
            }
            .pickerStyle(.segmented)
            .disabled(isBusy)
            status
            Button {
                if natural.isInstalled { finish(voice) } else { natural.download() }
            } label: {
                Text(primaryLabel).frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBusy)
            Button {
                if isBusy { natural.cancelDownload() } else { finish(nil) }
            } label: {
                Text(isBusy ? "Cancel" : "Use System Voice").frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.bordered)
        }
        .padding(20)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _, h in
            if h > 0 { sheetHeight = h }
        }
        .presentationDetents([.height(sheetHeight)])
        .frame(width: 380)
        .onChange(of: natural.state) { _, state in
            if state == .ready { finish(voice) }
        }
    }

    @ViewBuilder private var status: some View {
        switch natural.state {
        case .downloading(let fraction):
            ProgressView(value: fraction) { Text("Downloading…").font(.footnote) }
        case .preparing:
            ProgressView { Text("Preparing the voice…").font(.footnote) }
        case .failed(let message):
            Text(message).font(.footnote).foregroundStyle(.red)
        case .notInstalled, .ready:
            EmptyView()
        }
    }

    private var isBusy: Bool {
        switch natural.state {
        case .downloading, .preparing: true
        default: false
        }
    }

    private var primaryLabel: String {
        if case .failed = natural.state { return "Try Again" }
        return "Download Voice"
    }

    private func finish(_ voiceID: String?) {
        NaturalVoice.markOffered(defaults: defaults)
        if let voiceID { defaults.set(voiceID, forKey: ReadAloudController.voiceKey) }
        onDone()
    }
}
