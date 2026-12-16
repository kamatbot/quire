// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import LibraryCore
import SwiftUI
import AppKit

/// Native CBZ comic and manga viewer supporting LTR/RTL spreads, zoom/pan, and reversible panel focus.
struct ComicReaderView: View {
    @Bindable var model: ComicReaderModel
    let onClose: () -> Void

    @State private var liveMagnification: CGFloat = 1.0
    @State private var livePan: CGSize = .zero
    @State private var scrubPage: Double?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { geo in
            let isWideLandscape = geo.size.width > geo.size.height && geo.size.width >= 700
            let effectiveZoom = max(1.0, min(5.0, model.zoomScale * liveMagnification))
            let effectivePan = CGSize(
                width: model.panOffset.width + livePan.width,
                height: model.panOffset.height + livePan.height
            )

            ZStack {
                Color.black.ignoresSafeArea()

                canvas(in: geo.size, isWideLandscape: isWideLandscape, zoom: effectiveZoom, pan: effectivePan)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy(duration: 0.25)) {
                            if model.zoomScale > 1.05 {
                                model.resetZoom()
                            } else {
                                model.setZoomScale(2.0)
                            }
                            liveMagnification = 1.0
                            livePan = .zero
                        }
                    }
                    .onTapGesture { location in
                        guard !model.isAdjustingCrop else { return }
                        let relX = geo.size.width > 0 ? location.x / geo.size.width : 0.5
                        if relX < 0.22 {
                            model.handleSideTap(isLeadingEdge: true, isWideLandscape: isWideLandscape)
                        } else if relX > 0.78 {
                            model.handleSideTap(isLeadingEdge: false, isWideLandscape: isWideLandscape)
                        } else {
                            withAnimation(.easeOut(duration: 0.2)) {
                                model.chromeVisible.toggle()
                            }
                        }
                    }
                    .gesture(magnificationGesture)
                    .gesture(dragOrTurnGesture(isWideLandscape: isWideLandscape))

                if model.chromeVisible {
                    chromeOverlay(isWideLandscape: isWideLandscape)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: model.chromeVisible)
            .overlay {
                keyboardShortcuts(isWideLandscape: isWideLandscape)
            }
        }
        .task(id: model.bookId) {
            await model.loadInitialPages()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                Task { await model.flush() }
            }
        }
        .onDisappear {
            Task { await model.flush() }
        }
    }

    @ViewBuilder
    private func canvas(in size: CGSize, isWideLandscape: Bool, zoom: CGFloat, pan: CGSize) -> some View {
        if model.panelFocusEnabled, model.isAdjustingCrop {
            fullPageAdjustCropView(in: size)
        } else if model.panelFocusEnabled {
            focusedPanelView(zoom: zoom, pan: pan)
        } else {
            let visible = model.visiblePageIndices(isWideLandscape: isWideLandscape)
            HStack(spacing: 4) {
                ForEach(visible, id: \.self) { idx in
                    pageImageView(at: idx, crop: nil)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scaleEffect(zoom)
            .offset(pan)
        }
    }

    @ViewBuilder
    private func focusedPanelView(zoom: CGFloat, pan: CGSize) -> some View {
        let crop = model.activeCropRect
        pageImageView(at: model.pageIndex, crop: crop)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(12)
            .scaleEffect(zoom)
            .offset(pan)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(panelAccessibilityLabel)
    }

    private func fullPageAdjustCropView(in containerSize: CGSize) -> some View {
        let crop = model.customCrop ?? model.activeCropRect
        return ZStack {
            if let cg = model.pageImages[model.pageIndex] {
                let aspect = CGFloat(cg.width) / max(1, CGFloat(cg.height))
                let fitted = fittedImageSize(aspect: aspect, in: containerSize)
                platformImage(cg)
                    .resizable()
                    .scaledToFit()
                    .frame(width: fitted.width, height: fitted.height)
                    .overlay {
                        CropBoxEditor(crop: crop, frameSize: fitted) { updated in
                            model.setCustomCrop(updated)
                        }
                    }
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func pageImageView(at index: Int, crop: ComicNormalizedRect?) -> some View {
        if let cg = model.pageImages[index] {
            let rendered = croppedCGImage(cg, norm: crop) ?? cg
            platformImage(rendered)
                .resizable()
                .scaledToFit()
                .accessibilityLabel("Page \(index + 1) of \(model.pageCount)")
        } else {
            ProgressView()
                .tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func croppedCGImage(_ image: CGImage, norm: ComicNormalizedRect?) -> CGImage? {
        guard let norm else { return image }
        let c = ComicPanelDetector.clampCrop(norm)
        if c.x <= 0.001, c.y <= 0.001, c.width >= 0.999, c.height >= 0.999 {
            return image
        }
        let pxRect = CGRect(
            x: c.x * Double(image.width),
            y: c.y * Double(image.height),
            width: c.width * Double(image.width),
            height: c.height * Double(image.height)
        ).integral
        return image.cropping(to: pxRect)
    }

    private func fittedImageSize(aspect: CGFloat, in container: CGSize) -> CGSize {
        let maxW = max(100, container.width - 32)
        let maxH = max(100, container.height - 160)
        if maxW / maxH > aspect {
            return CGSize(width: maxH * aspect, height: maxH)
        }
        return CGSize(width: maxW, height: maxW / aspect)
    }

    private func platformImage(_ cg: CGImage) -> Image {
        Image(nsImage: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
    }

    private var magnificationGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                liveMagnification = value.magnification
            }
            .onEnded { value in
                let finalScale = max(1.0, min(5.0, model.zoomScale * value.magnification))
                model.setZoomScale(finalScale)
                liveMagnification = 1.0
            }
    }

    private func dragOrTurnGesture(isWideLandscape: Bool) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                guard !model.isAdjustingCrop, model.zoomScale > 1.01 else { return }
                livePan = value.translation
            }
            .onEnded { value in
                guard !model.isAdjustingCrop else { return }
                if model.zoomScale > 1.01 {
                    model.panOffset = CGSize(
                        width: model.panOffset.width + value.translation.width,
                        height: model.panOffset.height + value.translation.height
                    )
                    livePan = .zero
                    return
                }
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > 44, abs(dx) > abs(dy) * 1.5 else { return }
                let swipedLeft = dx < 0
                let forward = model.direction == .rtl ? !swipedLeft : swipedLeft
                if forward {
                    model.panelFocusEnabled
                        ? model.nextPanelOrPage(isWideLandscape: isWideLandscape)
                        : model.goNextPage(isWideLandscape: isWideLandscape)
                } else {
                    model.panelFocusEnabled
                        ? model.previousPanelOrPage(isWideLandscape: isWideLandscape)
                        : model.goPreviousPage(isWideLandscape: isWideLandscape)
                }
            }
    }

    // MARK: - Chrome

    private func chromeOverlay(isWideLandscape: Bool) -> some View {
        VStack(spacing: 0) {
            topBar
            Spacer()
            bottomBar(isWideLandscape: isWideLandscape)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                Task { await model.flush(); onClose() }
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(in: .circle)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close comic")

            VStack(alignment: .leading, spacing: 1) {
                Text(model.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("Page \(model.pageIndex + 1) of \(max(1, model.pageCount)) · \(model.direction == .rtl ? "Manga (RTL)" : "LTR")")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(in: .capsule)

            Spacer()

            Menu {
                Picker("Reading Direction", selection: Binding(
                    get: { model.direction },
                    set: { model.setDirection($0) }
                )) {
                    Label("Left to Right (Comic)", systemImage: "arrow.right").tag(ComicReadingDirection.ltr)
                    Label("Right to Left (Manga)", systemImage: "arrow.left").tag(ComicReadingDirection.rtl)
                }

                Picker("Spread Mode", selection: Binding(
                    get: { model.spreadMode },
                    set: { model.setSpreadMode($0) }
                )) {
                    Text("Auto Spread").tag(ComicSpreadMode.auto)
                    Text("Single Page").tag(ComicSpreadMode.single)
                    Text("Two-Page Spread").tag(ComicSpreadMode.double)
                }
            } label: {
                Image(systemName: "book.pages")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(in: .circle)
            .accessibilityLabel("Comic layout and direction")

            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    model.setPanelFocusEnabled(!model.panelFocusEnabled)
                }
            } label: {
                Image(systemName: model.panelFocusEnabled ? "rectangle.inset.filled.and.person.filled" : "rectangle.dashed")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(model.panelFocusEnabled ? Color.accentColor : Color.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(in: .circle)
            .accessibilityLabel(model.panelFocusEnabled ? "Exit panel focus" : "Enable panel focus")
        }
    }

    private func bottomBar(isWideLandscape: Bool) -> some View {
        VStack(spacing: 8) {
            if model.panelFocusEnabled {
                HStack(spacing: 8) {
                    Text(panelStatusText)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                    Button(model.isAdjustingCrop ? "Done Crop" : "Adjust Crop") {
                        if !model.isAdjustingCrop, model.customCrop == nil {
                            model.setCustomCrop(model.activeCropRect)
                        }
                        model.isAdjustingCrop.toggle()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if model.customCrop != nil {
                        Button("Reset Crop") {
                            model.setCustomCrop(nil)
                            model.isAdjustingCrop = false
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(in: .capsule)
            }

            HStack(spacing: 8) {
                Button {
                    if model.panelFocusEnabled {
                        model.previousPanelOrPage(isWideLandscape: isWideLandscape)
                    } else {
                        model.goPreviousPage(isWideLandscape: isWideLandscape)
                    }
                } label: {
                    Image(systemName: model.direction == .rtl ? "chevron.right" : "chevron.left")
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous")

                if model.pageCount > 1 {
                    let sliderVal = scrubPage ?? Double(model.pageIndex)
                    Slider(
                        value: Binding(
                            get: { sliderVal },
                            set: { scrubPage = $0 }
                        ),
                        in: 0...Double(model.pageCount - 1),
                        step: 1
                    ) { editing in
                        if !editing, let target = scrubPage {
                            model.goToPage(Int(target.rounded()))
                            scrubPage = nil
                        }
                    }
                    .accessibilityLabel("Page \(model.pageIndex + 1) of \(model.pageCount)")
                }

                Text("Page \(model.pageIndex + 1) of \(max(1, model.pageCount))")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .fixedSize()

                if model.zoomScale > 1.01 {
                    Button("1×") {
                        withAnimation(.snappy(duration: 0.2)) { model.resetZoom() }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Reset zoom")
                }

                Button {
                    if model.panelFocusEnabled {
                        model.nextPanelOrPage(isWideLandscape: isWideLandscape)
                    } else {
                        model.goNextPage(isWideLandscape: isWideLandscape)
                    }
                } label: {
                    Image(systemName: model.direction == .rtl ? "chevron.left" : "chevron.right")
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next")
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 50)
            .glassEffect(in: .capsule)
        }
    }

    @ViewBuilder
    private func keyboardShortcuts(isWideLandscape: Bool) -> some View {
        Group {
            Button("Left") { model.handleSideTap(isLeadingEdge: true, isWideLandscape: isWideLandscape) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("Right") { model.handleSideTap(isLeadingEdge: false, isWideLandscape: isWideLandscape) }
                .keyboardShortcut(.rightArrow, modifiers: [])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private var panelStatusText: String {
        if model.customCrop != nil {
            return "Custom Crop · Page \(model.pageIndex + 1)"
        }
        if model.currentSegmentation.usedFallback {
            return "Full Page (Irregular Layout) · Page \(model.pageIndex + 1)"
        }
        return "Panel \(model.panelIndex + 1) of \(model.currentSegmentation.panels.count)"
    }

    private var panelAccessibilityLabel: String {
        if model.customCrop != nil {
            return "Custom cropped view of page \(model.pageIndex + 1) of \(model.pageCount)"
        }
        return "Panel \(model.panelIndex + 1) of \(model.currentSegmentation.panels.count), page \(model.pageIndex + 1) of \(model.pageCount)"
    }
}

/// Interactive normalized crop overlay so readers can adjust panel framing when comic gutters are irregular.
private struct CropBoxEditor: View {
    let crop: ComicNormalizedRect
    let frameSize: CGSize
    let onUpdate: (ComicNormalizedRect) -> Void

    @State private var dragStartCrop: ComicNormalizedRect?

    var body: some View {
        let box = CGRect(
            x: crop.x * frameSize.width,
            y: crop.y * frameSize.height,
            width: crop.width * frameSize.width,
            height: crop.height * frameSize.height
        )

        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.45)
                .mask(
                    Rectangle()
                        .overlay(
                            Rectangle()
                                .frame(width: box.width, height: box.height)
                                .position(x: box.midX, y: box.midY)
                                .blendMode(.destinationOut)
                        )
                        .compositingGroup()
                )
                .allowsHitTesting(false)

            Rectangle()
                .strokeBorder(Color.accentColor, lineWidth: 2)
                .background(Color.white.opacity(0.02))
                .frame(width: box.width, height: box.height)
                .position(x: box.midX, y: box.midY)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let base = dragStartCrop ?? crop
                            if dragStartCrop == nil { dragStartCrop = base }
                            let dx = value.translation.width / max(1, frameSize.width)
                            let dy = value.translation.height / max(1, frameSize.height)
                            onUpdate(ComicPanelDetector.clampCrop(ComicNormalizedRect(
                                x: base.x + dx,
                                y: base.y + dy,
                                width: base.width,
                                height: base.height
                            )))
                        }
                        .onEnded { _ in dragStartCrop = nil }
                )

            Circle()
                .fill(Color.accentColor)
                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                .frame(width: 24, height: 24)
                .position(x: box.maxX, y: box.maxY)
                .accessibilityLabel("Resize crop box")
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let base = dragStartCrop ?? crop
                            if dragStartCrop == nil { dragStartCrop = base }
                            let dw = value.translation.width / max(1, frameSize.width)
                            let dh = value.translation.height / max(1, frameSize.height)
                            onUpdate(ComicPanelDetector.clampCrop(ComicNormalizedRect(
                                x: base.x,
                                y: base.y,
                                width: base.width + dw,
                                height: base.height + dh
                            )))
                        }
                        .onEnded { _ in dragStartCrop = nil }
                )
        }
        .frame(width: frameSize.width, height: frameSize.height)
    }
}
