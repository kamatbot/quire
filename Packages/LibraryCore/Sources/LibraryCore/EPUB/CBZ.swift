// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

/// A comic zip: one spine item per image page (synthetic `pages/NNNN.html` wrapping the image), cover = first page.
/// Not Sendable (wraps an `EPUBArchive`): open one per task.
public final class CBZ {
    public let metadata: BookMetadata
    public let manifest: BookManifest
    private let zip: EPUBArchive
    private let images: [String]

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic"]

    public init(url: URL) throws {
        let zip = try EPUBArchive(url: url)
        let pages = zip.paths.filter(Self.isPage).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !pages.isEmpty else { throw EPUBError.missingSpine }
        self.zip = zip
        images = pages
        manifest = BookManifest(
            spine: pages.indices.map { .init(href: Self.pageHref($0), mediaType: "text/html", length: zip.uncompressedSize(pages[$0]) ?? 0) },
            toc: [], coverHref: pages[0])
        var meta = BookMetadata(title: url.deletingPathExtension().lastPathComponent)
        if zip.paths.contains("ComicInfo.xml"), let xml = try? XMLNode.parse(zip.read("ComicInfo.xml", cap: EPUB.maxXMLBytes)) {
            Self.apply(xml, to: &meta)
        }
        metadata = meta
    }

    /// Sniffing: a zip with at least one image page (callers have already ruled out EPUB).
    static func hasPages(_ url: URL) -> Bool { (try? EPUBArchive(url: url))?.paths.contains(where: isPage) == true }

    static func isPage(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard let name = parts.last, !path.hasSuffix("/"), parts.first != "__MACOSX", !parts.contains(where: { $0.hasPrefix(".") }) else { return false }
        return imageExtensions.contains((String(name) as NSString).pathExtension.lowercased())
    }

    static func pageHref(_ i: Int) -> String { String(format: "pages/%04d.html", i + 1) }

    public var pageCount: Int { images.count }

    public func pageImageData(at index: Int) throws -> Data {
        guard images.indices.contains(index) else {
            throw EPUBError.missingResource(Self.pageHref(index))
        }
        return try zip.data(forHref: images[index])
    }

    public func coverData() throws -> Data? { try data(forHref: images[0]) }

    public func data(forHref href: String) throws -> Data {
        if href.hasPrefix("pages/"), href.hasSuffix(".html"), let n = Int(href.dropFirst(6).dropLast(5)), images.indices.contains(n - 1) {
            let name = images[n - 1].split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "" }.joined(separator: "/")
            // `../` resolves the zip path from `pages/` under the quire://book/ origin.
            return Data("""
                <!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">\
                <style>html,body{margin:0;padding:0;width:100%;height:100%}\
                img{display:block;width:100%;height:100%;object-fit:contain}</style></head>\
                <body><img src="../\(name)"></body></html>
                """.utf8)
        }
        guard images.contains(href) else { throw EPUBError.missingResource(href) }
        return try zip.data(forHref: href)
    }

    private static func apply(_ xml: XMLNode, to m: inout BookMetadata) {
        func text(_ name: String) -> String? { xml.child(name).map(\.trimmedText).flatMap { $0.isEmpty ? nil : $0 } }
        if let t = text("Title") { m.title = t }
        m.series = text("Series")
        m.seriesIndex = text("Number").flatMap(Double.init)
        m.authors = (text("Writer") ?? "").split(separator: ",").map { Person(name: $0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.name.isEmpty }
        m.description = text("Summary")
        m.publisher = text("Publisher")
        m.publishedDate = text("Year")
        m.language = text("LanguageISO")
        m.tags = ((text("Genre") ?? "") + "," + (text("Tags") ?? "")).split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
