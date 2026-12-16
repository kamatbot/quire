// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import ReaderKit
import SwiftUI

/// Visual Reading Garden: non-shrinking milestones rendered with a genre-tuned palette,
/// accessible text summary, Reduce Motion support, and garden-only PNG export.
struct GardenView: View {
    let library: Library

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(QuirePreferenceKeys.hideGarden) private var hideGarden = false

    @State private var snapshot: GardenSnapshot?
    @State private var loadError: String?
    @State private var showSharePreview = false
    @State private var sharePNG: Data?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let snapshot {
                        gardenCanvasCard(snapshot)
                        accessibleSummaryCard(snapshot)
                        countsGrid(snapshot)
                        milestonesSection(snapshot)
                        privacyAndVisibilityCard(snapshot)
                    } else if let loadError {
                        ContentUnavailableView("Couldn’t load Reading Garden", systemImage: "leaf", description: Text(loadError))
                    } else {
                        ProgressView("Growing your garden…")
                            .frame(maxWidth: .infinity, minHeight: 260)
                    }
                }
                .padding(20)
            }
            .background(Nocturne.obsidian)
            .navigationTitle("Reading Garden")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if let snapshot {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            sharePNG = ShareCardRenderer.renderPNG(GardenShareCard(snapshot: snapshot))
                            showSharePreview = true
                        } label: {
                            Label("Share Garden", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
            .task {
                await loadGarden()
            }
            .sheet(isPresented: $showSharePreview) {
                if let snapshot {
                    GardenPrivateShareSheet(snapshot: snapshot, pngData: sharePNG)
                }
            }
        }
        .frame(minWidth: 580, idealWidth: 680, minHeight: 580, idealHeight: 680)
    }

    private func loadGarden() async {
        do {
            snapshot = try await library.gardenSnapshot()
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func gardenCanvasCard(_ snap: GardenSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            GardenSceneArtwork(snapshot: snap, reduceMotion: reduceMotion)
                .frame(height: 240)
                .clipShape(.rect(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Nocturne.glassBorder, lineWidth: 1))
                .accessibilityHidden(true)

            HStack {
                Label("\(snap.palette.displayName) Palette", systemImage: "paintpalette")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Nocturne.goldText)
                Spacer()
                Text("\(snap.totalActiveDays) active \(snap.totalActiveDays == 1 ? "day" : "days")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Nocturne.textSecondary)
            }
        }
        .padding(16)
        .gardenCard()
    }

    private func accessibleSummaryCard(_ snap: GardenSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("GARDEN SUMMARY")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.4)
                .foregroundStyle(Nocturne.goldText)
            Text(snap.accessibleSummary)
                .font(.body)
                .foregroundStyle(Nocturne.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .gardenCard()
    }

    private func countsGrid(_ snap: GardenSnapshot) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
            countTile(title: "Flowers", subtitle: "Sessions", count: snap.flowerCount, icon: "camera.macro")
            countTile(title: "Trees", subtitle: "Chapters", count: snap.treeCount, icon: "tree.fill")
            countTile(title: "Cottages", subtitle: "Finished", count: snap.cottageCount, icon: "house.fill")
            countTile(title: "Scenes", subtitle: "7-Day Milestones", count: snap.sceneCount, icon: "sun.horizon.fill")
            countTile(title: "Landmarks", subtitle: "Series", count: snap.landmarkCount, icon: "building.columns.fill")
        }
    }

    private func countTile(title: String, subtitle: String, count: Int, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Nocturne.goldText)
            Text("\(count)")
                .font(.title2.weight(.semibold).monospacedDigit())
                .foregroundStyle(Nocturne.textPrimary)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(Nocturne.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .gardenCard()
    }

    @ViewBuilder
    private func milestonesSection(_ snap: GardenSnapshot) -> some View {
        if !snap.milestones.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("UNLOCKED MILESTONES")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1.4)
                    .foregroundStyle(Nocturne.goldText)

                ForEach(Array(snap.milestones.suffix(12).reversed())) { item in
                    HStack(spacing: 10) {
                        Image(systemName: icon(for: item.kind))
                            .foregroundStyle(Nocturne.goldText)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Nocturne.textPrimary)
                                .lineLimit(1)
                            Text(item.unlockedDay)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Nocturne.textTertiary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
            }
            .padding(16)
            .gardenCard()
        }
    }

    private func privacyAndVisibilityCard(_ snap: GardenSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                sharePNG = ShareCardRenderer.renderPNG(GardenShareCard(snapshot: snap))
                showSharePreview = true
            } label: {
                Label("Private Preview & Share Card…", systemImage: "photo")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Nocturne.gold)

            Toggle("Hide Reading Garden", isOn: $hideGarden)
                .font(.subheadline)
                .foregroundStyle(Nocturne.textPrimary)
                .onChange(of: hideGarden) { _, hidden in
                    if hidden { dismiss() }
                }

            Text("Garden share cards include only visual flora and counts — never book titles, genres, or dates.")
                .font(.caption)
                .foregroundStyle(Nocturne.textSecondary)
        }
        .padding(16)
        .gardenCard()
    }

    private func icon(for kind: GardenMilestoneKind) -> String {
        switch kind {
        case .session: "camera.macro"
        case .chapter: "tree.fill"
        case .finish: "house.fill"
        case .streak7: "sun.horizon.fill"
        case .series: "building.columns.fill"
        }
    }
}

/// Pure garden-only visual scene tuned to `GardenPalette`.
struct GardenSceneArtwork: View {
    let snapshot: GardenSnapshot
    let reduceMotion: Bool

    @State private var breeze = false

    private var theme: (skyTop: Color, skyBottom: Color, hill: Color, accent: Color, bloom: Color) {
        switch snapshot.palette {
        case .woodland:
            (Color(red: 0.08, green: 0.14, blue: 0.12), Color(red: 0.13, green: 0.24, blue: 0.18),
             Color(red: 0.10, green: 0.20, blue: 0.13), Color(red: 0.45, green: 0.72, blue: 0.48),
             Color(red: 0.93, green: 0.76, blue: 0.45))
        case .twilight:
            (Color(red: 0.08, green: 0.07, blue: 0.18), Color(red: 0.18, green: 0.13, blue: 0.30),
             Color(red: 0.11, green: 0.09, blue: 0.21), Color(red: 0.54, green: 0.60, blue: 0.92),
             Color(red: 0.95, green: 0.80, blue: 0.56))
        case .desert:
            (Color(red: 0.18, green: 0.11, blue: 0.09), Color(red: 0.34, green: 0.20, blue: 0.14),
             Color(red: 0.25, green: 0.15, blue: 0.11), Color(red: 0.86, green: 0.58, blue: 0.36),
             Color(red: 0.96, green: 0.82, blue: 0.50))
        case .ocean:
            (Color(red: 0.05, green: 0.12, blue: 0.18), Color(red: 0.10, green: 0.25, blue: 0.34),
             Color(red: 0.07, green: 0.18, blue: 0.24), Color(red: 0.42, green: 0.78, blue: 0.84),
             Color(red: 0.92, green: 0.84, blue: 0.58))
        case .noir:
            (Color(red: 0.05, green: 0.06, blue: 0.09), Color(red: 0.12, green: 0.14, blue: 0.19),
             Color(red: 0.08, green: 0.09, blue: 0.12), Color(red: 0.65, green: 0.70, blue: 0.78),
             Color(red: 0.88, green: 0.70, blue: 0.36))
        }
    }

    var body: some View {
        let palette = theme
        let shownTrees = min(snapshot.treeCount, 8)
        let shownFlowers = min(snapshot.flowerCount, 18)
        let shownCottages = min(snapshot.cottageCount, 4)
        let shownLandmarks = min(snapshot.landmarkCount, 3)

        ZStack(alignment: .bottom) {
            LinearGradient(colors: [palette.skyTop, palette.skyBottom], startPoint: .top, endPoint: .bottom)

            // Horizon stars / sky glow for 7-day scenes
            HStack(spacing: 22) {
                ForEach(0..<max(1, min(snapshot.sceneCount + 1, 6)), id: \.self) { idx in
                    Circle()
                        .fill(palette.bloom.opacity(idx == 0 ? 0.85 : 0.45))
                        .frame(width: idx == 0 ? 22 : 5, height: idx == 0 ? 22 : 5)
                        .offset(y: idx % 2 == 0 ? -10 : 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(24)

            // Rolling ground hill
            Ellipse()
                .fill(palette.hill)
                .frame(height: 110)
                .scaleEffect(x: 1.4, y: 1.0)
                .offset(y: 40)

            // Landmarks + Cottages + Trees + Flowers
            VStack(spacing: 8) {
                HStack(alignment: .bottom, spacing: 18) {
                    ForEach(0..<shownLandmarks, id: \.self) { _ in
                        Image(systemName: "building.columns.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(palette.bloom.opacity(0.9))
                    }
                    ForEach(0..<shownCottages, id: \.self) { _ in
                        Image(systemName: "house.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(palette.bloom)
                    }
                    ForEach(0..<shownTrees, id: \.self) { idx in
                        Image(systemName: "tree.fill")
                            .font(.system(size: idx % 2 == 0 ? 28 : 22))
                            .foregroundStyle(palette.accent)
                            .rotationEffect(.degrees(reduceMotion ? 0 : (breeze ? 1.5 : -1.5)), anchor: .bottom)
                    }
                }

                if shownFlowers > 0 {
                    HStack(spacing: 8) {
                        ForEach(0..<shownFlowers, id: \.self) { idx in
                            Image(systemName: "camera.macro")
                                .font(.system(size: 12))
                                .foregroundStyle(idx.isMultiple(of: 2) ? palette.bloom : palette.accent)
                                .rotationEffect(.degrees(reduceMotion ? 0 : (breeze ? 4 : -4)), anchor: .bottom)
                        }
                    }
                } else {
                    Text("Read a 5-minute session to plant your first bloom")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.72))
                }
            }
            .padding(.bottom, 18)
            .padding(.horizontal, 16)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 3.2).repeatForever(autoreverses: true)) {
                breeze = true
            }
        }
    }
}

/// Privacy-safe share card: renders ONLY the garden scene and counts — ZERO book titles, genres, or dates.
struct GardenShareCard: View {
    let snapshot: GardenSnapshot

    var body: some View {
        let share = GardenShareContent(snapshot: snapshot)
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.10, blue: 0.14), Color(red: 0.04, green: 0.05, blue: 0.07)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(alignment: .leading, spacing: 18) {
                Text("READING GARDEN")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(2)
                    .foregroundStyle(Nocturne.goldText)

                GardenSceneArtwork(snapshot: snapshot, reduceMotion: true)
                    .frame(height: 240)
                    .clipShape(.rect(cornerRadius: 16, style: .continuous))

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    statPill("Flowers", share.flowerCount)
                    statPill("Trees", share.treeCount)
                    statPill("Cottages", share.cottageCount)
                    statPill("Scenes", share.sceneCount)
                    statPill("Landmarks", share.landmarkCount)
                }

                Spacer(minLength: 0)

                HStack {
                    Text("Quire Reading Garden")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Nocturne.textSecondary)
                    Spacer()
                    Text("\(share.paletteName)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Nocturne.goldText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Nocturne.gold.opacity(0.14), in: .capsule)
                }
            }
            .padding(28)
        }
        .frame(width: 540, height: 540)
    }

    private func statPill(_ label: String, _ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(Nocturne.textSecondary)
            Text("\(count)")
                .font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Nocturne.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 12))
    }
}

private struct GardenPrivateShareSheet: View {
    let snapshot: GardenSnapshot
    let pngData: Data?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let pngData, let image = renderedImage(pngData) {
                    image
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 340)
                        .clipShape(.rect(cornerRadius: 14))
                        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
                }

                Text(snapshot.privateShareSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Text("Zero book titles, genres, or reading dates are included.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let pngData {
                    ShareLink(
                        item: ShareCardImage(data: pngData),
                        preview: SharePreview("Quire Reading Garden", image: renderedImage(pngData) ?? Image(systemName: "leaf"))
                    ) {
                        Label("Save or Share Garden Card…", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Nocturne.gold)
                }
            }
            .padding(20)
            .navigationTitle("Private Garden Preview")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(minWidth: 440, idealWidth: 480, minHeight: 500)
    }

    private func renderedImage(_ data: Data) -> Image? {
        NSImage(data: data).map(Image.init(nsImage:))
    }
}

private extension View {
    func gardenCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return background(Nocturne.panel.opacity(0.72), in: shape)
            .overlay(shape.strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }
}
