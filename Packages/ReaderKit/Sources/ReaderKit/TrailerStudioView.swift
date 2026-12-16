// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import LibraryCore
import SwiftUI
import AppKit

// MARK: - Exporter Errors & Types

public enum TrailerExportError: Error, LocalizedError, Sendable, Equatable {
    case validationFailed([TrailerValidationIssue])
    case insufficientDiskSpace(availableBytes: Int64, requiredBytes: Int64)
    case failedToLoadShotImage(shotIndex: Int, title: String)
    case writerSetupFailed(String)
    case writerFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .validationFailed(let issues):
            return TrailerValidationFormatter.describe(issues).first ?? "Trailer storyboard validation failed."
        case .insufficientDiskSpace(let available, let required):
            let availMB = max(0, available / 1_000_000)
            let reqMB = max(1, required / 1_000_000)
            return "Not enough free storage (\(availMB) MB available, \(reqMB) MB needed)."
        case .failedToLoadShotImage(let index, let title):
            return "Shot \(index + 1) (“\(title)”) image could not be loaded."
        case .writerSetupFailed(let reason):
            return "Could not configure video exporter: \(reason)"
        case .writerFailed(let reason):
            return "Video export failed: \(reason)"
        case .cancelled:
            return "Trailer export was cancelled."
        }
    }
}

enum TrailerValidationFormatter {
    static func describe(_ issues: [TrailerValidationIssue]) -> [String] {
        issues.map { issue in
            switch issue {
            case .invalidShotCount(let actual, let expected):
                return "Storyboard needs \(expected) shots (currently \(actual))."
            case .invalidTotalDuration(let actual, let expected):
                return String(format: "Total duration must be %.1fs (currently %.1fs).", expected, actual)
            case .invalidShotDuration(let idx, let title, let dur):
                return String(format: "Shot %d (“%@”) has invalid duration %.1fs.", idx + 1, title, dur)
            case .spoilerViolation(let idx, let title, let threshold, let limit):
                let tPct = Int((threshold * 100).rounded())
                let lPct = Int((limit * 100).rounded())
                return "Shot \(idx + 1) (“\(title)”) threshold \(tPct)% exceeds spoiler limit \(lPct)%."
            case .missingImage(let idx, let title):
                return "Shot \(idx + 1) (“\(title)”) is missing a valid still image."
            case .emptyCaption(let idx, let title):
                return "Shot \(idx + 1) (“\(title)”) needs a short caption."
            case .captionTooLong(let idx, let title, let length, let maxLength):
                return "Shot \(idx + 1) (“\(title)”) caption is \(length) characters (max \(maxLength))."
            }
        }
    }
}

// MARK: - On-Device H.264 Exporter

public struct TrailerVideoExporter: Sendable {
    public static let fps: Int32 = 24
    public static let defaultMinimumFreeBytes: Int64 = 25_000_000

    public init() {}

    /// Exports a silent 12.0-second H.264 `.mp4` for `storyboard` using `AVAssetWriter`.
    /// Checks disk space via `URLResourceKey.volumeAvailableCapacityForImportantUsageKey`,
    /// reports progress `0.0...1.0`, and removes any partial/temporary `.mp4` immediately on cancel or failure.
    @concurrent public func export(
        storyboard: TrailerStoryboard,
        maxSpoilerProgress: Double,
        to destinationURL: URL? = nil,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        minimumFreeBytes: Int64 = TrailerVideoExporter.defaultMinimumFreeBytes,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        try Task.checkCancellation()

        let validation = storyboard.validateForExport(maxSpoilerProgress: maxSpoilerProgress)
        guard validation.isValid else {
            throw TrailerExportError.validationFailed(validation.issues)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        try Self.verifyAvailableDiskSpace(at: temporaryDirectory, minimumFreeBytes: minimumFreeBytes)

        let size = storyboard.aspectRatio.pixelSize
        var renderedShots: [(cgImage: CGImage, frameCount: Int)] = []
        renderedShots.reserveCapacity(storyboard.shots.count)

        for (index, shot) in storyboard.shots.enumerated() {
            try Task.checkCancellation()
            let frameImage = try Self.renderFrame(storyboard: storyboard, index: index)
            let count = max(1, Int((shot.durationSeconds * Double(Self.fps)).rounded()))
            renderedShots.append((frameImage, count))
        }

        let tempURL = temporaryDirectory.appending(path: "trailer-working-\(UUID().uuidString).mp4")
        if fm.fileExists(atPath: tempURL.path) {
            try? fm.removeItem(at: tempURL)
        }

        let session = try WriterSession(outputURL: tempURL, width: size.width, height: size.height)
        var completed = false
        defer {
            if !completed {
                session.cancel()
                try? fm.removeItem(at: tempURL)
            }
        }

        let totalFrames = renderedShots.reduce(0) { $0 + $1.frameCount }
        var frameIndex = 0
        progress?(0.0)

        for (shotImage, shotFrames) in renderedShots {
            for localFrame in 0..<shotFrames {
                try Task.checkCancellation()
                while !session.isReadyForMoreMediaData {
                    try Task.checkCancellation()
                    guard session.isWriting else {
                        throw TrailerExportError.writerFailed(session.errorMessage ?? "Video encoding stopped.")
                    }
                    try await Task.sleep(for: .milliseconds(4))
                }
                try Task.checkCancellation()

                // Subtle slow push-in (1.00 -> 1.03) over the 3-second shot.
                let t = shotFrames > 1 ? Double(localFrame) / Double(shotFrames - 1) : 0.0
                let scale = 1.0 + 0.03 * t
                let pixelBuffer = try session.makePixelBuffer(from: shotImage, scale: scale)
                let pts = CMTime(value: Int64(frameIndex), timescale: Self.fps)
                guard session.append(pixelBuffer, at: pts) else {
                    throw TrailerExportError.writerFailed(session.errorMessage ?? "Unable to append frame \(frameIndex).")
                }

                frameIndex += 1
                let pct = min(0.95, Double(frameIndex) / Double(max(1, totalFrames)) * 0.95)
                progress?(pct)
                try Task.checkCancellation()
            }
        }

        try Task.checkCancellation()
        let endTime = CMTime(value: Int64(totalFrames), timescale: Self.fps)
        try await session.finish(at: endTime)
        try Task.checkCancellation()

        let finalURL: URL
        if let destinationURL {
            try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: destinationURL)
            }
            finalURL = destinationURL
        } else {
            let outputURL = temporaryDirectory.appending(path: "trailer-\(UUID().uuidString).mp4")
            try fm.moveItem(at: tempURL, to: outputURL)
            finalURL = outputURL
        }

        completed = true
        progress?(1.0)
        return finalURL
    }

    static func verifyAvailableDiskSpace(at directory: URL, minimumFreeBytes: Int64) throws {
        guard minimumFreeBytes > 0 else { return }
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage {
            if important < minimumFreeBytes {
                throw TrailerExportError.insufficientDiskSpace(availableBytes: important, requiredBytes: minimumFreeBytes)
            }
        } else if let basic = values?.volumeAvailableCapacity {
            let b = Int64(basic)
            if b < minimumFreeBytes {
                throw TrailerExportError.insufficientDiskSpace(availableBytes: b, requiredBytes: minimumFreeBytes)
            }
        }
    }

    static func loadCGImage(from url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Generates an on-device title/atmosphere PNG still so users always have valid stills even before creating AI scenes.
    static func generateTitleStill(
        title: String,
        subtitle: String,
        seed: Int,
        to url: URL
    ) throws -> URL {
        let width = 1080
        let height = 1080
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw TrailerExportError.writerSetupFailed("Could not allocate title still buffer.")
        }

        let palettes: [(top: CGColor, bottom: CGColor, accent: CGColor)] = [
            (CGColor(red: 0.09, green: 0.12, blue: 0.18, alpha: 1),
             CGColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1),
             CGColor(red: 0.87, green: 0.69, blue: 0.34, alpha: 1)),
            (CGColor(red: 0.14, green: 0.10, blue: 0.09, alpha: 1),
             CGColor(red: 0.05, green: 0.04, blue: 0.04, alpha: 1),
             CGColor(red: 0.82, green: 0.56, blue: 0.36, alpha: 1)),
            (CGColor(red: 0.08, green: 0.15, blue: 0.14, alpha: 1),
             CGColor(red: 0.03, green: 0.06, blue: 0.07, alpha: 1),
             CGColor(red: 0.58, green: 0.80, blue: 0.72, alpha: 1)),
            (CGColor(red: 0.13, green: 0.11, blue: 0.17, alpha: 1),
             CGColor(red: 0.05, green: 0.04, blue: 0.07, alpha: 1),
             CGColor(red: 0.78, green: 0.72, blue: 0.90, alpha: 1)),
        ]
        let p = palettes[Int(seed.magnitude % UInt(palettes.count))]
        if let grad = CGGradient(colorsSpace: space, colors: [p.top, p.bottom] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: height), end: CGPoint(x: width, y: 0), options: [])
        }

        ctx.setStrokeColor(p.accent)
        ctx.setLineWidth(3)
        ctx.stroke(CGRect(x: 56, y: 56, width: width - 112, height: height - 112))

        drawCenteredText(
            in: ctx,
            text: title,
            rect: CGRect(x: 100, y: 420, width: width - 200, height: 260),
            fontSize: 64,
            bold: true,
            color: CGColor(red: 0.96, green: 0.95, blue: 0.92, alpha: 1)
        )
        drawCenteredText(
            in: ctx,
            text: subtitle,
            rect: CGRect(x: 120, y: 300, width: width - 240, height: 100),
            fontSize: 28,
            bold: false,
            color: p.accent
        )

        guard let img = ctx.makeImage() else {
            throw TrailerExportError.writerSetupFailed("Could not snapshot title still.")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw TrailerExportError.writerSetupFailed("Could not create PNG destination.")
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw TrailerExportError.writerSetupFailed("Could not write title still PNG.")
        }
        return url
    }

    // Preview and encoded frames must use the same crop and caption layout.
    static func renderFrame(storyboard: TrailerStoryboard, index: Int) throws -> CGImage {
        guard storyboard.shots.indices.contains(index) else { throw TrailerExportError.cancelled }
        let shot = storyboard.shots[index]
        guard let url = shot.imageURL, let image = loadCGImage(from: url) else {
            throw TrailerExportError.failedToLoadShotImage(shotIndex: index, title: shot.title)
        }
        let size = storyboard.aspectRatio.pixelSize
        return try renderShotFrame(
            sourceImage: image, bookTitle: storyboard.bookTitle, caption: shot.caption,
            shotNumber: index + 1, totalShots: storyboard.shots.count,
            width: size.width, height: size.height,
            preserveEdges: shot.assetId == "book-cover" || shot.assetId.hasPrefix("title-still-")
        )
    }

    private static func renderShotFrame(
        sourceImage: CGImage,
        bookTitle: String,
        caption: String,
        shotNumber: Int,
        totalShots: Int,
        width: Int,
        height: Int,
        preserveEdges: Bool
    ) throws -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            throw TrailerExportError.writerSetupFailed("Could not create shot rendering context.")
        }

        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.setFillColor(CGColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 1))
        ctx.fill(canvas)

        // Keep cover typography and generated title stills inside the crop, including the 3% push-in.
        let iw = CGFloat(sourceImage.width)
        let ih = CGFloat(sourceImage.height)
        let sx = CGFloat(width) / max(1, iw)
        let sy = CGFloat(height) / max(1, ih)
        let scale = preserveEdges ? min(sx * 0.94, sy * 0.66) : max(sx, sy)
        let drawW = iw * scale
        let drawH = ih * scale
        let drawRect = CGRect(x: (CGFloat(width) - drawW) / 2, y: (CGFloat(height) - drawH) / 2, width: drawW, height: drawH)
        ctx.draw(sourceImage, in: drawRect)

        // Bottom dark scrim for legible captions.
        if let scrim = CGGradient(
            colorsSpace: space,
            colors: [
                CGColor(red: 0, green: 0, blue: 0, alpha: 0.86),
                CGColor(red: 0, green: 0, blue: 0, alpha: 0.0)
            ] as CFArray,
            locations: [0, 1]
        ) {
            ctx.drawLinearGradient(
                scrim,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 0, y: CGFloat(height) * 0.45),
                options: []
            )
        }

        // Top subtle header scrim + book title.
        if let topScrim = CGGradient(
            colorsSpace: space,
            colors: [
                CGColor(red: 0, green: 0, blue: 0, alpha: 0.65),
                CGColor(red: 0, green: 0, blue: 0, alpha: 0.0)
            ] as CFArray,
            locations: [0, 1]
        ) {
            ctx.drawLinearGradient(
                topScrim,
                start: CGPoint(x: 0, y: CGFloat(height)),
                end: CGPoint(x: 0, y: CGFloat(height) * 0.80),
                options: []
            )
        }

        let header = "\(bookTitle.uppercased())  ·  \(shotNumber)/\(totalShots)"
        drawCenteredText(
            in: ctx,
            text: header,
            rect: CGRect(x: 36, y: CGFloat(height) - 96, width: CGFloat(width) - 72, height: 52),
            fontSize: 18,
            bold: true,
            color: CGColor(red: 0.90, green: 0.78, blue: 0.50, alpha: 0.95)
        )

        let captionHeight = preserveEdges ? CGFloat(height) * 0.12 : CGFloat(height) * 0.18
        drawCenteredText(
            in: ctx,
            text: caption,
            rect: CGRect(x: 44, y: CGFloat(height) * 0.035, width: CGFloat(width) - 88, height: captionHeight),
            fontSize: height > 900 ? 34 : 28,
            bold: false,
            color: CGColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1)
        )

        guard let out = ctx.makeImage() else {
            throw TrailerExportError.writerSetupFailed("Could not snapshot rendered shot.")
        }
        return out
    }

    private static func drawCenteredText(
        in ctx: CGContext,
        text: String,
        rect: CGRect,
        fontSize: CGFloat,
        bold: Bool,
        color: CGColor
    ) {
        var alignment = CTTextAlignment.center
        var lineBreak = CTLineBreakMode.byWordWrapping
        let paragraphStyle: CTParagraphStyle = withUnsafePointer(to: &alignment) { alignPtr in
            withUnsafePointer(to: &lineBreak) { breakPtr in
                let settings = [
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignPtr),
                    CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: breakPtr),
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }
        var size = fontSize
        while size >= 12 {
            let font = CTFontCreateWithName((bold ? "Georgia-Bold" : "Georgia") as CFString, size, nil)
            let attr = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
                NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): color,
                NSAttributedString.Key(rawValue: kCTParagraphStyleAttributeName as String): paragraphStyle,
            ])
            let framesetter = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
            let range = CFRange(location: 0, length: attr.length)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter, range, nil, CGSize(width: rect.width, height: .greatestFiniteMagnitude), nil
            )
            var bounds = rect
            bounds.size.height = min(rect.height, ceil(measured.height) + 4)
            bounds.origin.y = rect.midY - bounds.height / 2
            let frame = CTFramesetterCreateFrame(framesetter, range, CGPath(rect: bounds, transform: nil), nil)
            if CTFrameGetVisibleStringRange(frame).length == attr.length || size == 12 {
                CTFrameDraw(frame, ctx)
                break
            }
            size = max(12, size - 2)
        }
    }
}

/// Isolates `AVAssetWriter` state for serial frame-by-frame writing under Swift 6 strict concurrency.
private final class WriterSession: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let width: Int
    private let height: Int

    init(outputURL: URL, width: Int, height: Int) throws {
        self.width = width
        self.height = height
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            throw TrailerExportError.writerSetupFailed(error.localizedDescription)
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(1_500_000, width * height * 4),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ]
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false

        let bufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: bufferAttributes
        )

        guard writer.canAdd(input) else {
            throw TrailerExportError.writerSetupFailed("AVAssetWriter cannot accept H.264 video input.")
        }
        writer.add(input)

        guard writer.startWriting() else {
            throw TrailerExportError.writerSetupFailed(writer.error?.localizedDescription ?? "startWriting failed.")
        }
        writer.startSession(atSourceTime: .zero)
    }

    var isWriting: Bool { writer.status == .writing }
    var isReadyForMoreMediaData: Bool { input.isReadyForMoreMediaData }
    var errorMessage: String? { writer.error?.localizedDescription }

    func makePixelBuffer(from image: CGImage, scale: Double) throws -> CVPixelBuffer {
        var pixelBufferOut: CVPixelBuffer?
        let status: CVReturn
        if let pool = adaptor.pixelBufferPool {
            status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
        } else {
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            ]
            status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pixelBufferOut
            )
        }
        guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else {
            throw TrailerExportError.writerFailed("Failed to allocate CVPixelBuffer (code \(status)).")
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw TrailerExportError.writerFailed("CVPixelBuffer base address unavailable.")
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            throw TrailerExportError.writerFailed("Could not create CGContext for CVPixelBuffer.")
        }

        let drawW = CGFloat(width) * scale
        let drawH = CGFloat(height) * scale
        let rect = CGRect(
            x: (CGFloat(width) - drawW) / 2,
            y: (CGFloat(height) - drawH) / 2,
            width: drawW,
            height: drawH
        )
        ctx.draw(image, in: rect)
        return pixelBuffer
    }

    func append(_ buffer: CVPixelBuffer, at pts: CMTime) -> Bool {
        adaptor.append(buffer, withPresentationTime: pts)
    }

    func cancel() {
        input.markAsFinished()
        writer.cancelWriting()
    }

    func finish(at endTime: CMTime) async throws {
        input.markAsFinished()
        writer.endSession(atSourceTime: endTime)
        await withCheckedContinuation { continuation in
            writer.finishWriting {
                continuation.resume()
            }
        }
        if writer.status != .completed {
            throw TrailerExportError.writerFailed(writer.error?.localizedDescription ?? "Writer finished with status \(writer.status.rawValue).")
        }
    }
}

// MARK: - Still Source Catalog

struct TrailerStillOption: Identifiable, Hashable {
    let id: String
    let title: String
    let imageURL: URL
    let spoilerThreshold: Double
    let defaultCaption: String
    let sourceLabel: String
}

// MARK: - Studio View

private struct TrailerPreviewFrame: View {
    let board: TrailerStoryboard
    let index: Int
    @State private var frame: CGImage?

    var body: some View {
        Group {
            if let frame {
                Image(decorative: frame, scale: 1).resizable()
            } else {
                ProgressView()
            }
        }
        .task(id: board) {
            let board = board
            let index = index
            let result = await Task.detached {
                try? TrailerVideoExporter.renderFrame(storyboard: board, index: index)
            }.value
            guard !Task.isCancelled else { return }
            frame = result
        }
    }
}

public struct BookTrailerStudioView: View {
    let library: Library
    let bookId: String
    let explicitTitle: String?

    @Environment(\.dismiss) private var dismiss

    @State private var stillsDir = FileManager.default.temporaryDirectory
        .appending(path: "Quire-Trailer-\(UUID().uuidString)", directoryHint: .isDirectory)
    @State private var bookTitle: String
    @State private var storyboard: TrailerStoryboard
    private let spoilerCeiling: Double?
    @State private var catalog: [TrailerStillOption] = []
    private var availableStills: [TrailerStillOption] {
        catalog.filter { $0.spoilerThreshold <= activeSpoilerLimit + 1e-9 }
    }
    @State private var readingProgress = 0.0
    @State private var isFinished = false
    @State private var includeFinishedEdition = false
    @State private var useStricterLimit = false
    @State private var stricterLimit = 1.0

    @State private var validationResult: TrailerValidationResult?
    @State private var replacingShotIndex: Int?

    // Muted 12-second preview playback (4 × 3.0s).
    @State private var isPlayingPreview = false
    @State private var previewElapsedSeconds = 0.0
    @State private var previewTask: Task<Void, Never>?

    // H.264 export state.
    @State private var isExporting = false
    @State private var exportProgress = 0.0
    @State private var exportRevision = 0
    @State private var exportTask: Task<Void, Never>?
    @State private var exportedVideoURL: URL?
    @State private var exportError: String?

    public init(library: Library, bookId: String, title: String? = nil,
                spoilerCeiling: Double? = nil, finishedEdition: Bool = false) {
        self.spoilerCeiling = spoilerCeiling
        _includeFinishedEdition = State(initialValue: finishedEdition)
        self.library = library
        self.bookId = bookId
        self.explicitTitle = title
        let initialTitle = title ?? "Book Trailer"
        _bookTitle = State(initialValue: initialTitle)
        _storyboard = State(initialValue: TrailerStoryboard(bookId: bookId, bookTitle: initialTitle, aspectRatio: .vertical9x16, shots: []))
    }

    private var activeSpoilerLimit: Double {
        let base = (isFinished && includeFinishedEdition) ? 1.0 : readingProgress
        return min(spoilerCeiling ?? 1, useStricterLimit ? min(base, stricterLimit) : base)
    }

    private var previewShotIndex: Int {
        guard !storyboard.shots.isEmpty else { return 0 }
        let idx = Int(previewElapsedSeconds / 3.0)
        return min(max(idx, 0), storyboard.shots.count - 1)
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    headerBanner
                    previewPlayerSection
                    aspectAndSpoilerSection
                    storyboardSection
                    validationAndExportSection
                }
                .padding(16)
            }
            .navigationTitle("Book Trailer Studio")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(minWidth: 760, minHeight: 680)
        .task {
            await loadCatalog()
        }
        .onChange(of: activeSpoilerLimit) { _, limit in
            storyboard = storyboard.limited(to: limit)
            invalidateExport()
            stopPreview(resetElapsed: true)
        }
        .onChange(of: storyboard) { invalidateExport() }
        .onDisappear {
            stopPreview(resetElapsed: true)
            invalidateExport()
            try? FileManager.default.removeItem(at: stillsDir)
        }
        .sheet(isPresented: Binding(get: { replacingShotIndex != nil }, set: { if !$0 { replacingShotIndex = nil } })) {
            if let index = replacingShotIndex {
                stillPickerSheet(forShotIndex: index)
            }
        }
    }

    private var headerBanner: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(bookTitle)
                    .font(.headline)
                Text("4 shots × 3.0s = 12.0s silent H.264 MP4 · Muted (no unlicensed audio)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Label("Spoiler Cap: \(Int((activeSpoilerLimit * 100).rounded()))%", systemImage: "eye.slash")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.fill.secondary, in: .capsule)
        }
    }

    private var previewPlayerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Muted 12-Second Preview")
                    .font(.headline)
                Spacer()
                Label("Muted · No Audio", systemImage: "speaker.slash.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.fill.secondary, in: .capsule)
            }

            let ratio: CGFloat = storyboard.aspectRatio == .vertical9x16 ? 9.0 / 16.0 : 1.0
            let previewHeight: CGFloat = 280
            let previewWidth = previewHeight * ratio

            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.black)

                if storyboard.shots.indices.contains(previewShotIndex) {
                    TrailerPreviewFrame(board: storyboard, index: previewShotIndex)
                        .id(storyboard.shots[previewShotIndex].id)
                        .scaleEffect(1 + 0.03 * min(1, max(0, previewElapsedSeconds / 3 - Double(previewShotIndex))))
                } else {
                    Text("Add 4 shots below to preview")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .frame(width: previewWidth, height: previewHeight)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .frame(maxWidth: .infinity)

            HStack(spacing: 12) {
                Button {
                    togglePreviewPlayback()
                } label: {
                    Label(isPlayingPreview ? "Pause" : "Play 12s Preview", systemImage: isPlayingPreview ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(storyboard.shots.isEmpty)

                Button("Reset") {
                    stopPreview(resetElapsed: true)
                }
                .buttonStyle(.bordered)
                .disabled(previewElapsedSeconds == 0 && !isPlayingPreview)

                Spacer()
                Text(String(format: "%.1fs / 12.0s", min(previewElapsedSeconds, 12.0)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            ProgressView(value: min(previewElapsedSeconds / 12.0, 1.0))
        }
        .padding(14)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14))
    }

    private var aspectAndSpoilerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Format & Spoiler Check")
                .font(.headline)

            Picker("Aspect Ratio", selection: $storyboard.aspectRatio) {
                Text("9:16 Vertical (720×1280)").tag(TrailerAspectRatio.vertical9x16)
                Text("1:1 Square (720×720)").tag(TrailerAspectRatio.square1x1)
            }
            .pickerStyle(.segmented)

            Toggle("Apply Stricter Spoiler Limit", isOn: $useStricterLimit)
            if useStricterLimit {
                HStack {
                    Slider(value: $stricterLimit, in: 0...1, step: 0.01)
                    Text("\(Int((stricterLimit * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                }
            }
            if isFinished {
                Toggle("Finished-Book Edition", isOn: $includeFinishedEdition)
            }
        }
        .padding(14)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14))
    }

    private var storyboardSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("4-Shot Storyboard (\(storyboard.shots.count)/4)")
                    .font(.headline)
                Spacer()
                if storyboard.shots.count < 4, !availableStills.isEmpty {
                    Button("Fill Remaining Slots", systemImage: "plus.rectangle.on.rectangle") {
                        fillMissingShots()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if storyboard.shots.isEmpty {
                Text("No shots selected yet. Tap Fill Remaining Slots to populate from cleared stills or title cards.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(storyboard.shots.enumerated()), id: \.element.id) { index, shot in
                shotCard(shot, index: index)
            }
        }
    }

    private func shotCard(_ shot: TrailerShot, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Group {
                    if let url = shot.imageURL {
                        WorldAssetThumbnail(url: url)
                    } else {
                        Rectangle().fill(.fill.secondary)
                    }
                }
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Shot \(index + 1) · \(shot.title)")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        Text("≤ \(Int((shot.spoilerThreshold * 100).rounded()))%")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(shot.spoilerThreshold > activeSpoilerLimit + 1e-9 ? .red : .secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.fill.secondary, in: .capsule)
                    }

                    TextField("Shot caption (1–\(TrailerStoryboard.maxCaptionLength) chars)", text: Binding(
                        get: { storyboard.shots.first(where: { $0.id == shot.id })?.caption ?? "" },
                        set: { newValue in
                            guard let index = storyboard.shots.firstIndex(where: { $0.id == shot.id }) else { return }
                            var updated = storyboard.shots[index]
                            updated.caption = newValue
                            storyboard = storyboard.replaceShot(at: index, with: updated)
                        }
                    ))
                    .textFieldStyle(.roundedBorder)

                    Text("\(shot.caption.trimmingCharacters(in: .whitespacesAndNewlines).count)/\(TrailerStoryboard.maxCaptionLength) characters · 3.0s")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button("Move Up", systemImage: "arrow.up") {
                    storyboard = storyboard.moveShot(fromIndex: index, toIndex: index - 1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(index == 0)

                Button("Move Down", systemImage: "arrow.down") {
                    storyboard = storyboard.moveShot(fromIndex: index, toIndex: index + 1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(index >= storyboard.shots.count - 1)

                Button("Replace Still", systemImage: "photo.on.rectangle") {
                    replacingShotIndex = index
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Remove", role: .destructive) {
                    storyboard = storyboard.removeShot(at: index)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    private var validationAndExportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pre-Export Spoiler Check & H.264 Export")
                .font(.headline)

            HStack(spacing: 12) {
                Button("Run Pre-Export Spoiler Check", systemImage: "checkmark.shield") {
                    validationResult = storyboard.validateForExport(maxSpoilerProgress: activeSpoilerLimit)
                }
                .buttonStyle(.bordered)

                if isExporting {
                    Button("Cancel Export", role: .destructive) {
                        cancelExport()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("Export 12s H.264 MP4", systemImage: "film.stack") {
                        startExport()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            if let validationResult {
                if validationResult.isValid {
                    Label("Cleared for export: 4 shots, 12.0s, silent video, zero spoiler violations.", systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(TrailerValidationFormatter.describe(validationResult.issues), id: \.self) { line in
                            Label(line, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }

            if isExporting {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: exportProgress)
                    Text("Encoding H.264 trailer… \(Int((exportProgress * 100).rounded()))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let exportError {
                Text(exportError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let exportedVideoURL {
                VStack(alignment: .leading, spacing: 8) {
                    Label("12-second H.264 trailer ready", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.green)
                    Text(exportedVideoURL.lastPathComponent)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    ShareLink(item: exportedVideoURL) {
                        Label("Share Trailer MP4", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(12)
                .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(14)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14))
    }

    private func stillPickerSheet(forShotIndex index: Int) -> some View {
        NavigationStack {
            List(availableStills) { option in
                Button {
                    let replacement = TrailerShot(
                        order: index,
                        assetId: option.id,
                        title: option.title,
                        caption: String(option.defaultCaption.prefix(TrailerStoryboard.maxCaptionLength)),
                        imageURL: option.imageURL,
                        spoilerThreshold: option.spoilerThreshold,
                        durationSeconds: 3.0
                    )
                    if storyboard.shots.indices.contains(index) {
                        storyboard = storyboard.replaceShot(at: index, with: replacement)
                    }
                    replacingShotIndex = nil
                } label: {
                    HStack(spacing: 12) {
                        WorldAssetThumbnail(url: option.imageURL)
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.title)
                                .font(.subheadline.weight(.semibold))
                            Text("\(option.sourceLabel) · ≤ \(Int((option.spoilerThreshold * 100).rounded()))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Pick Still for Shot \(index + 1)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { replacingShotIndex = nil }
                }
            }
        }
        .frame(minWidth: 460, minHeight: 420)
    }

    // MARK: - Actions & Data Loading

    private func loadCatalog() async {
        do {
            let meta = try await library.metadata(of: bookId)
            let snap = try await library.worldCollectionSnapshot(
                bookId: bookId, stricterLimit: spoilerCeiling, includeFinishedEdition: true
            )
            let resolvedTitle = explicitTitle ?? meta?.title ?? snap.bookTitle
            bookTitle = resolvedTitle
            readingProgress = snap.readingProgress
            isFinished = snap.isFinished
            stricterLimit = snap.isFinished ? 1.0 : snap.readingProgress

            var options: [TrailerStillOption] = []
            for asset in snap.assets where asset.clearedForExport && !asset.isArchived {
                let url = library.worldAssetURL(for: asset)
                if FileManager.default.fileExists(atPath: url.path) {
                    options.append(TrailerStillOption(
                        id: asset.id,
                        title: asset.title,
                        imageURL: url,
                        spoilerThreshold: asset.spoilerThreshold,
                        defaultCaption: asset.caption ?? asset.title,
                        sourceLabel: asset.kind.rawValue.capitalized
                    ))
                }
            }

            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: stillsDir, withIntermediateDirectories: true)

            let cover = await library.coverData(of: bookId)
            try Task.checkCancellation()
            if let coverData = cover, !coverData.isEmpty {
                let coverURL = stillsDir.appending(path: "cover.jpg")
                try coverData.write(to: coverURL, options: .atomic)
                options.append(TrailerStillOption(
                    id: "book-cover",
                    title: "\(resolvedTitle) Cover",
                    imageURL: coverURL,
                    spoilerThreshold: 0.0,
                    defaultCaption: resolvedTitle,
                    sourceLabel: "Book Cover"
                ))
            }

            let authorLine = meta?.authors.map(\.name).joined(separator: ", ")
            let defaultCards: [(String, String)] = [
                (resolvedTitle, authorLine?.isEmpty == false ? authorLine! : "A Reading Journey"),
                ("Inside the World", "Characters & Places"),
                ("As Read So Far", "Chapter by Chapter"),
                ("Continue Reading", "In Your Library"),
            ]
            for (idx, pair) in defaultCards.enumerated() {
                let cardURL = stillsDir.appending(path: "title-still-\(idx).png")
                if !FileManager.default.fileExists(atPath: cardURL.path) {
                    _ = try? TrailerVideoExporter.generateTitleStill(
                        title: pair.0,
                        subtitle: pair.1,
                        seed: idx,
                        to: cardURL
                    )
                }
                if FileManager.default.fileExists(atPath: cardURL.path) {
                    options.append(TrailerStillOption(
                        id: "title-still-\(idx)",
                        title: pair.0,
                        imageURL: cardURL,
                        spoilerThreshold: 0.0,
                        defaultCaption: pair.0,
                        sourceLabel: "Title Still"
                    ))
                }
            }

            catalog = options
            if storyboard.shots.isEmpty {
                let initialShots = Array(availableStills.prefix(4)).enumerated().map { idx, opt in
                    TrailerShot(
                        order: idx,
                        assetId: opt.id,
                        title: opt.title,
                        caption: String(opt.defaultCaption.prefix(TrailerStoryboard.maxCaptionLength)),
                        imageURL: opt.imageURL,
                        spoilerThreshold: opt.spoilerThreshold,
                        durationSeconds: 3.0
                    )
                }
                storyboard = TrailerStoryboard(
                    bookId: bookId,
                    bookTitle: resolvedTitle,
                    aspectRatio: storyboard.aspectRatio,
                    shots: initialShots
                )
            }
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func fillMissingShots() {
        var current = storyboard.shots
        let needed = max(0, 4 - current.count)
        guard needed > 0 else { return }
        let unused = availableStills.filter { opt in !current.contains(where: { $0.assetId == opt.id }) }
        let pool = unused.isEmpty ? availableStills : unused
        for idx in 0..<needed {
            guard !pool.isEmpty else { break }
            let opt = pool[idx % pool.count]
            current.append(TrailerShot(
                order: current.count,
                assetId: opt.id,
                title: opt.title,
                caption: String(opt.defaultCaption.prefix(TrailerStoryboard.maxCaptionLength)),
                imageURL: opt.imageURL,
                spoilerThreshold: opt.spoilerThreshold,
                durationSeconds: 3.0
            ))
        }
        storyboard = TrailerStoryboard(
            bookId: bookId,
            bookTitle: bookTitle,
            aspectRatio: storyboard.aspectRatio,
            shots: current
        )
    }

    private func togglePreviewPlayback() {
        if isPlayingPreview {
            stopPreview(resetElapsed: false)
            return
        }
        if previewElapsedSeconds >= 12.0 {
            previewElapsedSeconds = 0.0
        }
        isPlayingPreview = true
        previewTask = Task {
            let tick = 0.1
            while !Task.isCancelled && isPlayingPreview {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, isPlayingPreview else { break }
                previewElapsedSeconds += tick
                if previewElapsedSeconds >= 12.0 {
                    previewElapsedSeconds = 12.0
                    isPlayingPreview = false
                    break
                }
            }
        }
    }

    private func stopPreview(resetElapsed: Bool) {
        isPlayingPreview = false
        previewTask?.cancel()
        previewTask = nil
        if resetElapsed {
            previewElapsedSeconds = 0.0
        }
    }

    private func invalidateExport() {
        cancelExport()
        validationResult = nil
        exportError = nil
        if let url = exportedVideoURL { try? FileManager.default.removeItem(at: url) }
        exportedVideoURL = nil
    }

    private func startExport() {
        invalidateExport()
        let revision = exportRevision
        let check = storyboard.validateForExport(maxSpoilerProgress: activeSpoilerLimit)
        validationResult = check
        guard check.isValid else { return }

        isExporting = true
        exportProgress = 0.0
        let board = storyboard
        let limit = activeSpoilerLimit
        let exporter = TrailerVideoExporter()

        exportTask = Task {
            do {
                let url = try await exporter.export(
                    storyboard: board,
                    maxSpoilerProgress: limit
                ) { pct in
                    Task { @MainActor in
                        guard revision == exportRevision else { return }
                        exportProgress = pct
                    }
                }
                guard !Task.isCancelled, revision == exportRevision else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                exportedVideoURL = url
                isExporting = false
            } catch is CancellationError {
                guard revision == exportRevision else { return }
                isExporting = false
            } catch {
                guard revision == exportRevision else { return }
                exportError = error.localizedDescription
                isExporting = false
            }
        }
    }

    private func cancelExport() {
        exportRevision &+= 1
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
        exportProgress = 0.0
    }
}
