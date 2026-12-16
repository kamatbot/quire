// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Observation
import UniformTypeIdentifiers
import WebKit
import os

let log = Logger(subsystem: "ReaderKit", category: "reader")

/// The open book file (no OPF/TOC parse: the manifest comes from the DB). The zip and MOBI parsers are not Sendable,
/// so they live on this actor's executor and are only touched here.
actor BookSource {
    private enum Kind { case zip(EPUBArchive), mobi(MOBIBook), cbz(CBZ) }
    private let kind: Kind
    /// Comic pages are one full-bleed image each: the reader forces one column and no margins.
    nonisolated let isComic: Bool

    init(url: URL) throws {
        switch url.pathExtension.lowercased() {
        case "mobi", "azw3": kind = .mobi(try MOBIBook(url: url))
        case "cbz": kind = .cbz(try CBZ(url: url))
        default: kind = .zip(try EPUBArchive(url: url))
        }
        isComic = url.pathExtension.lowercased() == "cbz"
    }

    /// Throws `CancellationError` when WebKit stopped the request while it waited its turn on this actor.
    func data(_ path: String) throws -> Data {
        try Task.checkCancellation()
        switch kind {
        case .zip(let zip): return try zip.data(forHref: path)
        case .mobi(let book): return try book.data(forHref: path)
        case .cbz(let cbz): return try cbz.data(forHref: path)
        }
    }
}

/// Serves `quire://book/<zip path>` straight from the zip, the bundled fonts at `quire://font/<file>.ttf` and the paper
/// textures at `quire://paper/<paper>.jpg`.
@MainActor final class BookSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "quire"
    let source: BookSource
    private var live: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(source: BookSource) { self.source = source }

    /// zip path for a book URL, or nil if the URL is not ours or tries to escape (`..`, `.`, empty segments, `\`).
    nonisolated static func zipPath(_ url: URL) -> String? {
        guard url.scheme == scheme, url.host() == "book" else { return nil }
        let path = url.path(percentEncoded: false)
        guard path.hasPrefix("/"), !path.contains("\\") else { return nil }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return parts.joined(separator: "/")
    }

    nonisolated static func mimeType(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "xhtml", "xht", "xml": return "application/xhtml+xml"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "svg": return "image/svg+xml"
        default: return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        if let url = task.request.url, url.scheme == Self.scheme, ["font", "paper"].contains(url.host()) {
            // The reader's bundled fonts and paper textures (fixed allowlists), for the typeface and paper the user picked.
            let font = url.host() == "font", name = url.lastPathComponent
            guard let data = font ? BundledFonts.data(named: name) : PaperTextures.data(named: name) else {
                task.didFailWithError(URLError(.fileDoesNotExist)); return
            }
            task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": font ? "font/ttf" : "image/jpeg", "Content-Length": "\(data.count)", "Cache-Control": "max-age=31536000, immutable"])!)
            task.didReceive(data)
            task.didFinish()
            return
        }
        guard let url = task.request.url, let path = Self.zipPath(url) else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        live[id] = Task {
            let data = try? await source.data(path)
            guard live.removeValue(forKey: id) != nil else { return } // stopped meanwhile
            if let data {
                // Everything served here comes out of the book's zip, which is content-addressed (immutable), and
                // each reader has its own non-persistent cache, so books never see each other's `quire://book/...`
                // files. Of the app's own files only the bundled fonts and papers are served (`quire://font/`, `quire://paper/`); reader.js is injected.
                let headers = ["Content-Type": Self.mimeType(path), "Content-Length": "\(data.count)",
                               "X-DNS-Prefetch-Control": "off", "Cache-Control": "max-age=31536000, immutable"]
                task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
                task.didReceive(data)
                task.didFinish()
            } else {
                task.didFailWithError(URLError(.fileDoesNotExist))
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        live.removeValue(forKey: ObjectIdentifier(task))?.cancel() // a queued zip read is skipped
    }
}

/// Breaks the WKUserContentController → handler retain cycle.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: EPUBReaderModel?
    init(_ target: EPUBReaderModel) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? String { target?.receive(body) }
    }
}

struct TOCRow: Identifiable {
    let id: Int
    let title: String
    let depth: Int
    let spineIndex: Int?
    let fragment: String?
}

@MainActor @Observable
final class EPUBReaderModel: NSObject, WKNavigationDelegate {
    struct Position: Equatable, Decodable {
        var page = 0
        var pages = 1
        var progression = 0.0
        var anchor: String?
        var text = ""
        var path: String?
    }
    enum Target {
        case start, end
        case progression(Double)
        case anchor(String, fallback: Double)
        case element(String)
    }

    let title: String
    let authors: String?
    let coverData: Data?
    let manifest: BookManifest
    let library: Library
    let bookId: String
    let tocRows: [TOCRow]
    let chapterTicks: [Double]
    private(set) var spineIndex = 0
    private(set) var position = Position() {
        didSet { if position != oldValue { Task { await refreshPageBookmarks() } } }
    }
    /// Bookmarks that fall on the current page (the dock's bookmark icon is filled while there are any).
    var pageBookmarks: [String] = []
    private(set) var isReady = false
    var chromeVisible = false {
        didSet { if !chromeVisible { offerQuoteCard = false } }
    }
    var focusStart: Date? {
        didSet {
            if focusStart != nil { offerQuoteCard = false }
        }
    }
    var offerQuoteCard = false
    private static let quoteTipKey = "reader.didDiscoverQuoteCards"

    func toggleControlsFromPage() {
        chromeVisible.toggle()
        offerQuoteCard = chromeVisible && focusStart == nil && isReady && !defaults.bool(forKey: Self.quoteTipKey)
    }

    func markQuoteCardsSeen() {
        defaults.set(true, forKey: Self.quoteTipKey)
    }
    /// The end-of-book page is up (a forward turn ran off the last chapter).
    var showingEnd = false { didSet { if showingEnd != oldValue { syncResponder() } } }
    /// The look-back panel is up: keys and the wheel must not turn the real page under it.
    var lookBackOpen = false { didSet { if lookBackOpen != oldValue { syncResponder() } } }
    /// Arrow keys belong to the end page / look-back panel while it is up, not to the page behind it.
    private func syncResponder() {
        let blocked = showingEnd || lookBackOpen
        webView.window?.makeFirstResponder(blocked ? nil : webView)
    }
    var externalLink: URL?
    var annotations: [Annotation] = [] {
        didSet {
            bookmarks = computeBookmarks()
            highlightsMarkdownCache = nil
        }
    }
    /// Bookmarks in reading order; rebuilt only when `annotations` changes (it was decoded on every page turn).
    private(set) var bookmarks: [Bookmark] = []
    var editingAnnotation: AnnotationEditorState?
    /// iPad: the settled text selection the selection sheet is shown for (set by reader.js, never on Mac).
    var selectionSheet: ReaderSelection?
    /// Time from `open` to the first positioned page.
    private(set) var firstPage: Duration?
    /// Created on first use, so opening a book doesn't allocate a speech synthesizer.
    private(set) var readAloud: ReadAloudController?
    /// Apple Pencil interaction state.
    /// The book's `dc:language`, used to offer the natural (English) Read Aloud voice.
    @ObservationIgnored var bookLanguage: String?
    var pencilColorIndex = UserDefaults.standard.integer(forKey: "ReaderKit.pencilColorIndex")
    var pencilHighlightCount = 0
    var pencilToast: String?
    /// Reversible detour state (External jump / Companion / Highlight / Citation preview).
    var detourState = ReversibleDetourState()
    var pendingSearchFallbackQuery: String?
    var brokenLocatorNotice: String?
    var brokenLocatorSearchTrigger = 0
    var didNavigateInDetour = false

    var settings: ReaderSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(to: defaults)
            schedulePush()
        }
    }
    var systemDark: Bool {
        didSet { if systemDark != oldValue, settings.matchSystem { schedulePush() } }
    }
    var palette: ReaderSettings.Palette { settings.effectivePalette(systemDark: systemDark) }

    @ObservationIgnored let webView: ReaderWebView
    @ObservationIgnored private let saver: PositionSaver
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let lengths: [Int64]
    /// Built once so per-frame work (scrubbing, page turns) is O(1) on a 500+ chapter book:
    /// `starts[i]` = weighted length before spine item i (`Progress.overall`'s weights), `starts.last` = total.
    @ObservationIgnored private let starts: [Int64]
    @ObservationIgnored private let totalBytes: Int64
    @ObservationIgnored private let spineByHref: [String: Int]
    @ObservationIgnored private var pendingLoad: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var expectedURL: URL?
    @ObservationIgnored private var loadingSpine = 0
    @ObservationIgnored private let openedAt = ContinuousClock.now
    @ObservationIgnored private var chaptersTask: Task<[String], Never>?
    @ObservationIgnored private var settingsObserver: (any NSObjectProtocol)?
    /// `tocRows` index of the row that names each spine item (the last row at or before it), for O(1) chapter titles.
    @ObservationIgnored private let tocRowBySpine: [Int?]
    @ObservationIgnored var highlightsMarkdownCache: String?
    /// The page has loaded a chapter, so the next one can replace it in place (no new back-forward entry).
    @ObservationIgnored private var hasPage = false
    /// The first `ready` after opening at a saved position is not a reading move: don't write it back.
    @ObservationIgnored private var restoredFromSaved = false
    @ObservationIgnored private let isComic: Bool
    @ObservationIgnored private var pushing = false
    @ObservationIgnored private var pushAgain = false

    static let world = WKContentWorld.world(name: "quire-reader")
    static let script: String = {
        guard let url = Bundle.module.url(forResource: "reader", withExtension: "js"),
              let js = try? String(contentsOf: url, encoding: .utf8) else { fatalError("reader.js missing from bundle") }
        return js
    }()

    init(library: Library, bookId: String, title: String, authors: String? = nil, coverData: Data? = nil,
         manifest: BookManifest, source: BookSource, rules: WKContentRuleList,
         defaults: UserDefaults = .standard, systemDark: Bool) {
        self.title = title
        self.authors = authors
        self.coverData = coverData
        self.isComic = source.isComic
        self.manifest = manifest
        self.library = library
        self.bookId = bookId
        let lengths = manifest.spine.map(\.length)
        let starts = lengths.reduce(into: [Int64(0)]) { $0.append($0.last! + max($1, 1)) }
        let spineByHref = Dictionary(manifest.spine.enumerated().map { ($1.href, $0) }) { first, _ in first }
        self.lengths = lengths
        self.starts = starts
        self.totalBytes = lengths.reduce(0, +)
        self.spineByHref = spineByHref
        self.defaults = defaults
        self.pencilColorIndex = defaults.integer(forKey: "ReaderKit.pencilColorIndex")
        self.settings = ReaderSettings.load(from: defaults)
        self.systemDark = systemDark
        self.saver = PositionSaver(library: library, bookId: bookId)
        self.tocRows = Self.flatten(manifest.toc, spineByHref: spineByHref)
        self.chapterTicks = Self.chapterTicks(tocRows, starts: starts)
        self.tocRowBySpine = Self.rowsBySpine(tocRows, spineCount: manifest.spine.count)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false // book scripts never run
        config.preferences.isFraudulentWebsiteWarningEnabled = false     // no Safe Browsing lookups
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.setURLSchemeHandler(BookSchemeHandler(source: source), forURLScheme: BookSchemeHandler.scheme)
        config.userContentController.add(rules)
        webView = ReaderWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        webView.allowsLinkPreview = false // previews would fetch the link target
        super.init()
        webView.navigationDelegate = self
        config.userContentController.add(WeakMessageHandler(self), contentWorld: Self.world, name: "reader")
        installScript()
        webView.fetchSelection = { [weak self] in await self?.selection() }
        setupAnnotations()
        // Settings are one global set; a reader open in another window follows the latest change instead of
        // keeping a stale copy that its next tweak would write back over that change.
        settingsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadSettings() }
        }
    }

    isolated deinit { settingsObserver.map(NotificationCenter.default.removeObserver) }

    func reloadSettings() {
        let saved = ReaderSettings.load(from: defaults)
        if saved != settings { settings = saved }
    }

    /// The current text selection, tagged with the chapter it is in.
    func selection() async -> ReaderSelection? {
        guard let json = await call("const s = Reader.selection(); return s && JSON.stringify(s)"),
              var s = try? JSONDecoder().decode(ReaderSelection.self, from: Data(json.utf8)) else { return nil }
        s.spineIndex = spineIndex
        return s
    }

    // MARK: - Network blocking

    private static var ruleList: WKContentRuleList?

    /// Blocks every load except the book scheme and inline data. Compiled once, then served from WebKit's store.
    static func contentRules() async throws -> WKContentRuleList {
        if let ruleList { return ruleList }
        let id = "quire-reader-offline-v1"
        let json = """
            [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
             {"trigger":{"url-filter":"^quire:"},"action":{"type":"ignore-previous-rules"}},
             {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
             {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}},
             {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]
            """
        let store = WKContentRuleListStore.default()!
        let list: WKContentRuleList
        if let cached = try? await store.contentRuleList(forIdentifier: id) {
            list = cached
        } else {
            list = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)!
        }
        ruleList = list
        return list
    }

    // MARK: - Loading & navigation

    /// Opens at the saved position (or consumes a queued `ReaderNavigationBridge` jump request).
    func open(at locator: Locator?) async {
        if let request = ReaderNavigationBridge.shared.consume(for: bookId) {
            await openWithJumpRequest(request, savedLocator: locator)
        } else {
            restoredFromSaved = locator != nil
            if let l = locator {
                await loadTarget(l)
            } else {
                await load(0, .start)
            }
        }
        if firstPage == nil {
            // Keys (arrows, space) are handled by reader.js, which needs the web view focused.
            webView.window?.makeFirstResponder(webView)
            firstPage = ContinuousClock.now - openedAt
            log.info("first page in \(self.firstPage!.formatted(.units(allowed: [.milliseconds])), privacy: .public)")
        }
    }

    func loadTarget(_ l: Locator) async {
        await load(l.spineIndex, l.anchor.map { .anchor($0, fallback: l.progression) } ?? .progression(l.progression))
    }

    private func openWithJumpRequest(_ request: ReaderJumpRequest, savedLocator: Locator?) async {
        let anchorLocator = savedLocator ?? Locator(spineIndex: 0, progression: 0, anchor: nil)
        switch ReversibleDetourState.resolveRequest(request, spineCount: manifest.spine.count) {
        case .locator(let target):
            if request.isDetour {
                detourState.beginDetour(returnLocator: anchorLocator, returnToken: nil, source: .externalJump, label: "Saved Place")
                didNavigateInDetour = true
            }
            restoredFromSaved = true
            await loadTarget(target)
            if target.anchor == nil && target.progression == 0,
               let fallback = request.searchFallback {
                let query = ReversibleDetourState.extractSearchFallbackQuery(from: fallback)
                if query.count >= 2,
                   let s = await call("const s = Reader.find(q, 0); return s && JSON.stringify(s)", ["q": query]) {
                    update(s)
                }
            }
        case .brokenLocator(let query):
            restoredFromSaved = savedLocator != nil
            if let l = savedLocator {
                await loadTarget(l)
            } else {
                await load(0, .start)
            }
            if request.isDetour {
                detourState.beginDetour(
                    returnLocator: anchorLocator,
                    returnToken: nil,
                    source: .externalJump,
                    label: "Saved Place",
                    brokenLocatorFallback: true,
                    searchFallbackQuery: query
                )
            }
            didNavigateInDetour = false
            pendingSearchFallbackQuery = query
            brokenLocatorNotice = ReversibleDetourState.brokenLocatorNotice
            brokenLocatorSearchTrigger &+= 1
        }
    }

    /// Handles a jump request queued while this book is already open.
    func applyJumpRequest(_ request: ReaderJumpRequest) async {
        if request.isDetour && !detourState.isActive {
            await saver.flush()
        }
        let anchorLocator = detourState.returnLocator ?? locator
        let token = detourState.returnToken ?? captureReturnToken()
        switch ReversibleDetourState.resolveRequest(request, spineCount: manifest.spine.count) {
        case .locator(let target):
            if request.isDetour {
                detourState.beginDetour(returnLocator: anchorLocator, returnToken: token, source: .externalJump, label: "Saved Place")
                didNavigateInDetour = true
            }
            restoredFromSaved = true
            await loadTarget(target)
            if target.anchor == nil && target.progression == 0,
               let fallback = request.searchFallback {
                let query = ReversibleDetourState.extractSearchFallbackQuery(from: fallback)
                if query.count >= 2,
                   let s = await call("const s = Reader.find(q, 0); return s && JSON.stringify(s)", ["q": query]) {
                    update(s)
                }
            }
        case .brokenLocator(let query):
            if request.isDetour {
                detourState.beginDetour(
                    returnLocator: anchorLocator,
                    returnToken: token,
                    source: .externalJump,
                    label: "Saved Place",
                    brokenLocatorFallback: true,
                    searchFallbackQuery: query
                )
            }
            didNavigateInDetour = false
            pendingSearchFallbackQuery = query
            brokenLocatorNotice = ReversibleDetourState.brokenLocatorNotice
            brokenLocatorSearchTrigger &+= 1
        }
    }

    func load(_ spine: Int, _ target: Target) async {
        guard manifest.spine.indices.contains(spine) else { return }
        var c = URLComponents()
        c.scheme = BookSchemeHandler.scheme
        c.host = "book"
        c.path = "/" + manifest.spine[spine].href
        switch target {
        case .start: c.queryItems = [.init(name: "p", value: "0")]
        case .end: c.queryItems = [.init(name: "p", value: "-1")]
        case .progression(let f): c.queryItems = [.init(name: "f", value: "\(f)")]
        case .anchor(let a, let f): c.queryItems = [.init(name: "a", value: a), .init(name: "f", value: "\(f)")]
        case .element(let id): c.queryItems = [.init(name: "id", value: id)]
        }
        guard let url = c.url else { return }
        pendingLoad?.resume()
        loadingSpine = spine
        expectedURL = url
        await withCheckedContinuation { cont in
            pendingLoad = cont
            navigate(to: url)
        }
    }

    /// The first chapter is a normal load. After that `location.replace` swaps the page in the same back-forward
    /// entry: `webView.load` pushed one per chapter and WebKit kept every earlier chapter (DOM, decoded images) alive
    /// (+1.3 MB of WebContent memory per chapter). Nothing here uses back/forward: links and footnotes go through `load`.
    private func navigate(to url: URL) {
        let request = URLRequest(url: url)
        guard hasPage else { webView.load(request); return }
        Task {
            do {
                _ = try await webView.callAsyncJavaScript("location.replace(u)", arguments: ["u": url.absoluteString],
                                                          in: nil, contentWorld: Self.world)
            } catch {
                webView.load(request) // no page to run it in (failed first load, crashed process)
            }
        }
    }

    func next() async { await turn(1) }

    func previous() async {
        if showingEnd { showingEnd = false; return }
        await turn(-1)
    }

    private func move(_ dir: Int) async {
        if let s = await call(dir > 0 ? "const s = Reader.next(); return s && JSON.stringify(s)" : "const s = Reader.prev(); return s && JSON.stringify(s)") {
            update(s)
        } else if dir > 0 { await advancePastSpine() } else { await load(spineIndex - 1, .end) }
    }

    /// Past the last chapter there is nothing to load: the end page takes over.
    private func advancePastSpine() async {
        if spineIndex + 1 >= manifest.spine.count { showingEnd = true } else { await load(spineIndex + 1, .start) }
    }

    // MARK: - Page curl

    /// A turn in progress: the web view is covered by `old`, then by the curl from `old` to `new`.
    struct PageCurl: Identifiable {
        let id: UUID
        let old: PlatformImage
        let dir: Int
        var new: PlatformImage?
    }
    private(set) var curl: PageCurl?
    @ObservationIgnored private var curlId: UUID?
    @ObservationIgnored private var curlWatchdog: Task<Void, Never>?

    private var curlWanted: Bool {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        return settings.pageTurn == .curl && isReady && webView.window != nil && !reduce
    }

    /// Clears the overlay (animation finished, failed or timed out). Stale ids are ignored.
    func endCurl(_ id: UUID) {
        guard curlId == id else { return }
        curlId = nil
        curl = nil
        curlWatchdog?.cancel()
    }

    /// Nothing may leave the overlay stuck: 1.5 s after the last step it goes away whatever happened.
    private func armCurlWatchdog(_ id: UUID) {
        curlWatchdog?.cancel()
        curlWatchdog = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { endCurl(id) }
        }
    }

    /// Curl: snapshot, move without sliding (S.slide is off), snapshot again; the view animates between the two.
    private func turn(_ dir: Int) async {
        guard curlId == nil else { return } // ignore turns while one is running
        let atEnd = dir > 0 ? position.page >= position.pages - 1 && spineIndex + 1 >= manifest.spine.count
                            : position.page <= 0 && spineIndex == 0
        guard curlWanted, !atEnd else { await move(dir); return }
        let id = UUID()
        curlId = id
        armCurlWatchdog(id)
        guard let old = try? await webView.takeSnapshot(configuration: nil), curlId == id else {
            endCurl(id)
            await move(dir)
            return
        }
        curl = PageCurl(id: id, old: old, dir: dir)
        await move(dir)
        _ = await call("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); return ''")
        guard curlId == id, let new = try? await webView.takeSnapshot(configuration: nil), curlId == id else { endCurl(id); return }
        curl?.new = new
        armCurlWatchdog(id)
    }

    /// Scrubber: overall progress 0…1.
    func go(toProgress p: Double) async {
        commitDetourAsNewPlace()
        let (spine, f) = Progress.locate(lengths: lengths, progress: p)
        if spine == spineIndex, let s = await call("return JSON.stringify(Reader.goTo({f}))", ["f": f]) { update(s) }
        else { await load(spine, .progression(f)) }
    }

    /// TOC entry or in-book link target: `zip/path.xhtml#fragment`.
    func go(toSpine spine: Int, fragment: String?) async {
        if spine == spineIndex {
            let s = await call("return JSON.stringify(Reader.goTo(id ? {id} : {p: 0}))", ["id": fragment ?? ""])
            if let s { update(s) }
        } else {
            await load(spine, fragment.map { .element($0) } ?? .start)
        }
    }

    /// Plain text of all spine chapters, loaded once per reader session off the main actor.
    func chapterTexts() async -> [String] {
        if let chaptersTask { return await chaptersTask.value }
        let library = library, bookId = bookId
        let task = Task.detached(priority: .userInitiated) { (try? await library.chapterTexts(of: bookId)) ?? [] }
        chaptersTask = task
        return await task.value
    }

    /// Search hit target: jumps to the hit's chapter if needed, highlights the match, and saves position (unless detouring).
    func go(to hit: BookSearch.Hit, query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, manifest.spine.indices.contains(hit.spineIndex) else { return }
        if detourState.isActive {
            didNavigateInDetour = true
            detourState.clearBrokenLocatorFallback()
            brokenLocatorNotice = nil
        }
        if hit.spineIndex != spineIndex {
            await load(hit.spineIndex, .start)
        }
        if let s = await call("const s = Reader.find(q, n); return s && JSON.stringify(s)",
                              ["q": q, "n": hit.occurrence]) {
            update(s)
        }
    }

    /// Jumps back to the pre-detour held position without writing the temporary detour position to `readingState`.
    func returnFromDetour() async {
        guard let target = detourState.restoreSavedPlace() else { return }
        didNavigateInDetour = false
        pendingSearchFallbackQuery = nil
        brokenLocatorNotice = nil
        if locator != target {
            restoredFromSaved = true
            await loadTarget(target)
        }
    }

    /// Explicitly accepts the previewed detour location as the new reading bookmark/position.
    func commitDetourAsNewPlace() {
        guard detourState.isActive else { return }
        detourState.commitDetourAsNewPlace()
        didNavigateInDetour = false
        pendingSearchFallbackQuery = nil
        brokenLocatorNotice = nil
        saver.schedule(locator, progress: progress)
    }

    /// Bookmarks the currently previewed detour passage without overwriting reading progress.
    @discardableResult
    func saveDetourPassageBookmark() async -> Bool {
        guard isReady else { return false }
        let text = position.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let ok = (try? await library.addBookmark(bookId: bookId, locator: locator.json, text: String(text.prefix(80)))) != nil
        await loadAnnotations()
        return ok
    }

    /// Cancels a broken-locator search fallback if the reader dismissed search without jumping.
    func dismissBrokenLocatorFallbackIfUnmoved() {
        guard detourState.brokenLocatorFallback, !didNavigateInDetour else { return }
        _ = detourState.restoreSavedPlace()
        pendingSearchFallbackQuery = nil
        brokenLocatorNotice = nil
    }

    func performDetourLoad(
        spine: Int,
        target: Target,
        source: ReversibleDetourState.Source,
        label: String
    ) async {
        if !detourState.isActive {
            await saver.flush()
        }
        let anchorLocator = detourState.returnLocator ?? locator
        let token = detourState.returnToken ?? captureReturnToken()
        detourState.beginDetour(returnLocator: anchorLocator, returnToken: token, source: source, label: label)
        didNavigateInDetour = true
        restoredFromSaved = true
        await load(spine, target)
    }

    func triggerBrokenLocatorDetour(
        querySource: String?,
        source: ReversibleDetourState.Source,
        label: String
    ) async {
        if !detourState.isActive {
            await saver.flush()
        }
        let anchorLocator = detourState.returnLocator ?? locator
        let token = detourState.returnToken ?? captureReturnToken()
        let query = ReversibleDetourState.extractSearchFallbackQuery(from: querySource)
        detourState.beginDetour(
            returnLocator: anchorLocator,
            returnToken: token,
            source: source,
            label: label,
            brokenLocatorFallback: true,
            searchFallbackQuery: query
        )
        didNavigateInDetour = false
        pendingSearchFallbackQuery = query
        brokenLocatorNotice = ReversibleDetourState.brokenLocatorNotice
        brokenLocatorSearchTrigger &+= 1
    }

    /// Jumps to a Companion citation (`Personal Note` or `Book Passage`) using a reversible detour.
    func jumpToCitation(_ citation: AskEvidenceCitation) async {
        let label = citation.sourceKind == .personalNote ? "Personal Note" : "Book Passage"
        if let target = ReversibleDetourState.resolveLocator(citation.locator, spineCount: manifest.spine.count) {
            let loadKind: Target = target.anchor.map { .anchor($0, fallback: target.progression) } ?? .progression(target.progression)
            await performDetourLoad(spine: target.spineIndex, target: loadKind, source: .companion, label: label)
            if target.anchor == nil && target.progression == 0 {
                let query = ReversibleDetourState.extractSearchFallbackQuery(from: citation.excerpt)
                if query.count >= 2,
                   let s = await call("const s = Reader.find(q, 0); return s && JSON.stringify(s)", ["q": query]) {
                    update(s)
                }
            }
        } else {
            await triggerBrokenLocatorDetour(querySource: citation.excerpt, source: .companion, label: label)
        }
    }

    /// Jumps via reversible detour to a read-so-far mention matching `query` (for Companion Map / Cast).
    func previewPassage(matching query: String, label: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !detourState.isActive {
            await saver.flush()
        }
        let anchorLocator = detourState.returnLocator ?? locator
        let token = detourState.returnToken ?? captureReturnToken()
        let maxSpine = min(anchorLocator.spineIndex, max(0, manifest.spine.count - 1))
        let chapters = await chapterTexts()
        let readPrefix = ReadText.readSoFar(chapters: chapters, spine: maxSpine, progression: anchorLocator.progression)
        let hits = BookSearch.search(trimmed, in: readPrefix)
        if let hit = hits.last ?? hits.first {
            detourState.beginDetour(returnLocator: anchorLocator, returnToken: token, source: .companion, label: label)
            didNavigateInDetour = true
            await go(to: hit, query: trimmed)
        } else {
            await triggerBrokenLocatorDetour(querySource: trimmed, source: .companion, label: label)
        }
    }

    func spineIndex(of path: String) -> Int? { spineByHref[path] }

    // MARK: - Settings

    /// Settings that live outside the page: the next page's injected settings, scrolling, overscroll color.
    private func installScript() {
        webView.underPageBackgroundColor = NSColor(palette.color)
        let ucc = webView.configuration.userContentController
        ucc.removeAllUserScripts()
        let source = "window.__quireSettings = \(settings.scriptJSON(systemDark: systemDark, comic: isComic));\n" + Self.script
        ucc.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world))
    }

    /// Applies the settings now, and again once if they changed meanwhile: holding A+ reflows the page as fast as
    /// it can, instead of queueing one full reflow per step.
    private func schedulePush() {
        if pushing { pushAgain = true; return }
        pushing = true
        Task {
            repeat {
                pushAgain = false
                await pushSettings()
            } while pushAgain
            pushing = false
        }
    }

    /// Applies the current settings to the open page (keeping the position) and to future pages.
    func pushSettings() async {
        installScript()
        guard isReady else { return }
        if let s = await call("return JSON.stringify(Reader.setSettings(JSON.parse(s)))", ["s": settings.scriptJSON(systemDark: systemDark, comic: isComic)]) {
            update(s)
        }
    }

    // MARK: - Position

    /// Same value as `Progress.overall`, from the prefix sums.
    var progress: Double {
        guard starts.indices.contains(spineIndex + 1) else { return 0 }
        let len = Double(starts[spineIndex + 1] - starts[spineIndex])
        return min(1, (Double(starts[spineIndex]) + position.progression * len) / Double(starts.last!))
    }
    var timeLeft: String { timeLeft(at: progress) }
    /// `Progress.timeLeft` only sums the lengths, so the precomputed total stands in for the whole array.
    func timeLeft(at progress: Double) -> String { Progress.timeLeft(lengths: [totalBytes], progress: progress) }
    var currentTOCRow: Int? { tocRow(forSpine: spineIndex) }
    func tocRow(forSpine spine: Int) -> Int? { tocRowBySpine.indices.contains(spine) ? tocRowBySpine[spine] : nil }
    var chapterTitle: String? { currentTOCRow.map { tocRows[$0].title } }
    /// Overall-progress fractions where each top-level chapter starts (the first, at 0, excluded), for scrubber ticks.
    static func chapterTicks(_ rows: [TOCRow], starts: [Int64]) -> [Double] {
        var seen = Set<Int>()
        let total = Double(starts.last ?? 1)
        return rows.filter { $0.depth == 0 }.compactMap(\.spineIndex).filter { seen.insert($0).inserted }
            .map { Double(starts[$0]) / total }.filter { $0 > 0.001 }
    }
    var locator: Locator { Locator(spineIndex: spineIndex, progression: position.progression, anchor: position.anchor) }

    /// Captures an immutable snapshot of the reader's held place once position restoration has settled.
    func captureReturnToken() -> ReturnToken? {
        guard isReady else { return nil }
        return ReturnToken(
            bookId: bookId,
            spineIndex: spineIndex,
            progression: position.progression,
            anchor: position.anchor,
            progress: progress,
            chapterTitle: chapterTitle,
            chapterCount: manifest.spine.count
        )
    }

    func flush() async { await saver.flush() }

    func makeReadAloud() -> ReadAloudController {
        if let readAloud { return readAloud }
        let controller = ReadAloudController(defaults: defaults)
        controller.configureNowPlaying(ReadAloudNowPlayingMetadata(title: title, subtitle: authors, coverImageData: coverData))
        controller.attach(to: self)
        readAloud = controller
        return controller
    }

    private func scheduleProgressSaveIfAllowed() {
        guard !detourState.shouldSuppressProgressWrites else { return }
        saver.schedule(locator, progress: progress)
    }

    private func update(_ json: String) {
        guard let s = try? JSONDecoder().decode(Position.self, from: Data(json.utf8)) else { return }
        position = s
        scheduleProgressSaveIfAllowed()
    }

    // MARK: - JS bridge

    /// Runs `body` as an async function in the reader's content world; returns its string result (nil for null/errors).
    func call(_ body: String, _ args: [String: Any] = [:]) async -> String? {
        do {
            return try await webView.callAsyncJavaScript(body, arguments: args, in: nil, contentWorld: Self.world) as? String
        } catch {
            log.error("js: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private struct Message: Decodable {
        var type: String
        var state: Position?
        var dir: Int?
        var href: String?
        var dy: Double?
        var h: Double?
        var id: String?
    }

    fileprivate func receive(_ body: String) {
        guard let m = try? JSONDecoder().decode(Message.self, from: Data(body.utf8)) else { return }
        switch m.type {
        case "ready":
            // Ignore a late message from a page that a newer load replaced.
            guard let s = m.state, s.path == expectedURL?.path(percentEncoded: true) || s.path == expectedURL?.path() else { return }
            spineIndex = loadingSpine
            position = s
            isReady = true
            hasPage = true
            if restoredFromSaved { restoredFromSaved = false } else { scheduleProgressSaveIfAllowed() }
            pendingLoad?.resume()
            pendingLoad = nil
            Task { await paintAnnotations() }
        case "state":
            if let s = m.state {
                position = s
                scheduleProgressSaveIfAllowed()
            }
        case "turn":
            Task { if m.dir ?? 1 > 0 { await next() } else { await previous() } }
        case "edge":
            Task { if m.dir ?? 1 > 0 { await advancePastSpine() } else { await load(spineIndex - 1, .end) } }
        case "tap":
            toggleControlsFromPage()
        case "link":
            if let href = m.href, href.count < 4096, let url = URL(string: href) { follow(url) }
        case "brightness": break
        case "annotation":
            if let id = m.id { openAnnotation(id: id) }
        case "pencilHighlight":
            if var s = SelectionEvent.decode(body) {
                s.spineIndex = spineIndex
                Task { await pencilHighlight(s) }
            }
        case "select": break
        default: break
        }
    }

    // MARK: - Brightness (iPad)


    // MARK: - WKNavigationDelegate

    /// A link the user activated: book links navigate in the reader, web links wait for confirmation.
    func follow(_ url: URL) {
        if url.scheme == BookSchemeHandler.scheme {
            if let path = BookSchemeHandler.zipPath(url), let spine = spineIndex(of: path) {
                // Plain in-book links (contents pages, footnotes) move the reading place like a page turn.
                // A detour here would stop position saving until the user tapped the return pill.
                Task { await go(toSpine: spine, fragment: url.fragment) }
            }
        } else if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            externalLink = url
        }
    }

    /// Second line of defence (links are already intercepted in reader.js): only our own loads and book iframes pass.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, url.scheme == BookSchemeHandler.scheme else { return .cancel }
        if let frame = action.targetFrame, !frame.isMainFrame { return .allow }
        return url == expectedURL ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        loadFailed(error)
    }

    private func loadFailed(_ error: any Error) {
        if (error as? URLError)?.code == .cancelled || (error as NSError).code == NSURLErrorCancelled { return }
        log.error("load failed: \(error.localizedDescription, privacy: .public)")
        isReady = true
        pendingLoad?.resume()
        pendingLoad = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        hasPage = false
        let l = locator
        Task { await load(l.spineIndex, l.anchor.map { .anchor($0, fallback: l.progression) } ?? .progression(l.progression)) }
    }

    // MARK: - TOC

    /// For each spine item, the id of the last TOC row whose chapter starts at or before it. Walking the rows
    /// backwards, each claims the spine items from its own index up to the next claimed one: O(rows + spine).
    static func rowsBySpine(_ rows: [TOCRow], spineCount: Int) -> [Int?] {
        var out = [Int?](repeating: nil, count: spineCount)
        var claimed = spineCount
        for row in rows.reversed() {
            guard let s = row.spineIndex, s >= 0, s < claimed else { continue }
            for i in s..<claimed { out[i] = row.id }
            claimed = s
        }
        return out
    }

    private static func flatten(_ toc: [BookManifest.TOCEntry], spineByHref: [String: Int]) -> [TOCRow] {
        var rows: [TOCRow] = []
        func walk(_ entries: [BookManifest.TOCEntry], _ depth: Int) {
            for e in entries {
                let parts = e.href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                let path = parts.first.map(String.init) ?? ""
                rows.append(TOCRow(id: rows.count, title: e.title.trimmingCharacters(in: .whitespacesAndNewlines),
                                   depth: depth, spineIndex: spineByHref[path],
                                   fragment: parts.count == 2 ? String(parts[1]) : nil))
                walk(e.children, depth + 1)
            }
        }
        walk(toc, 0)
        return rows
    }
}
