// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import ZIPFoundation

public enum EPUBError: Error, Equatable, Sendable {
    case corruptZip
    case unsafePath(String)
    case missingResource(String)
    case resourceTooLarge(String)
    case malformedXML(String)
    case missingOPF
    case missingSpine
}

/// Per-book index stored in `bookManifest` so the reader never re-parses the OPF.
public struct BookManifest: Sendable, Codable, Hashable {
    public struct SpineItem: Sendable, Codable, Hashable {
        public var href: String      // zip path, decoded, relative to the zip root
        public var mediaType: String
        public var length: Int64     // uncompressed bytes (from the zip directory)
    }
    public struct TOCEntry: Sendable, Codable, Hashable {
        public var title: String
        public var href: String      // zip path, may carry a `#fragment`
        public var children: [TOCEntry]
    }
    public var spine: [SpineItem]
    public var toc: [TOCEntry]
    public var coverHref: String?
}

/// The book's zip alone: every entry path checked once, size-capped reads, no OPF/TOC parsing. The reader opens
/// this (its manifest comes from the DB); import opens `EPUB`, which wraps one.
/// Not Sendable (wraps a ZIPFoundation `Archive` file handle): open one per task.
public final class EPUBArchive {
    private let archive: Archive
    /// Path → entry, built once: `Archive`'s own subscript rescans the central directory on every lookup, which is
    /// quadratic for a book with a thousand chapters (import) and a full scan per resource (reading).
    private let entries: [String: Entry]

    static let maxResourceBytes = 64 << 20  // any single resource the reader asks for
    static let readChunk = 256 << 10

    public init(url: URL) throws {
        do { archive = try Archive(url: url, accessMode: .read) } catch { throw EPUBError.corruptZip }
        var entries: [String: Entry] = [:]
        for entry in archive {
            if EPUB.isUnsafe(entry.path) { throw EPUBError.unsafePath(entry.path) }
            if entries[entry.path] == nil { entries[entry.path] = entry } // first wins, like Archive's subscript
        }
        self.entries = entries
    }

    /// Reads one resource by zip path (as stored in the manifest; a `#fragment` is ignored).
    public func data(forHref href: String) throws -> Data {
        let path = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? href
        return try read(path, cap: Self.maxResourceBytes)
    }

    /// Every entry path (already checked safe).
    var paths: [String] { Array(entries.keys) }

    func uncompressedSize(_ path: String) -> Int64? { entries[path].map { Int64($0.uncompressedSize) } }

    func read(_ path: String, cap: Int) throws -> Data {
        guard let entry = entries[path] else { throw EPUBError.missingResource(path) }
        var data = Data()
        // The directory's sizes are attacker-controlled: reserve at most 16 MB up front.
        data.reserveCapacity(min(Int(clamping: entry.uncompressedSize), cap, 16 << 20))
        do {
            // CRC32 is checked in the same pass over the chunks (ZIPFoundation's 16 KB default made it ~16x more calls).
            _ = try archive.extract(entry, bufferSize: Self.readChunk, skipCRC32: false) { chunk in
                try Task.checkCancellation() // no-op outside a task; stops a read WebKit no longer wants
                guard data.count + chunk.count <= cap else { throw EPUBError.resourceTooLarge(path) }
                data.append(chunk)
            }
        } catch let e as EPUBError { throw e } catch let e as CancellationError { throw e } catch { throw EPUBError.corruptZip }
        return data
    }
}

/// An EPUB opened straight from its zip and parsed (container, OPF, nav/NCX); nothing is extracted to disk.
/// Not Sendable (wraps an `EPUBArchive`): open one per task.
public final class EPUB {
    public let metadata: BookMetadata
    public let manifest: BookManifest
    private let zip: EPUBArchive

    static let maxXMLBytes = 8 << 20        // OPF / nav / NCX / container

    public init(url: URL) throws {
        let zip = try EPUBArchive(url: url)
        self.zip = zip

        // EPUB font obfuscation also uses encryption.xml. Only reject protected content.
        if zip.uncompressedSize("META-INF/encryption.xml") != nil {
            if zip.uncompressedSize("META-INF/license.lcpl") != nil || zip.uncompressedSize("META-INF/rights.xml") != nil {
                throw ImportError.drm
            }
            let encryption = try XMLNode.parse(zip.read("META-INF/encryption.xml", cap: Self.maxXMLBytes))
            if encryption.all("EncryptionMethod").contains(where: { $0["Algorithm"]?.lowercased().contains("xmlenc#aes") == true }) {
                throw ImportError.drm
            }
        }
        let container = try XMLNode.parse(zip.read("META-INF/container.xml", cap: Self.maxXMLBytes))
        guard let opfRef = container.first("rootfile")?["full-path"] else { throw EPUBError.missingOPF }
        let opfPath = try Self.resolve(opfRef, base: "")
        let opf = try XMLNode.parse(zip.read(opfPath, cap: Self.maxXMLBytes))
        let opfDir = Self.directory(of: opfPath)

        // Manifest: id → (path, media type, properties)
        var items: [String: (path: String, type: String, props: [Substring])] = [:]
        for item in opf.child("manifest")?.children ?? [] where item.name == "item" {
            guard let id = item["id"], let href = item["href"] else { continue }
            items[id] = (try Self.resolve(href, base: opfDir), item["media-type"] ?? "",
                         (item["properties"] ?? "").split(separator: " "))
        }

        guard let spineNode = opf.child("spine") else { throw EPUBError.missingSpine }
        let spine: [BookManifest.SpineItem] = spineNode.children.compactMap { ref in
            guard ref.name == "itemref", let item = ref["idref"].flatMap({ items[$0] }) else { return nil }
            return .init(href: item.path, mediaType: item.type, length: zip.uncompressedSize(item.path) ?? 0)
        }
        guard !spine.isEmpty else { throw EPUBError.missingSpine }

        let meta = opf.child("metadata") ?? XMLNode(name: "metadata", attributes: [:])
        metadata = Self.parseMetadata(meta)

        // Cover: EPUB3 property → EPUB2 <meta name="cover"> → filename heuristic.
        let images = items.filter { $0.value.type.hasPrefix("image/") }
        var cover = items.values.first { $0.props.contains("cover-image") }?.path
        if cover == nil, let ref = meta.children.first(where: { $0.name == "meta" && $0["name"] == "cover" })?["content"] {
            cover = items[ref]?.path ?? images.values.first { $0.path.hasSuffix(ref) }?.path
        }
        if cover == nil {
            cover = images.sorted { $0.key < $1.key }
                .first { $0.key.lowercased().contains("cover") || $0.value.path.lowercased().contains("cover") }?.value.path
        }

        // TOC: EPUB3 nav, else EPUB2 NCX (spine@toc, else any NCX item).
        var toc: [BookManifest.TOCEntry] = []
        if let nav = items.values.first(where: { $0.props.contains("nav") }) {
            let doc = try XMLNode.parse(zip.read(nav.path, cap: Self.maxXMLBytes))
            let tocNav = doc.all("nav").first { $0["type"]?.split(separator: " ").contains("toc") == true } ?? doc.first("nav")
            if let ol = tocNav?.child("ol") { toc = Self.parseNavList(ol, base: Self.directory(of: nav.path)) }
        }
        if toc.isEmpty, let ncx = spineNode["toc"].flatMap({ items[$0] })
            ?? items.values.first(where: { $0.type == "application/x-dtbncx+xml" }) {
            let doc = try XMLNode.parse(zip.read(ncx.path, cap: Self.maxXMLBytes))
            if let navMap = doc.first("navMap") { toc = Self.parseNavPoints(navMap, base: Self.directory(of: ncx.path)) }
        }

        manifest = BookManifest(spine: spine, toc: toc, coverHref: cover)
    }

    /// Reads one resource by zip path (as stored in the manifest; a `#fragment` is ignored).
    public func data(forHref href: String) throws -> Data { try zip.data(forHref: href) }

    public func coverData() throws -> Data? {
        try manifest.coverHref.map { try data(forHref: $0) }
    }

    // MARK: - Metadata

    static func parseMetadata(_ meta: XMLNode) -> BookMetadata {
        let els = meta.children
        func dc(_ name: String) -> [XMLNode] { els.filter { $0.name == name } }
        func firstText(_ name: String) -> String? { dc(name).lazy.map(\.trimmedText).first { !$0.isEmpty } }
        // EPUB3 refinements: <meta refines="#id" property="file-as">…</meta>
        func refinement(_ id: String?, _ property: String) -> String? {
            guard let id else { return nil }
            return els.first { $0.name == "meta" && $0["refines"] == "#\(id)" && $0["property"] == property }?.trimmedText
        }

        let authors: [Person] = dc("creator").compactMap { c in
            let name = c.trimmedText
            let role = c["role"] ?? refinement(c["id"], "role")
            guard !name.isEmpty, role == nil || role == "aut" else { return nil }
            return Person(name: name, sortName: c["file-as"] ?? refinement(c["id"], "file-as"))
        }

        var isbn: String?
        for id in dc("identifier") {
            let raw = id.trimmedText
            let digits = raw.uppercased().filter { $0.isNumber || $0 == "X" }
            let flagged = id["scheme"]?.lowercased() == "isbn" || raw.lowercased().contains("isbn")
            if (digits.count == 13 && (digits.hasPrefix("978") || digits.hasPrefix("979"))) || (flagged && digits.count == 10) {
                isbn = digits
                break
            }
        }

        // Series: calibre meta, else EPUB3 belongs-to-collection (+ group-position).
        let calibre = { (name: String) in els.first { $0.name == "meta" && $0["name"] == name }?["content"] }
        var series = calibre("calibre:series")
        var seriesIndex = calibre("calibre:series_index").flatMap(Double.init)
        if series == nil, let coll = els.first(where: { $0.name == "meta" && $0["property"] == "belongs-to-collection" }) {
            series = coll.trimmedText
            seriesIndex = refinement(coll["id"], "group-position").flatMap(Double.init)
        }

        return BookMetadata(
            title: firstText("title") ?? "Untitled",
            authors: authors,
            language: firstText("language"),
            publisher: firstText("publisher"),
            publishedDate: firstText("date"),
            description: firstText("description"),
            isbn: isbn,
            tags: dc("subject").map(\.trimmedText).filter { !$0.isEmpty },
            series: series?.isEmpty == false ? series : nil,
            seriesIndex: seriesIndex
        )
    }

    // MARK: - TOC

    static func parseNavList(_ ol: XMLNode, base: String) -> [BookManifest.TOCEntry] {
        ol.children.filter { $0.name == "li" }.compactMap { li in
            guard let label = li.child("a") ?? li.child("span") else { return nil }
            let href = label["href"].flatMap { try? resolve($0, base: base, keepFragment: true) } ?? ""
            let children = li.child("ol").map { parseNavList($0, base: base) } ?? []
            return .init(title: label.allText, href: href, children: children)
        }
    }

    static func parseNavPoints(_ node: XMLNode, base: String) -> [BookManifest.TOCEntry] {
        node.children.filter { $0.name == "navPoint" }.map { p in
            .init(title: p.child("navLabel")?.allText ?? "",
                  href: p.child("content")?["src"].flatMap { try? resolve($0, base: base, keepFragment: true) } ?? "",
                  children: parseNavPoints(p, base: base))
        }
    }

    // MARK: - Paths & zip access

    static func isUnsafe(_ path: String) -> Bool {
        path.hasPrefix("/") || path.hasPrefix("\\") || path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains("..")
    }

    static func directory(of path: String) -> String {
        guard let i = path.lastIndex(of: "/") else { return "" }
        return String(path[...i])
    }

    /// Resolves an href against a zip directory, percent-decoding and normalizing `.`/`..`.
    /// Escaping the zip root throws.
    static func resolve(_ href: String, base: String, keepFragment: Bool = false) throws -> String {
        let pieces = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let raw = String(pieces.first ?? "")
        let decoded = raw.removingPercentEncoding ?? raw
        var out: [Substring] = []
        for comp in (decoded.hasPrefix("/") ? decoded : base + decoded).split(separator: "/") {
            switch comp {
            case ".": continue
            case "..": if out.popLast() == nil { throw EPUBError.unsafePath(href) }
            default: out.append(comp)
            }
        }
        var path = out.joined(separator: "/")
        if keepFragment, pieces.count == 2 { path += "#" + pieces[1] }
        return path
    }
}
