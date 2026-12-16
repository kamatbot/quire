// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

extension Library {
    /// Copies can arrive without a change to a book row (including PDFs and duplicate imports).
    public static let copiesChanged = Notification.Name("Quire.Library.copiesChanged")

    public func summary(id: String) async throws -> BookSummary? {
        try await pool.read { try Self.summary($0, id: id) }
    }

    /// Inspect only a visible page or an explicitly selected group. Never stat the library during a grid refresh.
    /// Hash verification happens when importing or receiving bytes. Check for a readable, complete file here.
    public func localBookIDs(_ ids: [String]) async throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let files = try await pool.read { db in
            let slots = Array(repeating: "?", count: ids.count).joined(separator: ",")
            return try Row.fetchAll(db, sql: """
                SELECT id, fileSHA, format, fileSize FROM book WHERE deleted = 0 AND id IN (\(slots))
                """, arguments: StatementArguments(ids)).map { row in
                (row[0] as String, row[1] as String, row[2] as String, row[3] as Int64)
            }
        }
        var local = Set<String>()
        for (id, sha, ext, size) in files {
            try Task.checkCancellation()
            if Self.isSHA256(sha), let format = BookFormat(rawValue: ext),
               Self.hasCopy(at: bookFileURL(sha: sha, format: format), size: size) {
                local.insert(id)
            }
        }
        return local
    }

    static func hasCopy(at url: URL, size: Int64) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isReadableKey]),
              values.isRegularFile == true, values.isReadable == true, let bytes = values.fileSize, bytes > 0
        else { return false }
        return size <= 0 || bytes == size
    }

    /// Identify the bundled guide by content, including on another device, never by a user-editable title.
    public func matchesFile(_ url: URL, bookID: String) async throws -> Bool {
        guard let file = try await bookFile(of: bookID) else { return false }
        return try Self.sha256(of: url).hex == file.sha
    }
}

extension Library {
    static func isSHA256(_ s: String?) -> Bool {
        guard let s else { return false }
        return s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isValidDay(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count == 10, b[4] == 45, b[7] == 45 else { return false }
        let digitPositions = [0, 1, 2, 3, 5, 6, 8, 9]
        guard digitPositions.allSatisfy({ (48...57).contains(b[$0]) }) else { return false }
        guard let month = Int(String(decoding: b[5...6], as: UTF8.self)), (1...12).contains(month),
              let day = Int(String(decoding: b[8...9], as: UTF8.self)), (1...31).contains(day) else { return false }
        return true
    }

    func bookFile(of bookId: String) async throws -> (sha: String, format: BookFormat, size: Int64)? {
        let row = try await pool.read { db in
            try Row.fetchOne(db, sql: "SELECT fileSHA, format, fileSize FROM book WHERE id = ? AND deleted = 0", arguments: [bookId])
                .map { ($0["fileSHA"] as String, $0["format"] as String, $0["fileSize"] as Int64) }
        }
        guard let (sha, ext, size) = row, Library.isSHA256(sha), let format = BookFormat(rawValue: ext) else { return nil }
        return (sha, format, size)
    }

    /// Builds the manifest (spine, TOC) the reader needs from the stored file, for every book using it. Synced book
    /// rows arrive without one.
    func writeManifest(sha: String, format: BookFormat) throws {
        let dest = bookFileURL(sha: sha, format: format)
        let manifest: BookManifest
        switch format {
        case .pdf: return
        case .epub: manifest = try EPUB(url: dest).manifest
        case .mobi, .azw3: manifest = try MOBIBook(url: dest).manifest
        case .cbz: manifest = try CBZ(url: dest).manifest
        }
        let json = String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self)
        try pool.write { db in
            let ids = try String.fetchAll(db, sql: "SELECT id FROM book WHERE fileSHA = ? AND deleted = 0", arguments: [sha])
            for id in ids { try db.execute(sql: "INSERT OR REPLACE INTO bookManifest (bookId, json) VALUES (?, ?)", arguments: [id, json]) }
        }
    }

    /// Whether the book's original file is on this Mac.
    public func isDownloaded(_ bookId: String) async throws -> Bool {
        try await localBookIDs([bookId]).contains(bookId)
    }
}
