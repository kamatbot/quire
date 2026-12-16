// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CryptoKit
import Foundation
import GRDB
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import ZIPFoundation

public enum ImportResult: Sendable, Equatable {
    case imported(bookId: String)
    case duplicate(bookId: String)
    case failed(reason: String)
}

public enum ImportError: Error, Sendable {
    case unsupportedFormat
    case unreadablePDF
    case drm
}

extension ImportError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .drm: "This book is DRM-protected and can’t be imported."
        case .unsupportedFormat: "Unsupported format. Choose a DRM-free EPUB, PDF, MOBI, AZW3 or CBZ."
        case .unreadablePDF: "This PDF could not be read. Try a fresh copy."
        }
    }
}

/// CPU-side result of one file, ready to be written.
private struct Prepared: Sendable {
    var index: Int
    var sha: String
    var size: Int64
    var format: BookFormat
    var metadata: BookMetadata
    var manifest: BookManifest?
    var coverSHA: String?
    var hint: ImportHint?
    var alreadyInLibrary = false
}

/// Calibre's metadata for one file. Replaces the parsed values of a book that is new to the library, so the
/// book is written (and search-indexed) once instead of inserted and rewritten.
struct ImportHint: Sendable {
    var title = ""
    var authors: [Person] = []
    var series: String?
    var seriesIndex: Double?
    var tags: [String] = []
    var description: String?
    var publisher: String?
    var isbn: String?
    var publishedDate: String?
    var coverURL: URL?

    func apply(to m: inout BookMetadata) {
        if !title.isEmpty { m.title = title }
        if !authors.isEmpty { m.authors = authors }
        if let series {
            m.series = series
            m.seriesIndex = seriesIndex
        }
        if !tags.isEmpty { m.tags = tags }
        if let description { m.description = description }
        if let publisher { m.publisher = publisher }
        if let isbn { m.isbn = isbn }
        if let publishedDate { m.publishedDate = publishedDate }
    }
}

extension Library {
    /// Imports files, returning one result per URL in input order.
    /// Hashing/parsing/thumbnailing run in parallel (bounded by core count); rows are written in batched transactions.
    /// `onProgress(i)` fires once file `i` has been read (its security-scoped access is already released), so the caller
    /// may delete a temporary copy then. Call it from a `.utility` task: the workers run at `.utility` regardless.
    public func importFiles(_ urls: [URL], onProgress: (@Sendable (Int) async -> Void)? = nil) async -> [ImportResult] {
        await importFiles(urls, hint: nil, onProgress: onProgress)
    }

    func importFiles(_ urls: [URL], hint: (@Sendable (Int) -> ImportHint?)?, onProgress: ((Int) async -> Void)? = nil) async -> [ImportResult] {
        var results = [ImportResult](repeating: .failed(reason: "not processed"), count: urls.count)
        let width = ProcessInfo.processInfo.activeProcessorCount
        let batchSize = 100
        var pending: [Prepared] = []

        var knownSHAs: [Int: String] = [:]
        await withTaskGroup(of: (Int, Result<Prepared, Error>).self) { group in
            var next = 0
            func enqueue() {
                guard next < urls.count else { return }
                let i = next, url = urls[i]
                next += 1
                group.addTask(priority: .utility) {
                    (i, Result { try autoreleasepool { try self.prepare(url, index: i, hint: hint) } })
                }
            }
            for _ in 0..<width { enqueue() }

            for await (i, result) in group {
                enqueue()
                switch result {
                case .failure(let error):
                    let reason: String
                    switch error {
                    case let e as ImportError: reason = e.description
                    case is EPUBError: reason = "This EPUB could not be read. Try a fresh, DRM-free copy."
                    case CocoaError.fileWriteOutOfSpace: reason = "Free up storage and try again."
                    default: reason = error.localizedDescription
                    }
                    results[i] = .failed(reason: reason)
                case .success(let p) where p.alreadyInLibrary: knownSHAs[i] = p.sha
                case .success(let p): pending.append(p)
                }
                await onProgress?(i)
                if pending.count >= batchSize {
                    await write(pending, into: &results)
                    pending.removeAll()
                }
            }
        }
        await write(pending, into: &results)

        // Duplicates of pre-existing books: look up their ids.
        if !knownSHAs.isEmpty {
            let ids = (try? await pool.read { [knownSHAs] db in
                try knownSHAs.compactMapValues { try String.fetchOne(db, sql: "SELECT id FROM book WHERE fileSHA = ? AND deleted = 0", arguments: [$0]) }
            }) ?? [:]
            for i in knownSHAs.keys { results[i] = ids[i].map { ImportResult.duplicate(bookId: $0) } ?? .failed(reason: "deleted during import") }
        }
        return results
    }

    /// One transaction for the whole batch → one WAL commit instead of one per book.
    // ponytail: a DB error fails the whole batch (≤100 files); retry row-by-row if that is ever seen in practice.
    private func write(_ batch: [Prepared], into results: inout [ImportResult]) async {
        guard !batch.isEmpty else { return }
        do {
            let outcomes = try await pool.write { db in
                var seriesNames = SeriesParser.canonicalNames(try Self.seriesCounts(db))
                return try batch.map { p -> (Int, ImportResult) in
                    if let id = try String.fetchOne(db, sql: "SELECT id FROM book WHERE fileSHA = ? AND deleted = 0", arguments: [p.sha]) {
                        return (p.index, .duplicate(bookId: id))
                    }
                    var m = Self.withSeries(p.metadata, names: &seriesNames)
                    if let hint = p.hint {
                        hint.apply(to: &m)
                        for a in hint.authors { // the book insert keeps an existing author's sort name; calibre's wins
                            try db.execute(sql: "INSERT INTO author (name, sortName) VALUES (?, ?) ON CONFLICT(name) DO UPDATE SET sortName = excluded.sortName",
                                           arguments: [a.name, a.sortName])
                        }
                    }
                    let id = try Self.insertBook(db, metadata: m, format: p.format, fileSHA: p.sha, fileSize: p.size,
                                                 coverSHA: p.coverSHA, manifest: p.manifest, hlc: clock.now())
                    return (p.index, .imported(bookId: id))
                }
            }
            for (i, r) in outcomes { results[i] = r }
        } catch {
            for p in batch { results[p.index] = .failed(reason: "database: \(error)") }
        }
    }

    /// Hash → sniff → copy → parse → thumbnails. Files whose hash is already in the library stop after hashing.
    private func prepare(_ url: URL, index: Int, hint: (@Sendable (Int) -> ImportHint?)?) throws -> Prepared {
        let scoped = url.startAccessingSecurityScopedResource() // false (no-op) for plain file URLs
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let (sha, size) = try Self.sha256(of: url)
        // Point lookup on the unique fileSHA index: cost is independent of library size (was a full-library scan per call).
        let knownFormat = try pool.read { db in
            try String.fetchOne(db, sql: "SELECT format FROM book WHERE fileSHA = ? AND deleted = 0", arguments: [sha])
        }
        if let knownFormat {
            // A book synced from another device has its row but no file or manifest here: these are its bytes, so keep
            // them and build the manifest the reader needs.
            if let format = BookFormat(rawValue: knownFormat) {
                let dest = bookFileURL(sha: sha, format: format)
                if !Self.hasCopy(at: dest, size: size) {
                    try Self.storeImport(url, at: dest, size: size)
                    NotificationCenter.default.post(name: Self.copiesChanged, object: self)
                }
                let missingManifest = try pool.read { db in
                    try Bool.fetchOne(db, sql: """
                        SELECT EXISTS (SELECT 1 FROM book b LEFT JOIN bookManifest m ON m.bookId = b.id
                                       WHERE b.fileSHA = ? AND b.deleted = 0 AND m.bookId IS NULL)
                        """, arguments: [sha]) ?? false
                }
                if missingManifest { try writeManifest(sha: sha, format: format) }
            }
            return Prepared(index: index, sha: sha, size: size, format: .epub, metadata: BookMetadata(title: ""), alreadyInLibrary: true)
        }
        var format = try Self.sniff(url)
        // MOBI vs AZW3 needs a parse (KF8 flag); done on the original so the stored extension is right.
        var mobi: MOBIBook?
        if format == .mobi {
            do { mobi = try MOBIBook(url: url) } catch MOBIError.drm { throw ImportError.drm }
            format = mobi?.hasKF8 == true ? .azw3 : .mobi
        }

        let dest = bookFileURL(sha: sha, format: format)
        var metadata: BookMetadata
        var manifest: BookManifest?
        var coverBytes: Data?
        var coverImage: CGImage?
        let hint = hint?(index)
        switch format {
        case .epub:
            let epub = try EPUB(url: url)
            metadata = epub.metadata
            manifest = epub.manifest
            coverBytes = try? epub.coverData()
        case .mobi, .azw3:
            let book = try mobi ?? MOBIBook(url: url)
            metadata = book.metadata
            manifest = book.manifest
            coverBytes = book.coverData()
        case .cbz:
            let cbz = try CBZ(url: url)
            metadata = cbz.metadata
            manifest = cbz.manifest
            coverBytes = try? cbz.coverData()
        case .pdf:
            guard let doc = PDFDocument(url: url) else { throw ImportError.unreadablePDF }
            guard !doc.isLocked else { throw ImportError.drm }
            let attrs = doc.documentAttributes ?? [:]
            let title = (attrs[PDFDocumentAttribute.titleAttribute] as? String).flatMap { $0.isEmpty ? nil : $0 }
            metadata = BookMetadata(title: title ?? url.deletingPathExtension().lastPathComponent)
            if let author = attrs[PDFDocumentAttribute.authorAttribute] as? String, !author.isEmpty {
                metadata.authors = [Person(name: author)]
            }
            coverImage = doc.page(at: 0).flatMap(Self.renderPage)
        }
        // Protected and unreadable books never enter the library's file store.
        try Self.storeImport(url, at: dest, size: size)
        // A PDF's cover is identified by the book's own hash (there are no original cover bytes to hash).
        var coverSHA = coverBytes.flatMap { try? writeThumbnails($0) } ?? coverImage.flatMap { try? writeThumbnails($0, sha: sha) }
        if coverSHA == nil, let cover = hint?.coverURL, let data = Self.boundedCoverData(cover) { // calibre's cover.jpg
            coverSHA = try? writeThumbnails(data)
        }
        return Prepared(index: index, sha: sha, size: size, format: format, metadata: metadata,
                        manifest: manifest, coverSHA: coverSHA, hint: hint)
    }

    /// Stage first so interrupted imports cannot leave a partial book at its final path.
    private static func storeImport(_ source: URL, at dest: URL, size: Int64) throws {
        guard !hasCopy(at: dest, size: size) else { return }
        let fm = FileManager.default
        let folder = dest.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let tmp = folder.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        try fm.copyItem(at: source, to: tmp)
        guard hasCopy(at: tmp, size: size) else { throw CocoaError(.fileReadCorruptFile) }
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: tmp)
        } else {
            do { try fm.moveItem(at: tmp, to: dest) }
            catch where hasCopy(at: dest, size: size) {} // concurrent identical import
        }
    }

    // MARK: - Helpers

    static func sha256(of url: URL) throws -> (hex: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        // A pool per chunk keeps NSFileHandle's autoreleased 1 MB buffers from piling up on a big file.
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            size += Int64(chunk.count)
            return true
        }) {}
        return (hasher.finalize().hex, size)
    }

    /// Format by content, not extension.
    static func sniff(_ url: URL) throws -> BookFormat {
        let handle = try FileHandle(forReadingFrom: url)
        let head = try handle.read(upToCount: 1024) ?? Data()
        try handle.close()
        if head.starts(with: Array("%PDF".utf8)) { return .pdf }
        // ponytail: PDFs with junk before %PDF (allowed within 1 KB by spec) are rejected; search the first KB if seen.
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            // EPUB OCF: first entry is `mimetype` stored uncompressed. Fall back to META-INF/container.xml in the EPUB parser.
            let mime = "mimetypeapplication/epub+zip"
            if String(decoding: head.prefix(30 + mime.count).dropFirst(30), as: UTF8.self) == mime { return .epub }
            if (try? Archive(url: url, accessMode: .read, pathEncoding: nil))?["META-INF/container.xml"] != nil { return .epub }
            if CBZ.hasPages(url) { return .cbz }
        }
        if MOBIBook.isMOBI(head) { return .mobi } // provisional: `prepare` decides mobi vs azw3
        throw ImportError.unsupportedFormat
    }

    /// Renders a PDF page to an image ~1200 px tall; this becomes the "original" cover.
    static func renderPage(_ page: PDFPage) -> CGImage? {
        let box = page.bounds(for: .mediaBox)
        guard box.height > 0, box.width > 0 else { return nil }
        let scale = 1200 / box.height
        let w = Int(box.width * scale), h = 1200
        guard w > 0, w < 10_000,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }

    /// A cover file's bytes, or nil when it is empty or over the size cap.
    static func boundedCoverData(_ url: URL) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize, size > 0, size <= MetadataLookup.maxCoverBytes,
              let data = try? Data(contentsOf: url), data.count <= MetadataLookup.maxCoverBytes else { return nil }
        return data
    }

    /// Writes grid (≈400 px tall) and detail (≈1200 px tall) JPEG thumbnails, decoding with ImageIO downsampling only.
    /// Returns the SHA-256 of the original bytes (the cover's identity), or `sha` when given (sync: a synced
    /// -detail thumbnail stored under the book's `coverSHA`; an existing size is never rewritten).
    // ponytail: JPEG q0.8 is several times bigger on disk than HEIC (≈16 KB grid, ≈65 KB detail) but encodes ~100x faster and
    // scales with cores (HEIC serialized on the media engine); go back to HEIC or derive detail on demand if disk use matters more.
    func writeThumbnails(_ imageData: Data, sha: String? = nil) throws -> String {
        let sha = sha ?? SHA256.hash(data: imageData).hex
        guard let source = CGImageSourceCreateWithData(imageData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int, let ph = props[kCGImagePropertyPixelHeight] as? Int,
              pw > 0, ph > 0 else { throw ImportError.unsupportedFormat }
        let oriented = ((props[kCGImagePropertyOrientation] as? Int) ?? 1) >= 5 // 90° rotations swap axes
        let (w, h) = oriented ? (ph, pw) : (pw, ph)
        try writeThumbnails(sha: sha) { height in
            // maxPixelSize bounds the longer side; pick it so the *height* lands on target. Never upscale.
            let maxPixel = min(max(w, h), Int((Double(height) * Double(max(w, h)) / Double(h)).rounded()))
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
        }
        return sha
    }

    /// Same, from an already decoded image (PDF pages): no intermediate encode.
    func writeThumbnails(_ image: CGImage, sha: String) throws -> String {
        try writeThumbnails(sha: sha) { height in
            guard image.height > height else { return image }
            let w = max(1, Int((Double(image.width) * Double(height) / Double(image.height)).rounded()))
            guard let ctx = CGContext(data: nil, width: w, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: height))
            return ctx.makeImage()
        }
        return sha
    }

    private func writeThumbnails(sha: String, thumbnail: (_ height: Int) -> CGImage?) throws {
        for (size, height) in [(CoverSize.grid, 400), (.detail, 1200)] {
            let url = existingCoverURL(sha: sha, size: size) // an existing size (JPEG or legacy HEIC) is never rewritten
            if FileManager.default.fileExists(atPath: url.path) { continue }
            guard let thumb = thumbnail(height) else { throw ImportError.unsupportedFormat }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw ImportError.unsupportedFormat
            }
            // JPEG has no alpha: flatten transparent covers onto white rather than black.
            CGImageDestinationAddImage(dest, thumb, [kCGImageDestinationLossyCompressionQuality: 0.8,
                                                     kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1)] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw ImportError.unsupportedFormat }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (out as Data).write(to: url, options: .atomic)
        }
    }
}

extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
