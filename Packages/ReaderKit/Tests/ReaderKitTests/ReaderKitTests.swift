// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Network
import SwiftUI
import Testing
import WebKit
import ZIPFoundation
@testable import ReaderKit

// MARK: - Fixtures

enum Fx {
    static func zip(_ entries: [(String, Data)], to url: URL) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count),
                                 compressionMethod: path == "mimetype" ? .none : .deflate) { pos, size in
                data.subdata(in: Int(pos)..<Int(pos) + size)
            }
        }
    }

    static func xhtml(_ body: String, head: String = "") -> Data {
        Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="en"><head><title>t</title>\(head)</head><body>\(body)</body></html>
            """.utf8)
    }

    /// `n` paragraphs, each starting with a unique marker so "first visible text" is unambiguous.
    static func paragraphs(_ chapter: Int, _ n: Int, words: Int = 70) -> String {
        let filler = ["sea", "whale", "ship", "harbor", "rope", "captain", "deck", "storm", "voyage", "island", "compass", "sail"]
        return (0..<n).map { i in
            "<p>C\(chapter)P\(i) " + (0..<words).map { filler[($0 * 7 + i) % filler.count] }.joined(separator: " ") + ".</p>"
        }.joined(separator: "\n")
    }

    static let png: Data = {
        let ctx = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0, green: 0.5, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }()

    /// EPUB3 with the given chapter files (path under OEBPS/Text, data) plus a hostile stylesheet and an image.
    static func epub(_ chapters: [(String, Data)]) -> [(String, Data)] {
        let items = chapters.enumerated().map { i, c in "<item id=\"c\(i)\" href=\"Text/\(c.0)\" media-type=\"application/xhtml+xml\"/>" }
        let refs = chapters.indices.map { "<itemref idref=\"c\($0)\"/>" }
        let nav = chapters.enumerated().map { i, c in "<li><a href=\"Text/\(c.0)\">Chapter \(i + 1)</a></li>" }
        let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="uid">urn:uuid:\(UUID().uuidString)</dc:identifier>
                <dc:title>Fixture Book</dc:title><dc:language>en</dc:language></metadata>
              <manifest>
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="css" href="Styles/style.css" media-type="text/css"/>
                <item id="pic" href="Images/pic.png" media-type="image/png"/>
                \(items.joined(separator: "\n"))
              </manifest>
              <spine>\(refs.joined())</spine>
            </package>
            """
        return [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data("""
                <?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
                """.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/nav.xhtml", xhtml("<nav xmlns:epub=\"http://www.idpf.org/2007/ops\" epub:type=\"toc\"><ol>\(nav.joined())</ol></nav>")),
            // Publisher CSS fighting the reader with !important, plus a marker rule to prove the sheet loaded.
            ("OEBPS/Styles/style.css", Data("""
                p { color: rgb(255, 0, 0) !important; font-family: Courier !important; font-size: 9px !important; }
                #main p { color: rgb(0, 255, 0) !important; }
                .probe { border-left: 7px solid red; }
                """.utf8)),
            ("OEBPS/Images/pic.png", png),
        ] + chapters.map { ("OEBPS/Text/\($0.0)", $0.1) }
    }

    static let styleLink = "<link rel=\"stylesheet\" type=\"text/css\" href=\"../Styles/style.css\"/>"

    static func novel() -> [(String, Data)] {
        epub([
            ("ch1.xhtml", xhtml("<div id=\"main\">" + paragraphs(1, 40) + "</div>", head: styleLink)),
            ("ch2.xhtml", xhtml(paragraphs(2, 30) + "<h2 id=\"deep\">Deep section</h2>" + paragraphs(4, 10), head: styleLink)),
            ("ch3.xhtml", xhtml("<p class=\"probe\" id=\"probe\">Probe</p><img id=\"pic\" src=\"../Images/pic.png\" alt=\"\"/>"
                                + paragraphs(3, 20), head: styleLink)),
        ])
    }
}

// MARK: - Harness

@MainActor
struct Harness {
    let library: Library
    let bookId: String
    let defaults: UserDefaults

    init(_ entries: [(String, Data)]) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ReaderKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        library = try Library(root: dir.appending(path: "lib"))
        let file = dir.appending(path: "book.epub")
        try Fx.zip(entries, to: file)
        guard case .imported(let id) = await library.importFiles([file])[0] else { throw CancellationError() }
        bookId = id
        defaults = UserDefaults(suiteName: "ReaderKitTests-\(UUID().uuidString)")!
    }

    /// Same path as `ReaderView`: open → model → first page at the saved position.
    func open(size: CGSize = CGSize(width: 800, height: 600)) async throws -> EPUBReaderModel {
        guard case .epub(let model, let locator) = await ReaderView.open(library: library, bookId: bookId, defaults: defaults, systemDark: false)
        else { throw CancellationError() }
        model.webView.frame = CGRect(origin: .zero, size: size)
        await model.open(at: locator)
        return model
    }
}

@MainActor func js(_ m: EPUBReaderModel, _ body: String) async -> String { await m.call(body) ?? "<nil>" }

@MainActor func waitUntil(_ timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > end { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

/// Stands in for the model's message handler to record what reader.js posts.
@MainActor final class Recorder: NSObject, WKScriptMessageHandler {
    var messages: [[String: Any]] = []
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        if let s = message.body as? String, let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] { messages.append(o) }
    }
}

/// Loopback TCP listener that only counts connections: proves whether the web view tried to reach the network.
final class ConnectionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    private var lines: [String] = []
    let listener: NWListener
    var count: Int { lock.withLock { n } }
    var requests: [String] { lock.withLock { lines } }

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [self] c in
            lock.withLock { n += 1 }
            c.start(queue: .global())
            c.receive(minimumIncompleteLength: 1, maximumLength: 512) { [self] data, _, _, _ in
                let line = data.map { String(decoding: $0, as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? "" } ?? ""
                lock.withLock { lines.append(line) }
                c.cancel()
            }
        }
    }

    func start() async -> UInt16 {
        listener.start(queue: .global())
        while listener.port == nil || listener.port?.rawValue == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        return listener.port!.rawValue
    }
}

// MARK: - Tests

@MainActor @Suite(.serialized)
struct ReaderKitTests {
    @Test func paginatesAndCrossesChapters() async throws {
        let m = try await Harness(Fx.novel()).open()
        #expect(m.spineIndex == 0)
        #expect(m.position.pages > 1)
        #expect(m.position.text.hasPrefix("C1P0"))

        let first = m.position.text
        await m.next()
        #expect(m.position.page == 1)
        #expect(m.position.text != first)

        while m.position.page < m.position.pages - 1 { await m.next() }
        let lastPage = m.position.page
        await m.next()
        #expect(m.spineIndex == 1)
        #expect(m.position.page == 0)
        #expect(m.position.text.hasPrefix("C2P0"))

        await m.previous()
        #expect(m.spineIndex == 0)
        #expect(m.position.page == lastPage)
        #expect(m.position.page == m.position.pages - 1)

        // Input path inside the page: a click in the right third turns the page, the middle toggles chrome.
        let before = m.position.page
        _ = await js(m, "await Reader.goTo({p: 0}); document.body.dispatchEvent(new MouseEvent('click', {bubbles: true, clientX: 790, clientY: 300})); return 'ok'")
        #expect(await waitUntil { m.position.page == 1 }, "right-third click did not turn the page (was \(before))")
        _ = await js(m, "document.body.dispatchEvent(new MouseEvent('click', {bubbles: true, clientX: 400, clientY: 300})); return 'ok'")
        #expect(await waitUntil { m.chromeVisible })

        // TOC-style navigation to a #fragment in another chapter lands on the page showing it.
        let onPage = "const r = document.getElementById('deep').getBoundingClientRect(); return String(r.left >= 0 && r.right <= innerWidth)"
        await m.go(toSpine: 1, fragment: "deep")
        #expect(m.spineIndex == 1)
        #expect(m.position.page > 0)
        #expect(await js(m, onPage) == "true")
        await m.go(toSpine: 1, fragment: nil)
        #expect(m.position.page == 0)
        await m.go(toSpine: 1, fragment: "deep") // same chapter: no reload
        #expect(await js(m, onPage) == "true")
    }

    @Test func positionRoundTripAndReflowKeepsText() async throws {
        let h = try await Harness(Fx.novel())
        var m = try await h.open()
        await m.next(); await m.next(); await m.next()
        let text = m.position.text
        let anchor = try #require(m.position.anchor)
        #expect(m.position.page == 3)
        await m.flush()

        m = try await h.open()
        #expect(m.spineIndex == 0)
        #expect(m.position.page == 3)
        #expect(m.position.text == text)

        let pagesBefore = m.position.pages
        m.settings.fontSize = 28
        await m.pushSettings()
        #expect(m.position.pages > pagesBefore)
        #expect(await m.call("return String(Reader.isVisible(a))", ["a": anchor]) == "true")

        // Resize (rotation / window resize): Auto columns switch to two, position kept.
        let pagesOneColumn = m.position.pages
        m.webView.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        #expect(await waitUntil { m.position.pages != pagesOneColumn })
        #expect(await js(m, "return getComputedStyle(document.body).columnCount") == "2")
        #expect(await m.call("return String(Reader.isVisible(a))", ["a": anchor]) == "true")

        m.settings.pageTurn = .scroll
        await m.pushSettings()
        #expect(await m.call("return String(Reader.isVisible(a))", ["a": anchor]) == "true")
    }

    @Test func settingsCarryToOtherOpenReadersAndNextBook() async throws {
        let h = try await Harness(Fx.novel())
        let a = try await h.open(), b = try await h.open() // two windows
        a.settings.fontSize = 26
        a.settings.indent = .large
        #expect(await waitUntil { b.settings == a.settings })
        b.settings.theme = .sepia // must not undo a's changes
        #expect(await waitUntil { a.settings.theme == .sepia })
        let next = try await h.open()
        #expect(next.settings.fontSize == 26 && next.settings.indent == .large && next.settings.theme == .sepia)
    }

    @Test func settingsOverridePublisherImportantCSS() async throws {
        let m = try await Harness(Fx.novel()).open()
        let probe = "const s = getComputedStyle(document.querySelector('#main p')); return [s.color, s.fontFamily, s.fontSize, s.lineHeight].join('|')"
        let before = await js(m, probe)
        m.settings.theme = .dark
        m.settings.typeface = .georgia
        m.settings.fontSize = 24
        await m.pushSettings()
        let after = await js(m, probe).split(separator: "|").map(String.init)
        #expect(after.count == 4, "\(after)")
        #expect(after[0] == "rgb(229, 229, 234)", "color: \(after) before: \(before)")
        #expect(after[1].contains("Georgia"))
        #expect(after[2] == "24px")
        #expect(await js(m, "return getComputedStyle(document.documentElement).backgroundColor") == "rgb(28, 28, 30)")
    }

    @Test func paragraphIndentAndSpacingOverrideTheBook() async throws {
        let m = try await Harness(Fx.novel()).open()
        // A publisher that indents and spaces paragraphs, with !important.
        _ = await js(m, "const s = document.createElement('style'); s.textContent = 'p{text-indent:3em!important;margin:2em 0!important}'; document.head.appendChild(s); return 'ok'")
        let probe = "const s = getComputedStyle(document.querySelector('#main p')); return [s.textIndent, s.marginTop, s.marginBottom].join('|')"
        let size = Int(m.settings.fontSize)
        #expect(await js(m, probe) == "\(3 * size)px|\(2 * size)px|\(2 * size)px", "book: the publisher's styling stays")
        m.settings.indent = .none
        m.settings.paragraphSpacing = .none
        await m.pushSettings()
        #expect(await js(m, probe) == "0px|0px|0px")
        m.settings.indent = .large
        m.settings.paragraphSpacing = .small
        await m.pushSettings()
        #expect(await js(m, probe) == "\(2 * size)px|0px|\(Double(size) / 2)px".replacingOccurrences(of: ".0px", with: "px"))
    }

    @Test func untrustedContentIsContained() async throws {
        let counter = try ConnectionCounter()
        let port = await counter.start()
        let local = "http://127.0.0.1:\(port)"
        let hostile = Fx.xhtml("""
            <p id="s">C1P0 safe text</p>
            <script>document.body.setAttribute('data-pwned', 'script');</script>
            <img id="r1" src="\(local)/x.png" alt=""/>
            <img id="r2" src="https://example.com/x.png" alt=""/>
            <img id="r3" src="missing.png" onerror="document.body.setAttribute('data-pwned', 'onerror')" alt=""/>
            <p><a id="ext" href="\(local)/link">external</a></p>
            """, head: "<link rel=\"stylesheet\" href=\"\(local)/s.css\"/><link rel=\"preconnect\" href=\"\(local)\"/>")
        let refresh = Fx.xhtml("<p>C2P0 refresh</p>", head: "<meta http-equiv=\"refresh\" content=\"0;url=\(local)/refresh\"/>")
        let m = try await Harness(Fx.epub([("ch1.xhtml", hostile), ("ch2.xhtml", refresh)])).open()
        let url = m.webView.url

        #expect(await js(m, "return String(document.body.getAttribute('data-pwned'))") == "null")
        #expect(await js(m, "return document.getElementById('r1').naturalWidth + ',' + document.getElementById('r2').naturalWidth") == "0,0")
        #expect(await js(m, "try { await fetch('\(local)/fetch'); return 'loaded' } catch { return 'blocked' }") == "blocked")

        try await Task.sleep(for: .milliseconds(300))
        #expect(counter.count == 0, "page load reached the network: \(counter.requests)")
        _ = await js(m, "document.getElementById('ext').click(); return 'ok'")
        try await Task.sleep(for: .milliseconds(300))
        #expect(m.webView.url == url)
        #expect(m.spineIndex == 0)
        #expect(m.externalLink?.absoluteString == "\(local)/link", "web link must wait for the user's confirmation")
        #expect(counter.count == 0, "link click reached the network: \(counter.requests)")

        // A chapter that tries to redirect itself away with <meta refresh>.
        await m.next()
        #expect(m.spineIndex == 1)
        try await Task.sleep(for: .milliseconds(500))
        #expect(m.webView.url?.path() == "/OEBPS/Text/ch2.xhtml")
        #expect(counter.count == 0, "meta refresh reached the network: \(counter.requests)")

        // Control: without the rule list the same fetch does reach the listener, so the rule list is what blocked it.
        m.webView.configuration.userContentController.removeAllContentRuleLists()
        _ = await js(m, "try { await fetch('\(local)/control'); } catch {} return 'ok'")
        #expect(await waitUntil { counter.count > 0 }, "control fetch never arrived; the listener test proves nothing")
        counter.listener.cancel()
    }

    @Test func resourcesComeFromTheZipWithMIMETypes() async throws {
        let m = try await Harness(Fx.novel()).open()
        await m.load(2, .start)
        #expect(m.spineIndex == 2)
        #expect(await js(m, "return getComputedStyle(document.getElementById('probe')).borderLeftWidth") == "7px")
        #expect(await js(m, "return String(document.getElementById('pic').naturalWidth)") == "40")
        let types = await js(m, """
            const t = async p => (await fetch(p)).headers.get('content-type');
            return [await t('../Styles/style.css'), await t('../Images/pic.png'), await t('ch1.xhtml')].join('|')
            """)
        #expect(types == "text/css|image/png|application/xhtml+xml")
        #expect(await js(m, "try { await fetch('quire://book/OEBPS/%2E%2E/%2E%2E/etc/passwd'); return 'served' } catch { return 'refused' }") == "refused")

        for bad in ["quire://book/OEBPS/%2E%2E/%2E%2E/etc/passwd", "quire://book/a/../../b", "quire://book/a//b", "quire://book/",
                    "quire://evil/OEBPS/x.css", "file:///etc/passwd", "quire://book/a%5C..%5Cb"] {
            #expect(BookSchemeHandler.zipPath(URL(string: bad)!) == nil, "\(bad)")
        }
        #expect(BookSchemeHandler.zipPath(URL(string: "quire://book/OEBPS/Text/ch%201.xhtml")!) == "OEBPS/Text/ch 1.xhtml")
    }

    @Test func progressIsMonotonicAndEndsAtOne() async throws {
        let lengths: [Int64] = [100, 0, 5000, 300]
        var last = -1.0
        for i in lengths.indices {
            for f in stride(from: 0.0, through: 1.0, by: 0.1) {
                let p = Progress.overall(lengths: lengths, spineIndex: i, progression: f)
                #expect(p >= last)
                last = p
                let back = Progress.locate(lengths: lengths, progress: p)
                #expect(abs(Progress.overall(lengths: lengths, spineIndex: back.spineIndex, progression: back.progression) - p) < 1e-9)
            }
        }
        #expect(last == 1.0)

        // Walk the real book to its last page.
        let m = try await Harness(Fx.novel()).open()
        var seen = [m.progress]
        while true {
            let at = (m.spineIndex, m.position.page)
            await m.next()
            if (m.spineIndex, m.position.page) == at { break }
            seen.append(m.progress)
        }
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $0 <= $1 }, "\(seen)")
        #expect(seen.last == 1.0)
        #expect(m.spineIndex == 2)
    }

    @Test func locatorFromStorageIsValidated() {
        #expect(Locator.decode(#"{"spineIndex":99,"progression":7,"anchor":"1/2:3"}"#, spineCount: 3)
                == Locator(spineIndex: 2, progression: 1, anchor: "1/2:3"))
        #expect(Locator.decode(#"{"spineIndex":-4,"progression":0.5,"anchor":"');alert(1)//"}"#, spineCount: 3)
                == Locator(spineIndex: 0, progression: 0.5, anchor: nil))
        #expect(Locator.decode("garbage", spineCount: 3) == nil)
    }

    @Test func tapZonesFollowTheSetting() async throws {
        let m = try await Harness(Fx.novel()).open()
        func click(_ x: Int) async { _ = await js(m, "document.body.dispatchEvent(new MouseEvent('click', {bubbles: true, clientX: \(x), clientY: 300})); return 'ok'") }
        func at(_ page: Int) async { _ = await js(m, "Reader.goTo({p: \(page)}); return 'ok'") }

        // Default: left third goes back.
        await at(2); await click(10)
        #expect(await waitUntil { m.position.page == 1 }, "default left tap should go back")

        m.settings.tapZones = .leftForward
        await m.pushSettings()
        await at(2); await click(10)
        #expect(await waitUntil { m.position.page == 3 }, "leftForward: left tap should advance")
        await click(790)
        #expect(await waitUntil { m.position.page == 2 }, "leftForward: right tap should go back")

        m.settings.tapZones = .bothForward
        await m.pushSettings()
        await at(2); await click(10)
        #expect(await waitUntil { m.position.page == 3 })
        await click(790)
        #expect(await waitUntil { m.position.page == 4 })

        await click(400)
        #expect(await waitUntil { m.chromeVisible }, "middle tap must still toggle chrome")
    }

    @Test func customThemeBeatsPublisherCSSAndValidatesStoredHex() async throws {
        let m = try await Harness(Fx.novel()).open()
        m.settings.theme = .custom
        m.settings.customBackground = "#123456"
        m.settings.customText = "#ABCDEF"
        await m.pushSettings()
        // `#main p` has `color: rgb(0,255,0) !important` in the fixture's stylesheet.
        #expect(await js(m, "return getComputedStyle(document.querySelector('#main p')).color") == "rgb(171, 205, 239)")
        #expect(await js(m, "return getComputedStyle(document.documentElement).backgroundColor") == "rgb(18, 52, 86)")
        #expect(m.palette.isDark)
        #expect(m.settings.effectiveTheme(systemDark: false) == .custom)

        // Persisted JSON: malformed colours fall back per field, everything else survives; old JSON without new keys decodes.
        let bad = ##"{"theme":"custom","fontSize":24,"customBackground":"red;}body{x:1","customText":"#GGGGGG","tapZones":"sideways"}"##
        let s = try JSONDecoder().decode(ReaderSettings.self, from: Data(bad.utf8))
        #expect(s.customBackground == ReaderSettings.defaultCustomBackground)
        #expect(s.customText == ReaderSettings.defaultCustomText)
        #expect(s.tapZones == .rightForward)
        #expect(s.fontSize == 24 && s.theme == .custom)
        #expect(try JSONDecoder().decode(ReaderSettings.self, from: Data(#"{"theme":"sepia","fontSize":21}"#.utf8)).fontSize == 21)
        #expect(ReaderSettings.validHex("#a1b2c3") == "#A1B2C3")
        for h in ["#12345", "#1234567", "123456#", "#-12345", "#+12345", "#１２３４５６"] { #expect(ReaderSettings.validHex(h) == nil, "\(h)") }
        #expect(Color(hex: "#123456").hex == "#123456")
    }

    @Test func brightnessMappingAndVerticalDrag() async throws {
        #expect(adjustedBrightness(0.5, dragY: -100, height: 1000) > 0.5, "up = brighter")
        #expect(adjustedBrightness(0.5, dragY: 100, height: 1000) < 0.5)
        #expect(abs(adjustedBrightness(0.5, dragY: -250, height: 1000) - 0.75) < 1e-9)
        #expect(adjustedBrightness(0.9, dragY: -5000, height: 1000) == 1)
        #expect(adjustedBrightness(0.1, dragY: 5000, height: 1000) == 0.05)
        #expect(adjustedBrightness(0.5, dragY: 10, height: 0) == 0.05, "zero height must not produce NaN")

        let m = try await Harness(Fx.novel()).open()
        // The Mac build never enables the gesture, so switch it on in the page, and record what the page posts.
        var slide = m.settings // Curl hands swipes to the app (which the recorder replaces); Slide moves the page itself
        slide.pageTurn = .slide
        _ = await m.call("Reader.setSettings(Object.assign(JSON.parse(s), {brightness: true})); return 'ok'",
                         ["s": slide.scriptJSON(systemDark: false)])
        let recorder = Recorder()
        let ucc = m.webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "reader", contentWorld: EPUBReaderModel.world)
        ucc.add(recorder, contentWorld: EPUBReaderModel.world, name: "reader")

        func drag(_ points: [(Int, Int)]) async {
            let p = points.map { "[\($0.0),\($0.1)]" }.joined(separator: ",")
            _ = await js(m, """
                const ps = [\(p)], ev = (t, [x, y]) => document.body.dispatchEvent(new PointerEvent(t, {bubbles: true, isPrimary: true, pointerType: 'touch', pointerId: 1, clientX: x, clientY: y}));
                ev('pointerdown', ps[0]); for (const q of ps.slice(1)) ev('pointermove', q); ev('pointerup', ps[ps.length - 1]); return 'ok'
                """)
            try? await Task.sleep(for: .milliseconds(150)) // messages arrive asynchronously
        }

        await drag([(400, 400), (402, 395), (403, 380), (404, 300), (404, 200)])
        let up = recorder.messages.filter { $0["type"] as? String == "brightness" }
        #expect(up.count >= 2, "\(recorder.messages)")
        #expect(up.allSatisfy { ($0["dy"] as? Double ?? 0) <= 0 }, "drag up must post negative dy: \(up)")
        #expect(abs(up.compactMap { $0["dy"] as? Double }.reduce(0, +) + 200) < 1, "deltas add up to the drag: \(up)")
        #expect(!recorder.messages.contains { $0["type"] as? String == "state" }, "vertical drag turned the page")

        recorder.messages.removeAll()
        let page = await js(m, "return String(Reader.state().page)")
        await drag([(600, 300), (590, 302), (500, 305), (400, 306)])
        #expect(await js(m, "return String(Reader.state().page)") == String(Int(page)! + 1), "horizontal swipe must still turn the page")
        #expect(!recorder.messages.contains { $0["type"] as? String == "brightness" }, "\(recorder.messages)")

        // The click that ends a swipe does nothing even when it lands on a link; a later tap on the link works.
        recorder.messages.removeAll()
        _ = await js(m, """
            const a = document.createElement('a'); a.id = 'swiped'; a.href = 'https://example.com/'; a.textContent = 'x'; document.body.prepend(a);
            const ev = (t, x, y) => document.body.dispatchEvent(new PointerEvent(t, {bubbles: true, isPrimary: true, pointerType: 'touch', pointerId: 1, clientX: x, clientY: y}));
            ev('pointerdown', 600, 300); ev('pointermove', 400, 304); ev('pointerup', 400, 304); a.click(); return 'ok'
            """)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(!recorder.messages.contains { $0["type"] as? String == "link" }, "\(recorder.messages)")
        _ = await js(m, "document.getElementById('swiped').click(); return 'ok'")
        try? await Task.sleep(for: .milliseconds(150))
        #expect(recorder.messages.contains { $0["type"] as? String == "link" }, "\(recorder.messages)")

        recorder.messages.removeAll()
        await drag([(400, 300), (403, 305)]) // under the threshold: a tap
        #expect(!recorder.messages.contains { $0["type"] as? String == "brightness" })

        // Scroll mode: vertical drags scroll, no brightness.
        _ = await m.call("Reader.setSettings(Object.assign(JSON.parse(s), {brightness: true, mode: 'scroll'})); return 'ok'",
                         ["s": m.settings.scriptJSON(systemDark: false)])
        recorder.messages.removeAll()
        await drag([(400, 400), (400, 300), (400, 200)])
        #expect(!recorder.messages.contains { $0["type"] as? String == "brightness" })
    }

    @Test func positionSaverPersistsAfterDebounceAndFlush() async throws {
        let h = try await Harness(Fx.novel())
        let saver = PositionSaver(library: h.library, bookId: h.bookId, debounce: .milliseconds(300))
        let debounced = Locator(spineIndex: 1, progression: 0.4, anchor: "0:0")
        saver.schedule(debounced, progress: 0.5)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await h.library.readingLocator(of: h.bookId) == nil, "nothing is written before the debounce is up")
        try await Task.sleep(for: .milliseconds(700))
        let savedAfterDebounce = try await h.library.readingLocator(of: h.bookId)
        #expect(Locator.decode(savedAfterDebounce, spineCount: 3) == debounced, "debounce timer must persist without cancelling itself")

        let flushed = Locator(spineIndex: 2, progression: 0.9, anchor: "1:0")
        saver.schedule(flushed, progress: 0.95)
        await saver.flush()
        let savedAfterFlush = try await h.library.readingLocator(of: h.bookId)
        #expect(Locator.decode(savedAfterFlush, spineCount: 3) == flushed)

        // Overlapping saves: both return, and the later position wins.
        let first = Locator(spineIndex: 0, progression: 0.1, anchor: "0:0"), last = Locator(spineIndex: 1, progression: 0.2, anchor: "0:0")
        saver.schedule(first, progress: 0.1)
        async let early: Void = saver.flush()
        saver.schedule(last, progress: 0.4)
        await saver.flush()
        await early
        #expect(Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 3) == last)
    }

    @Test func openingAtTheSavedPositionDoesNotWriteItBack() async throws {
        let h = try await Harness(Fx.novel())
        let saved = Locator(spineIndex: 1, progression: 0.37, anchor: nil)
        try await h.library.setReadingState(h.bookId, locator: saved.json, progress: 0.4)
        let m = try await h.open()
        #expect(m.spineIndex == 1)
        await m.flush()
        #expect(Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 3) == saved, "the page's own (quantised) position must not replace the saved one")
        await m.next()
        await m.flush()
        #expect(Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 3) != saved, "a page turn still saves")
    }

    @Test func chaptersReplaceEachOtherInOneHistoryEntryAndCacheForever() async throws {
        let m = try await Harness(Fx.novel()).open()
        await m.load(1, .start)
        await m.load(2, .start)
        await m.load(0, .end)
        #expect(m.spineIndex == 0 && m.isReady)
        #expect(m.webView.backForwardList.backList.isEmpty, "chapter loads must not grow WebKit's history")
        // Links still move between chapters and the page keeps working after in-place navigation.
        m.follow(URL(string: "quire://book/OEBPS/Text/ch2.xhtml")!)
        #expect(await waitUntil { m.spineIndex == 1 })
        #expect(await js(m, "return (await fetch('../Styles/style.css')).headers.get('cache-control')") == "max-age=31536000, immutable")
    }

    @Test func holdingFontSizeSettlesOnTheLastValue() async throws {
        let m = try await Harness(Fx.novel()).open()
        for _ in 0..<12 { m.settings.fontSize += 1 }
        let want = "\(Int(m.settings.fontSize))px"
        var got = ""
        for _ in 0..<100 {
            got = await js(m, "return getComputedStyle(document.documentElement).fontSize")
            if got == want { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(got == want)
    }

    @Test func tocRowsBySpineMatchesTheLinearScan() {
        let rows = [(0, 2), (1, nil), (2, 2), (3, 0), (4, 5), (5, 4), (6, 9)].map {
            TOCRow(id: $0.0, title: "t\($0.0)", depth: 0, spineIndex: $0.1, fragment: nil)
        }
        let fast = EPUBReaderModel.rowsBySpine(rows, spineCount: 8)
        for spine in 0..<8 {
            #expect(fast[spine] == rows.last { ($0.spineIndex ?? .max) <= spine }?.id, "spine \(spine)")
        }
    }

    @Test func scrubberNavigatesAcrossSpinesAndWithinSpine() async throws {
        let m = try await Harness(Fx.novel()).open()
        #expect(m.spineIndex == 0)
        await m.go(toProgress: 0.75)
        #expect(m.spineIndex > 0, "scrubbing to 75% should leave spine 0")
        let farProgress = m.progress
        #expect(farProgress > 0.5)

        // Scrubbing within the same spine also moves position.
        await m.go(toProgress: 0.5)
        #expect(m.progress < farProgress)
        await m.go(toProgress: 0.0)
        #expect(m.spineIndex == 0 && m.position.page == 0)
    }

    @Test func searchNavigatesMarksAndSavesPosition() async throws {
        let ch1 = Fx.xhtml(Fx.paragraphs(1, 20) + "<p id=\"hit1\">First Café stop.</p>" + Fx.paragraphs(1, 20) + "<p id=\"hit2\">Second cafe stop.</p>")
        let ch2 = Fx.xhtml(Fx.paragraphs(2, 20) + "<p id=\"hit3\">Third CAFÉ stop.</p>")
        let h = try await Harness(Fx.epub([("ch1.xhtml", ch1), ("ch2.xhtml", ch2)]))
        let m = try await h.open()

        let chapters = await m.chapterTexts()
        let hits = BookSearch.search("cafe", in: chapters)
        #expect(hits.count == 3)
        #expect(hits.map(\.spineIndex) == [0, 0, 1])
        #expect(hits.map(\.occurrence) == [0, 1, 0])

        // Same chapter: jumps to 2nd occurrence and sets quire-search without clearing other quire-* highlights.
        _ = await js(m, "CSS.highlights.set('quire-other', new Highlight()); return 'ok'")
        await m.go(to: hits[1], query: "cafe")
        #expect(m.spineIndex == 0 && m.position.page > 0)
        let sameCheck = await js(m, """
            const r = document.getElementById('hit2').getBoundingClientRect();
            const hl = CSS.highlights.get('quire-search');
            const range = hl && [...hl][0];
            return [r.left >= 0 && r.right <= innerWidth, range ? range.toString() : '', CSS.highlights.has('quire-other')].join('|');
            """)
        #expect(sameCheck == "true|cafe|true")

        // Beyond available occurrences: falls back to the last match; missing query returns null and clears quire-search.
        let lastFallback = await js(m, "const s = Reader.find('cafe', 99); const range = [...CSS.highlights.get('quire-search')][0]; return [Boolean(s), range.toString()].join('|')")
        #expect(lastFallback == "true|cafe")
        #expect(await js(m, "const s = Reader.find('zzznomatch', 0); return [s === null, CSS.highlights.has('quire-search')].join('|')") == "true|false")

        // Other chapter: loads chapter, jumps to its page, highlights Café, and persists position.
        await m.go(to: hits[2], query: "cafe")
        #expect(m.spineIndex == 1 && m.position.page > 0)
        let crossCheck = await js(m, """
            const r = document.getElementById('hit3').getBoundingClientRect();
            const range = [...CSS.highlights.get('quire-search')][0];
            return [r.left >= 0 && r.right <= innerWidth, range ? range.toString() : ''].join('|');
            """)
        #expect(crossCheck == "true|CAFÉ")
        await m.flush()
        let saved = Locator.decode(try await h.library.readingLocator(of: h.bookId), spineCount: 2)
        #expect(saved?.spineIndex == 1 && (saved?.progression ?? 0) > 0)
    }

    @Test func firstPageTiming() async throws {
        // ~300 KB chapter.
        let big = Fx.xhtml(Fx.paragraphs(1, 700, words: 70))
        #expect(big.count > 290_000)
        let h = try await Harness(Fx.epub([("big.xhtml", big), ("ch2.xhtml", Fx.xhtml(Fx.paragraphs(2, 5)))]))
        let cold = ContinuousClock.now
        _ = try await h.open() // first open in the process: rule list lookup/compile, WebKit processes
        print("TIMING cold first page: \((ContinuousClock.now - cold).formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))))")
        let start = ContinuousClock.now
        let m = try await h.open()
        let total = ContinuousClock.now - start
        #expect(m.position.pages > 50)
        print("TIMING first paginated page, \(big.count / 1024) KB chapter: \(total.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1)))) total (ReaderView.open + load), \(m.firstPage!.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1)))) from web view creation; \(m.position.pages) pages")
    }

    @Test func highlightsPaintClickAndExport() async throws {
        let h = try await Harness(Fx.novel())
        let m = try await h.open()

        // Select to the very end of the first paragraph's text node (tests end offset == node.length).
        let beforeDOM = await js(m, "return document.body.innerHTML")
        let rectJSON = await js(m, """
            const p = document.querySelector('p');
            const n = p.firstChild;
            const r = document.createRange();
            r.setStart(n, 0);
            r.setEnd(n, n.length);
            const sel = getSelection();
            sel.removeAllRanges();
            sel.addRange(r);
            const rect = r.getClientRects()[0];
            return JSON.stringify({x: rect.left + 4, y: rect.top + rect.height / 2});
            """)
        let sel = try #require(await m.selection())
        #expect(sel.spineIndex == 0 && !sel.text.isEmpty)

        await m.quickHighlight(sel)
        #expect(m.annotations.count == 1)
        let hlId = m.annotations[0].id
        #expect(await js(m, "return document.body.innerHTML") == beforeDOM, "DOM must never change")
        #expect(await js(m, "return String(CSS.highlights.get('quire-yellow')?.size ?? 0)") == "1")
        #expect(await js(m, "return String(getSelection().isCollapsed)") == "true")

        // Click inside the painted highlight opens its editor instead of turning the page.
        let pageBefore = m.position.page
        let pt = try JSONDecoder().decode([String: Double].self, from: Data(rectJSON.utf8))
        _ = await js(m, "document.body.dispatchEvent(new MouseEvent('click', {bubbles: true, clientX: \(pt["x"]!), clientY: \(pt["y"]!)})); return 'ok'")
        try await Task.sleep(for: .milliseconds(100))
        #expect(m.editingAnnotation?.existingId == hlId)
        #expect(m.position.page == pageBefore)

        // Updating note/color repaints in the new color; markdown export includes chapter, quote, and note.
        var edit = try #require(m.editingAnnotation)
        edit.color = .blue
        edit.note = "Important line"
        await m.saveAnnotation(edit)
        #expect(await js(m, "return String(CSS.highlights.get('quire-yellow')?.size ?? 0)") == "0")
        #expect(await js(m, "return String(CSS.highlights.get('quire-blue')?.size ?? 0)") == "1")

        let md = m.highlightsMarkdown
        #expect(md.contains("# Fixture Book"))
        #expect(md.contains("## Chapter 1"))
        #expect(md.contains("> \(sel.text)"))
        #expect(md.contains("Important line"))
    }
}
