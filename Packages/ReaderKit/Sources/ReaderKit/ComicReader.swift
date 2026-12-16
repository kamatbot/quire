// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import ImageIO
import LibraryCore
import Observation
import AppKit

/// Result of analyzing a comic page for panel boundaries.
public struct ComicPanelSegmentation: Equatable, Sendable {
    public let panels: [ComicNormalizedRect]
    public let usedFallback: Bool

    public static let fullPage = ComicPanelSegmentation(
        panels: [ComicNormalizedRect(x: 0, y: 0, width: 1, height: 1)],
        usedFallback: true
    )

    public init(panels: [ComicNormalizedRect], usedFallback: Bool) {
        self.panels = panels.isEmpty ? Self.fullPage.panels : panels
        self.usedFallback = usedFallback
    }
}

/// Heuristic comic panel detector with conservative ambiguity fallback to full-page view.
public enum ComicPanelDetector {
    /// Clamps a user-adjusted normalized crop rectangle within `[0, 1]` with safe minimum dimensions.
    public static func clampCrop(_ rect: ComicNormalizedRect) -> ComicNormalizedRect {
        let minSize = 0.1
        let rawW = rect.width.isFinite ? rect.width : 1.0
        let rawH = rect.height.isFinite ? rect.height : 1.0
        let width = min(max(rawW, minSize), 1.0)
        let height = min(max(rawH, minSize), 1.0)

        let rawX = rect.x.isFinite ? rect.x : 0.0
        let rawY = rect.y.isFinite ? rect.y : 0.0
        let x = min(max(rawX, 0.0), 1.0 - width)
        let y = min(max(rawY, 0.0), 1.0 - height)

        return ComicNormalizedRect(x: x, y: y, width: width, height: height)
    }

    /// Detects panel boxes on a comic page image, ordered in LTR or RTL reading order.
    /// When gutters are missing, uneven, or ambiguous, returns `.fullPage` (`usedFallback == true`)
    /// so irregular layouts or speech bubbles are never cropped awkwardly.
    public nonisolated static func detectPanels(
        in cgImage: CGImage,
        direction: ComicReadingDirection
    ) -> ComicPanelSegmentation {
        guard cgImage.width >= 32, cgImage.height >= 32 else { return .fullPage }

        let maxDim = 320.0
        let scale = min(1.0, maxDim / Double(max(cgImage.width, cgImage.height)))
        let w = max(32, Int((Double(cgImage.width) * scale).rounded()))
        let h = max(32, Int((Double(cgImage.height) * scale).rounded()))

        var pixels = [UInt8](repeating: 0, count: w * h)
        let space = CGColorSpaceCreateDeviceGray()
        let ok: Bool = pixels.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w,
                      space: space,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return .fullPage }

        enum Polarity { case light, dark }

        func isGutterSpan(mean: Double, mad: Double) -> Polarity? {
            guard mad <= 18 else { return nil }
            if mean >= 225 { return .light }
            if mean <= 30 { return .dark }
            return nil
        }

        let xMargin = max(1, w / 20)
        let xInnerEnd = max(xMargin + 1, w - xMargin)

        // 1. Classify rows as light gutter, dark gutter, or content.
        var rowPolarities = [Polarity?](repeating: nil, count: h)
        for y in 0..<h {
            let rowOffset = y * w
            var sum = 0
            let count = xInnerEnd - xMargin
            for x in xMargin..<xInnerEnd { sum += Int(pixels[rowOffset + x]) }
            let mean = Double(sum) / Double(count)
            var devSum = 0.0
            for x in xMargin..<xInnerEnd { devSum += abs(Double(pixels[rowOffset + x]) - mean) }
            let mad = devSum / Double(count)
            rowPolarities[y] = isGutterSpan(mean: mean, mad: mad)
        }

        let lightRows = rowPolarities.filter { $0 == .light }.count
        let darkRows = rowPolarities.filter { $0 == .dark }.count
        guard lightRows + darkRows > 0 else { return .fullPage }
        let dominantPolarity: Polarity = lightRows >= darkRows ? .light : .dark

        let rowIsContent = rowPolarities.map { $0 != dominantPolarity }
        let minHGap = max(2, Int(Double(h) * 0.012))
        let minBandH = max(12, Int(Double(h) * 0.12))
        let rowBands = extractContentSpans(rowIsContent, maxBridgeGap: minHGap, minSpan: minBandH)
        guard !rowBands.isEmpty else { return .fullPage }

        // 2. Within each horizontal band, find vertical gutters and split into panels.
        let minVGap = max(2, Int(Double(w) * 0.012))
        let minPanelW = max(12, Int(Double(w) * 0.14))
        var detected: [ComicNormalizedRect] = []

        for band in rowBands {
            var colIsContent = [Bool](repeating: true, count: w)
            let bandHeight = band.upperBound - band.lowerBound
            for x in 0..<w {
                var sum = 0
                for y in band { sum += Int(pixels[y * w + x]) }
                let mean = Double(sum) / Double(bandHeight)
                var devSum = 0.0
                for y in band { devSum += abs(Double(pixels[y * w + x]) - mean) }
                let mad = devSum / Double(bandHeight)
                if isGutterSpan(mean: mean, mad: mad) == dominantPolarity {
                    colIsContent[x] = false
                }
            }

            let colSpans = extractContentSpans(colIsContent, maxBridgeGap: minVGap, minSpan: minPanelW)
            guard !colSpans.isEmpty else { return .fullPage }
            let orderedCols = direction == .rtl ? Array(colSpans.reversed()) : colSpans

            for col in orderedCols {
                // Tighten top/bottom inside this column span.
                var top = band.lowerBound
                var bottom = band.upperBound - 1
                while top < bottom, spanIsGutter(pixels: pixels, width: w, y: top, cols: col, polarity: dominantPolarity) {
                    top += 1
                }
                while bottom > top, spanIsGutter(pixels: pixels, width: w, y: bottom, cols: col, polarity: dominantPolarity) {
                    bottom -= 1
                }

                let normX = Double(col.lowerBound) / Double(w)
                let normY = Double(top) / Double(h)
                let normW = Double(col.upperBound - col.lowerBound) / Double(w)
                let normH = Double(bottom - top + 1) / Double(h)

                if normW < 0.16 || normH < 0.14 {
                    return .fullPage
                }
                detected.append(clampCrop(ComicNormalizedRect(x: normX, y: normY, width: normW, height: normH)))
            }
        }

        // 3. Conservative ambiguity check: single panel or excessive fragmentation falls back cleanly.
        guard (2...9).contains(detected.count) else { return .fullPage }
        let coveredArea = detected.reduce(0.0) { $0 + $1.width * $1.height }
        guard coveredArea >= 0.35 else { return .fullPage }

        return ComicPanelSegmentation(panels: detected, usedFallback: false)
    }

    private nonisolated static func spanIsGutter(
        pixels: [UInt8],
        width: Int,
        y: Int,
        cols: Range<Int>,
        polarity: (some Any)?
    ) -> Bool {
        _ = polarity
        let count = cols.count
        guard count > 0 else { return false }
        var sum = 0
        let offset = y * width
        for x in cols { sum += Int(pixels[offset + x]) }
        let mean = Double(sum) / Double(count)
        var dev = 0.0
        for x in cols { dev += abs(Double(pixels[offset + x]) - mean) }
        let mad = dev / Double(count)
        guard mad <= 18 else { return false }
        return mean >= 225 || mean <= 30
    }

    private nonisolated static func extractContentSpans(
        _ mask: [Bool],
        maxBridgeGap: Int,
        minSpan: Int
    ) -> [Range<Int>] {
        var spans: [Range<Int>] = []
        var i = 0
        while i < mask.count {
            if mask[i] {
                let start = i
                var end = i + 1
                i += 1
                while i < mask.count {
                    if mask[i] {
                        end = i + 1
                        i += 1
                    } else {
                        // Look ahead to see if this is a tiny artifact gap inside a panel.
                        var gapEnd = i
                        while gapEnd < mask.count, !mask[gapEnd], gapEnd - i <= maxBridgeGap {
                            gapEnd += 1
                        }
                        if gapEnd < mask.count, mask[gapEnd], gapEnd - i <= maxBridgeGap {
                            end = gapEnd + 1
                            i = gapEnd + 1
                        } else {
                            break
                        }
                    }
                }
                if end - start >= minSpan {
                    spans.append(start..<end)
                }
            } else {
                i += 1
            }
        }
        return spans
    }
}

/// Thread-safe source actor wrapping a `CBZ` archive (or test page provider) for off-main-actor image decoding.
actor ComicPageSource {
    private let cbz: CBZ?
    private let pageDataProvider: (@Sendable (Int) throws -> Data)?
    nonisolated let pageCount: Int

    init(url: URL) throws {
        let cbz = try CBZ(url: url)
        self.cbz = cbz
        self.pageDataProvider = nil
        self.pageCount = cbz.pageCount
    }

    init(pageCount: Int, provider: @escaping @Sendable (Int) throws -> Data) {
        self.cbz = nil
        self.pageDataProvider = provider
        self.pageCount = max(0, pageCount)
    }

    func decodeImage(at index: Int) -> CGImage? {
        guard (0..<pageCount).contains(index) else { return nil }
        let data: Data?
        if let cbz {
            data = try? cbz.pageImageData(at: index)
        } else if let pageDataProvider {
            data = try? pageDataProvider(index)
        } else {
            data = nil
        }
        guard let data,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return cg
    }
}

/// Manages CBZ page navigation, LTR/RTL spreads, zoom/pan, reversible panel focus, and independent preference persistence.
@MainActor @Observable
public final class ComicReaderModel {
    public let library: Library
    public let bookId: String
    public let title: String
    public let pageCount: Int

    public private(set) var pageIndex: Int
    public private(set) var preference: ComicReadingPreference
    public private(set) var currentSegmentation: ComicPanelSegmentation = .fullPage
    public var panOffset: CGSize = .zero
    public var chromeVisible = true
    public var isAdjustingCrop = false
    public private(set) var pageImages: [Int: CGImage] = [:]

    @ObservationIgnored private let source: ComicPageSource
    @ObservationIgnored private let saver: PositionSaver
    @ObservationIgnored private var preferenceTask: Task<Void, Never>?
    @ObservationIgnored private var loadTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var segmentationCache: [Int: ComicPanelSegmentation] = [:]

    init(
        library: Library,
        bookId: String,
        source: ComicPageSource,
        title: String,
        savedLocator: Locator?,
        preference: ComicReadingPreference
    ) {
        self.library = library
        self.bookId = bookId
        self.source = source
        self.title = title
        self.pageCount = source.pageCount
        self.preference = preference
        self.saver = PositionSaver(library: library, bookId: bookId)
        let clamped = source.pageCount > 0 ? min(max(0, savedLocator?.spineIndex ?? 0), source.pageCount - 1) : 0
        self.pageIndex = clamped
    }

    isolated deinit {
        preferenceTask?.cancel()
        for task in loadTasks.values { task.cancel() }
    }

    public var direction: ComicReadingDirection { preference.direction }
    public var spreadMode: ComicSpreadMode { preference.spreadMode }
    public var panelFocusEnabled: Bool { preference.panelFocusEnabled }
    public var panelIndex: Int { preference.panelIndex }
    public var zoomScale: Double { preference.zoomScale }
    public var customCrop: ComicNormalizedRect? { preference.customCrop }

    public var activeCropRect: ComicNormalizedRect {
        guard panelFocusEnabled else {
            return ComicNormalizedRect(x: 0, y: 0, width: 1, height: 1)
        }
        if let custom = preference.customCrop {
            return ComicPanelDetector.clampCrop(custom)
        }
        if currentSegmentation.panels.indices.contains(panelIndex) {
            return currentSegmentation.panels[panelIndex]
        }
        return ComicNormalizedRect(x: 0, y: 0, width: 1, height: 1)
    }

    public var progress: Double {
        guard pageCount > 1 else { return pageCount == 1 ? 1.0 : 0.0 }
        return Double(pageIndex) / Double(pageCount - 1)
    }

    // MARK: - Spreads & Navigation

    public func effectiveSpreadCount(isWideLandscape: Bool) -> Int {
        guard pageCount > 1 else { return 1 }
        switch spreadMode {
        case .single: return 1
        case .double: return 2
        case .auto: return isWideLandscape ? 2 : 1
        }
    }

    /// Page indices visible on screen in visual left-to-right display order.
    public func visiblePageIndices(isWideLandscape: Bool) -> [Int] {
        guard pageCount > 0 else { return [] }
        if panelFocusEnabled || effectiveSpreadCount(isWideLandscape: isWideLandscape) == 1 {
            return [pageIndex]
        }
        let base = (pageIndex / 2) * 2
        var pair = [base]
        if base + 1 < pageCount { pair.append(base + 1) }
        return direction == .rtl ? pair.reversed() : pair
    }

    public func goToPage(_ index: Int, panelAtEnd: Bool = false) {
        guard pageCount > 0 else { return }
        let clamped = min(max(0, index), pageCount - 1)
        let changed = clamped != pageIndex
        pageIndex = clamped
        panOffset = .zero

        if changed {
            // A user crop describes the current page only. Reusing it can hide
            // dialogue when the next page has different panel geometry.
            preference.customCrop = nil
            preference.panelIndex = 0
            saver.schedule(Locator(spineIndex: clamped, progression: 0), progress: progress)
        }

        if segmentationCache[clamped] == nil, let image = pageImages[clamped] {
            segmentationCache[clamped] = ComicPanelDetector.detectPanels(in: image, direction: direction)
        }
        if let cached = segmentationCache[clamped] {
            currentSegmentation = cached
            if panelAtEnd {
                preference.panelIndex = max(0, cached.panels.count - 1)
            } else {
                preference.panelIndex = min(preference.panelIndex, max(0, cached.panels.count - 1))
            }
        } else {
            currentSegmentation = .fullPage
            preference.panelIndex = 0
        }

        if changed {
            schedulePreferenceSave()
        }
        ensurePagesLoaded(around: clamped, selectLastPanelOnLoad: panelAtEnd)
    }

    public func goNextPage(isWideLandscape: Bool = false) {
        guard pageCount > 0 else { return }
        let step = (panelFocusEnabled || effectiveSpreadCount(isWideLandscape: isWideLandscape) == 1) ? 1 : 2
        if step == 2 {
            let base = (pageIndex / 2) * 2
            let next = base + 2
            if next + 1 == pageCount - 1 {
                // Final spread of an even-sized book: land on its last page so progress reaches 100%.
                goToPage(pageCount - 1)
            } else if next < pageCount {
                goToPage(next)
            } else if pageIndex < pageCount - 1 {
                // The last page of an even-sized book is the second half of this spread.
                goToPage(pageCount - 1)
            }
        } else if pageIndex + 1 < pageCount {
            goToPage(pageIndex + 1)
        }
    }

    public func goPreviousPage(isWideLandscape: Bool = false) {
        guard pageCount > 0 else { return }
        let step = (panelFocusEnabled || effectiveSpreadCount(isWideLandscape: isWideLandscape) == 1) ? 1 : 2
        if step == 2 {
            let base = (pageIndex / 2) * 2
            let prev = max(0, base - 2)
            if prev != base { goToPage(prev) }
        } else if pageIndex > 0 {
            goToPage(pageIndex - 1)
        }
    }

    /// Handles left/right edge taps respecting LTR vs RTL reading direction.
    public func handleSideTap(isLeadingEdge: Bool, isWideLandscape: Bool) {
        let forward = direction == .rtl ? isLeadingEdge : !isLeadingEdge
        if forward {
            if panelFocusEnabled {
                nextPanelOrPage(isWideLandscape: isWideLandscape)
            } else {
                goNextPage(isWideLandscape: isWideLandscape)
            }
        } else {
            if panelFocusEnabled {
                previousPanelOrPage(isWideLandscape: isWideLandscape)
            } else {
                goPreviousPage(isWideLandscape: isWideLandscape)
            }
        }
    }

    // MARK: - Panel Focus & Preferences

    public func setDirection(_ newDirection: ComicReadingDirection) {
        guard preference.direction != newDirection else { return }
        preference.direction = newDirection
        // Re-segment current page in the new LTR/RTL reading order.
        segmentationCache.removeAll()
        if let cg = pageImages[pageIndex] {
            let seg = ComicPanelDetector.detectPanels(in: cg, direction: newDirection)
            segmentationCache[pageIndex] = seg
            currentSegmentation = seg
            preference.panelIndex = min(preference.panelIndex, max(0, seg.panels.count - 1))
        }
        schedulePreferenceSave()
    }

    public func setSpreadMode(_ mode: ComicSpreadMode) {
        guard preference.spreadMode != mode else { return }
        preference.spreadMode = mode
        schedulePreferenceSave()
    }

    public func setPanelFocusEnabled(_ enabled: Bool) {
        guard preference.panelFocusEnabled != enabled else { return }
        preference.panelFocusEnabled = enabled
        panOffset = .zero
        if enabled {
            if let cg = pageImages[pageIndex], segmentationCache[pageIndex] == nil {
                let seg = ComicPanelDetector.detectPanels(in: cg, direction: direction)
                segmentationCache[pageIndex] = seg
                currentSegmentation = seg
            }
            preference.panelIndex = min(preference.panelIndex, max(0, currentSegmentation.panels.count - 1))
        } else {
            isAdjustingCrop = false
        }
        schedulePreferenceSave()
    }

    public func nextPanelOrPage(isWideLandscape: Bool = false) {
        guard panelFocusEnabled else {
            goNextPage(isWideLandscape: isWideLandscape)
            return
        }
        if preference.customCrop != nil {
            goNextPage(isWideLandscape: isWideLandscape)
            return
        }
        if preference.panelIndex + 1 < currentSegmentation.panels.count {
            preference.panelIndex += 1
            panOffset = .zero
            schedulePreferenceSave()
        } else if pageIndex + 1 < pageCount {
            goToPage(pageIndex + 1)
        }
    }

    public func previousPanelOrPage(isWideLandscape: Bool = false) {
        guard panelFocusEnabled else {
            goPreviousPage(isWideLandscape: isWideLandscape)
            return
        }
        if preference.customCrop != nil {
            goPreviousPage(isWideLandscape: isWideLandscape)
            return
        }
        if preference.panelIndex > 0 {
            preference.panelIndex -= 1
            panOffset = .zero
            schedulePreferenceSave()
        } else if pageIndex > 0 {
            goToPage(pageIndex - 1, panelAtEnd: true)
        }
    }

    public func setCustomCrop(_ rect: ComicNormalizedRect?) {
        preference.customCrop = rect.map(ComicPanelDetector.clampCrop)
        schedulePreferenceSave()
    }

    public func setZoomScale(_ scale: Double) {
        let clamped = scale.isFinite ? min(max(scale, 1.0), 5.0) : 1.0
        preference.zoomScale = clamped
        if clamped <= 1.01 {
            panOffset = .zero
        }
        schedulePreferenceSave()
    }

    public func resetZoom() {
        panOffset = .zero
        setZoomScale(1.0)
    }

    // MARK: - Page Image Loading & Persistence

    public func loadInitialPages() async {
        guard pageCount > 0 else { return }
        await loadPage(at: pageIndex, selectLastPanelOnLoad: false)
        ensurePagesLoaded(around: pageIndex, selectLastPanelOnLoad: false)
        // Record the open itself: a one-page book, or one closed on its first page, never changes page.
        saver.schedule(Locator(spineIndex: pageIndex, progression: 0), progress: progress)
    }

    public func flush() async {
        await saver.flush()
        await preferenceTask?.value
    }

    private func ensurePagesLoaded(around center: Int, selectLastPanelOnLoad: Bool) {
        guard pageCount > 0 else { return }
        let lo = max(0, center - 1)
        let hi = min(pageCount - 1, center + 2)
        let keep = Set(lo...hi)

        for key in pageImages.keys where !keep.contains(key) {
            pageImages.removeValue(forKey: key)
        }
        for (idx, task) in loadTasks where !keep.contains(idx) {
            task.cancel()
            loadTasks.removeValue(forKey: idx)
        }

        for idx in lo...hi where pageImages[idx] == nil && loadTasks[idx] == nil {
            loadTasks[idx] = Task { [weak self] in
                guard let self else { return }
                await self.loadPage(at: idx, selectLastPanelOnLoad: selectLastPanelOnLoad && idx == center)
                self.loadTasks.removeValue(forKey: idx)
            }
        }
    }

    private func loadPage(at index: Int, selectLastPanelOnLoad: Bool) async {
        guard (0..<pageCount).contains(index) else { return }
        if let existing = pageImages[index] {
            applySegmentation(for: existing, at: index, selectLastPanel: selectLastPanelOnLoad)
            return
        }
        guard let cg = await source.decodeImage(at: index), !Task.isCancelled else { return }
        pageImages[index] = cg
        applySegmentation(for: cg, at: index, selectLastPanel: selectLastPanelOnLoad)
    }

    private func applySegmentation(for cg: CGImage, at index: Int, selectLastPanel: Bool) {
        let seg = segmentationCache[index] ?? ComicPanelDetector.detectPanels(in: cg, direction: direction)
        segmentationCache[index] = seg
        if index == pageIndex {
            currentSegmentation = seg
            if selectLastPanel {
                preference.panelIndex = max(0, seg.panels.count - 1)
            } else {
                preference.panelIndex = min(preference.panelIndex, max(0, seg.panels.count - 1))
            }
        }
    }

    private func schedulePreferenceSave() {
        let snapshot = preference
        let previous = preferenceTask
        let library = self.library
        previous?.cancel()
        // Debounced: a crop drag calls this every frame; only the last snapshot needs writing.
        preferenceTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await previous?.value
            try? await library.saveComicPreference(snapshot)
        }
    }
}
