// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import ZIPFoundation

enum Fixtures {
    static func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "LibraryCoreTests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes a zip; `mimetype` (if present) goes first and stored, like a real EPUB.
    /// Same entries → same bytes: a fixed entry date, or two zips made across the format's 2-second clock tick hash
    /// differently (that made "same file on two devices" tests flaky).
    static func zip(_ entries: [(String, Data)], to url: URL) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count),
                                 modificationDate: Date(timeIntervalSince1970: 1_600_000_000),
                                 compressionMethod: path == "mimetype" ? .none : .deflate) { pos, size in
                data.subdata(in: Int(pos)..<Int(pos) + size)
            }
        }
    }

    static func png(width: Int = 600, height: Int = 900, seed: Int = 0) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: Double(seed % 7) / 7, green: 0.3, blue: Double(seed % 11) / 11, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 40 + seed % 100, y: 40, width: width / 2, height: height / 3))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    static func pdf(to url: URL, title: String, author: String) {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = CGContext(url as CFURL, mediaBox: &box,
                            [kCGPDFContextTitle: title, kCGPDFContextAuthor: author] as CFDictionary)!
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 100, y: 100, width: 400, height: 500))
        ctx.endPDFPage()
        ctx.closePDF()
    }

    static let container = Data("""
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """.utf8)

    static func xhtml(_ body: String) -> Data {
        Data("<?xml version=\"1.0\"?><html xmlns=\"http://www.w3.org/1999/xhtml\"><body>\(body)</body></html>".utf8)
    }

    /// EPUB3: nav doc, cover-image property, belongs-to-collection, refines file-as, percent-encoded href.
    static func epub3(title: String = "The Left Hand of Darkness", cover: Data? = png(), extraSubject: String? = nil) -> [(String, Data)] {
        let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="uid">urn:uuid:1234</dc:identifier>
                <dc:identifier>urn:isbn:978-0-441-47812-5</dc:identifier>
                <dc:title>\(title)</dc:title>
                <dc:creator id="c1">Ursula K. Le Guin</dc:creator>
                <meta refines="#c1" property="file-as">Le Guin, Ursula K.</meta>
                <meta refines="#c1" property="role" scheme="marc:relators">aut</meta>
                <dc:creator id="c2">Some Editor</dc:creator>
                <meta refines="#c2" property="role" scheme="marc:relators">edt</meta>
                <dc:language>en</dc:language>
                <dc:publisher>Ace</dc:publisher>
                <dc:date>1969-03-01</dc:date>
                <dc:description>Genly Ai is sent to Gethen.</dc:description>
                <dc:subject>Science Fiction</dc:subject>
                <dc:subject>Classics</dc:subject>
                \(extraSubject.map { "<dc:subject>\($0)</dc:subject>" } ?? "")
                <meta property="belongs-to-collection" id="s1">Hainish Cycle</meta>
                <meta refines="#s1" property="collection-type">series</meta>
                <meta refines="#s1" property="group-position">4</meta>
              </metadata>
              <manifest>
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="ch2" href="Text/ch2.xhtml" media-type="application/xhtml+xml"/>
                <item id="ch1" href="Text/ch%201.xhtml" media-type="application/xhtml+xml"/>
                \(cover != nil ? "<item id=\"img\" href=\"images/front.png\" media-type=\"image/png\" properties=\"cover-image\"/>" : "")
              </manifest>
              <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
            </package>
            """
        let nav = xhtml("""
            <nav xmlns:epub="http://www.idpf.org/2007/ops" epub:type="toc"><ol>
              <li><a href="Text/ch%201.xhtml">Chapter <em>One</em></a>
                <ol><li><a href="Text/ch2.xhtml#s1">Section</a></li></ol></li>
              <li><a href="Text/ch2.xhtml">Chapter Two</a></li>
            </ol></nav>
            """)
        var entries: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", container),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/nav.xhtml", nav),
            ("OEBPS/Text/ch 1.xhtml", xhtml("<p>One</p>")),
            ("OEBPS/Text/ch2.xhtml", xhtml("<p id=\"s1\">Two two</p>")),
        ]
        if let cover { entries.append(("OEBPS/images/front.png", cover)) }
        return entries
    }

    /// EPUB2: NCX TOC, <meta name="cover">, calibre series, opf:file-as, ISBN-10 with scheme.
    static func epub2() -> [(String, Data)] {
        let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="BookId">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
                <dc:title>The Two Towers</dc:title>
                <dc:creator opf:file-as="Tolkien, J. R. R." opf:role="aut">J. R. R. Tolkien</dc:creator>
                <dc:language>en-GB</dc:language>
                <dc:identifier id="BookId" opf:scheme="ISBN">0-261-10236-2</dc:identifier>
                <dc:subject>Fantasy</dc:subject>
                <meta name="calibre:series" content="The Lord of the Rings"/>
                <meta name="calibre:series_index" content="2.0"/>
                <meta name="cover" content="cover-img"/>
              </metadata>
              <manifest>
                <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                <item id="a" href="a.html" media-type="application/xhtml+xml"/>
                <item id="b" href="./sub/../b.html" media-type="application/xhtml+xml"/>
                <item id="c" href="c.html" media-type="application/xhtml+xml"/>
                <item id="cover-img" href="img/cv.png" media-type="image/png"/>
              </manifest>
              <spine toc="ncx"><itemref idref="c"/><itemref idref="a"/><itemref idref="b"/></spine>
            </package>
            """
        let ncx = """
            <?xml version="1.0"?>
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><navMap>
              <navPoint id="p1" playOrder="1"><navLabel><text>Book Three</text></navLabel><content src="c.html"/>
                <navPoint id="p2" playOrder="2"><navLabel><text>Departure</text></navLabel><content src="a.html#x"/></navPoint>
              </navPoint>
              <navPoint id="p3" playOrder="3"><navLabel><text>Book Four</text></navLabel><content src="b.html"/></navPoint>
            </navMap></ncx>
            """
        return [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(String(decoding: container, as: UTF8.self).replacingOccurrences(of: "OEBPS/content.opf", with: "OPS/book.opf").utf8)),
            ("OPS/book.opf", Data(opf.utf8)),
            ("OPS/toc.ncx", Data(ncx.utf8)),
            ("OPS/a.html", xhtml("a")), ("OPS/b.html", xhtml("b")), ("OPS/c.html", xhtml("c")),
            ("OPS/img/cv.png", png(width: 300, height: 450, seed: 3)),
        ]
    }
}

struct TestFailure: Error, CustomStringConvertible { let description: String }
