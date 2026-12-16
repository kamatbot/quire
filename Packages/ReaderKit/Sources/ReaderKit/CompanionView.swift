// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AppKit
import LibraryCore
import SwiftUI

/// State of the reading companion for one open book. Owned by the reader view; the selection menu, the toolbar
/// button and the side panel share it.
@MainActor @Observable
final class CompanionModel {
    /// UserDefaults key of the Auto Intelligence choice: absent until the reader is asked, then true or false.
    static let autoKey = "ReaderKit.autoIntelligence"

    var isPresented = false {
        // Load the prepared recap on open, not on the panel's first appear: that comes before the saved position is restored.
        didSet { if isPresented, !oldValue { ready = false; Task { await loadPrepared() } } }
    }
    /// Auto Intelligence prepared something new since the panel was last opened (the dock's gentle cue).
    private(set) var ready = false
    var question = ""
    /// The conversation for this open session (in memory only), oldest first.
    private(set) var entries: [Entry] = []
    private(set) var status: String?
    private(set) var isWorking = false
    /// Bumped each time a run completes with text (success haptic).
    private(set) var completions = 0
    /// X-Ray cards (Characters & Lore), and whether they're being found (their progress shows in their section).
    private(set) var lore: [XRayCard] = []
    private(set) var findingLore = false
    /// Saved portraits of the cards, by card name, and the card whose look is being worked out.
    private(set) var portraits: [String: URL] = [:]
    private(set) var drawingPortrait: String?
    /// Why the last Gemini portrait failed, shown under the Card file.
    private(set) var portraitError: String?
    /// What the cast sheet is doing ("Describing Mara…", "Painting the cast…"); nil when idle.
    private(set) var castStatus: String?
    /// Places found for the world map, whether it's showing, and whether they're being found.
    private(set) var places: [MapPlace] = []
    var showingMap = false
    var showingCast = false
    var showingWorldGallery = false
    var showingTrailerStudio = false
    var sceneComposerTarget: SceneComposerTarget?
    private(set) var clearedWorldAssets: [WorldVisualAsset] = []
    private(set) var findingPlaces = false
    /// Bumped by each run that adds an entry, so the panel can scroll to it.
    private(set) var runs = 0
    /// Earlier volumes of this book's series in the library; nil hides "Previously in".
    private(set) var previous: (series: String, volumes: [BookSummary], missing: [Int])?
    /// Local "Ask Book (No Spoilers)" state powered by `Library.askLibrary`.
    var askBookQuery = ""
    private(set) var askBookAnswer: AskLibraryAnswer?
    private(set) var isAskingBook = false
    private(set) var askBookError: String?

    @ObservationIgnored private weak var reader: EPUBReaderModel?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var seriesLoaded = false
    @ObservationIgnored private var currentId: UUID?

    /// One turn of the thread. `quote` is the selected passage (Who Is This? / Explain); `note` a read-only line.
    struct Entry: Identifiable, Equatable {
        enum Kind { case catchUp, ask, whoIs, explain, series, lore }
        let id = UUID()
        let kind: Kind
        var title: String
        var quote: String?
        var note: String?
        var text = ""
        var isStreaming = true
        /// "as of page 42" / "as of 12%": where the reader was when this was written.
        var asOf = ""
    }

    /// The Ask chips. Each runs its own flow: as keyword questions they're nearly all stopwords and found nothing.
    enum Suggestion: String, CaseIterable {
        case whatJustHappened = "What just happened?"
        case recapChapter = "Recap this chapter"
    }

    var chapterTitle: String? { reader?.chapterTitle }
    var bookTitle: String { reader?.title ?? "" }
    var bookId: String { reader?.bookId ?? "" }
    var library: Library? { reader?.library }
    var currentSpineIndex: Int { reader?.spineIndex ?? 0 }
    var currentLocatorJSON: String { reader?.locator.json ?? "{}" }
    var boundaryLabel: String {
        WorldGalleryFormatter.boundaryLabel(chapterIndex: currentSpineIndex, progress: progress)
    }
    /// Overall progress through the book, 0...1.
    var progress: Double { reader?.progress ?? 0 }
    var isDetouring: Bool { reader?.detourState.isActive == true }
    var detourLabel: String? { reader?.detourState.label }
    /// The current page (1-based, within the chapter, as the pane's "resume page"); nil in scroll layout.
    var page: Int? {
        guard let reader, reader.settings.pageLayout != .scroll else { return nil }
        return reader.position.page + 1
    }

    nonisolated static func asOf(page: Int?, progress: Double) -> String {
        page.map { "as of page \($0)" } ?? "as of \(Int((min(max(progress, 0), 1) * 100).rounded()))%"
    }

    /// Binds to the reader, adds "Who Is This?" and "Explain" to its selection menu (once).
    func attach(_ reader: EPUBReaderModel) {
        guard self.reader == nil else { return }
        self.reader = reader
        reader.webView.selectionActions += [
            SelectionAction(title: "Who Is This?", systemImage: "person.crop.circle.badge.questionmark") { [weak self] s in self?.whoIs(s.text) },
            SelectionAction(title: "Explain", systemImage: "text.magnifyingglass") { [weak self] s in self?.explain(s.text) },
        ]
    }

    /// Looks up earlier volumes of this book's series (once). Runs when the panel opens, not with the reader: most
    /// readers never open the companion, and the two queries were pure overhead for them.
    func loadSeries() {
        guard !seriesLoaded, let reader else { return }
        seriesLoaded = true
        Task { [library = reader.library, bookId = reader.bookId] in
            guard let m = try? await library.metadata(of: bookId), let series = m.series, let index = m.seriesIndex,
                  let books = try? await library.books(BookQuery(filter: .series(series)), limit: 1000) else { return }
            let earlier = Companion.earlierVolumes(of: bookId, series: series, index: index, in: books)
            if !earlier.volumes.isEmpty { previous = (series, earlier.volumes, earlier.missing) }
        }
    }

    func catchMeUp() {
        run(.catchUp, "Catch Me Up") { companion, status, text in
            let labels = self.reader.map { r in r.manifest.spine.indices.map { i in r.tocRows.last { ($0.spineIndex ?? .max) <= i }?.title ?? "Chapter \(i + 1)" } } ?? []
            try await companion.storySoFar(read: await self.readSoFar(), labels: labels, status: status, text: text)
        }
    }

    /// A chip (`suggestion`) or the typed question. Chip labels route to their own flow, typed or tapped.
    func ask(_ suggestion: String? = nil) {
        let q = (suggestion ?? question).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if suggestion == nil { question = "" }
        switch Suggestion(rawValue: q) {
        case .whatJustHappened?:
            run(.ask, q) { companion, _, text in try await companion.whatJustHappened(read: await self.readSoFar(), text: text) }
        case .recapChapter?:
            run(.ask, q) { companion, status, text in try await companion.chapterRecap(read: await self.readSoFar(), status: status, text: text) }
        case nil:
            run(.ask, q) { companion, _, text in try await companion.answer(q, read: await self.readSoFar(), text: text) }
        }
    }

    func whoIs(_ selection: String, title: String = "Who is this?") {
        let name = String(selection.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !name.isEmpty else { return }
        isPresented = true
        run(.whoIs, title, quote: name) { companion, _, text in try await companion.whoIs(name, read: await self.readSoFar(), text: text) }
    }

    func explain(_ selection: String) {
        let passage = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = passage.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return }
        isPresented = true
        run(.explain, "Explain", quote: words.count > 60 ? words.prefix(60).joined(separator: " ") + "…" : passage) { companion, _, text in
            try await companion.explain(passage, read: await self.readSoFar(), text: text)
        }
    }

    /// X-Ray of the names so far; cards appear one by one.
    func findLore() {
        guard let spine = reader?.spineIndex else { return }
        lore = []
        run(nil, lore: true) { companion, status, text in
            try await companion.xRay(read: await self.readSoFar(), spine: spine, status: status) { card in
                if !Task.isCancelled { self.lore.append(card) }
            }
            self.portraits = await companion.portraits(self.lore.map(\.name))
            if self.lore.isEmpty { text("No characters or places stand out yet in what you've read.") }
        }
    }

    /// Places named so far, as they're found; empty result or error says so in the thread.
    func drawMap(refresh: Bool = false) {
        guard let spine = reader?.spineIndex else { return }
        places = []
        run(nil, places: true) { companion, status, text in
            try await companion.worldMap(read: await self.readSoFar(), spine: spine, refresh: refresh, status: status) { place in
                if !Task.isCancelled { self.places.append(place) }
            }
            if self.places.isEmpty { text("No places stand out yet in what you've read.") }
        }
    }

    /// Shows the cards cached for where the reader is, if any (panel opened). The file is read off the main actor.
    func loadCachedLore() {
        guard !findingLore, let reader else { return }
        let companion = Companion(bookId: reader.bookId), spine = reader.spineIndex
        Task {
            if let cached = await companion.cachedXRay(spine: spine), !findingLore {
                lore = cached
                portraits = await companion.portraits(cached.map(\.name))
            }
        }
    }

    // MARK: Auto Intelligence

    /// Shows the Story So Far that Auto Intelligence wrote for this chapter, unless a recap is already in the thread.
    /// True when there is one to show.
    @discardableResult
    func loadPrepared() async -> Bool {
        guard let reader, !entries.contains(where: { $0.kind == .catchUp }) else { return false }
        guard let r = await Companion(bookId: reader.bookId).preparedRecap(spine: reader.spineIndex),
              !isWorking, !entries.contains(where: { $0.kind == .catchUp }) else { return false }
        var e = Entry(kind: .catchUp, title: "Catch Me Up")
        e.text = r.text
        e.isStreaming = false
        e.asOf = r.asOf
        entries.insert(e, at: 0)
        return true
    }

    /// Background pass for where the reader is: Story So Far, Card file, then the map.
    /// Each step is cached, so a pass that finds everything done costs almost nothing. Cancelled with the caller's
    /// task (the reader moves on, opens the panel or runs a tool); what finished stays cached. Sets `ready` when it
    /// made something new.
    func prepare() async {
        guard let reader, !isPresented, !isWorking, Companion.unavailableReason == nil, !Companion.powerLimited else { return }
        let companion = Companion(bookId: reader.bookId), spine = reader.spineIndex
        let asOf = Self.asOf(page: page, progress: progress)
        let read = await readSoFar()
        guard read.contains(where: Companion.hasStory) else { return }
        var made = false
        var candidates: [String]? // computed once, off the main actor, for whichever of X-Ray and the map runs first
        do {
            if await companion.preparedRecap(spine: spine) == nil {
                let labels = reader.manifest.spine.indices.map { i in reader.tocRows.last { ($0.spineIndex ?? .max) <= i }?.title ?? "Chapter \(i + 1)" }
                let box = TextBox()
                try await companion.storySoFar(read: read, labels: labels, status: { _ in }, text: { box.text = $0 })
                try Task.checkCancellation()
                if !box.text.isEmpty {
                    await companion.savePreparedRecap(.init(text: box.text, asOf: asOf), spine: spine)
                    made = true
                }
            }
            if await companion.cachedXRay(spine: spine) == nil {
                if candidates == nil { candidates = await companion.candidates(in: read) }
                try await companion.xRay(read: read, spine: spine, candidates: candidates, guarded: true, status: { _ in }, card: { _ in })
                if await companion.cachedXRay(spine: spine) != nil { made = true }
            }
            if !(await companion.hasMap(spine: spine)) {
                if candidates == nil { candidates = await companion.candidates(in: read) }
                try await companion.worldMap(read: read, spine: spine, refresh: false, candidates: candidates, guarded: true, status: { _ in }, place: { _ in })
                if await companion.hasMap(spine: spine) { made = true }
            }
        } catch {
            // Cancelled or the model failed: keep what's cached, try again on the next pass.
        }
        if made, !Task.isCancelled, !isPresented { ready = true }
    }

    /// Collects streamed text on the main actor.
    @MainActor private final class TextBox { var text = "" }

    /// Draws `card`'s portrait with Gemini: the look from what's been read then the image.
    func drawWithGemini(_ card: XRayCard, key: String) async {
        guard let reader, drawingPortrait == nil, castStatus == nil else { return }
        drawingPortrait = card.name
        portraitError = nil
        defer { drawingPortrait = nil }
        let companion = Companion(bookId: reader.bookId)
        let threshold = progress
        let spine = reader.spineIndex
        let locatorJSON = reader.locator.json
        do {
            // The on-device look can fail (model busy or unavailable): the card's own words still describe them.
            let read = await readSoFar()
            let look = (try? await companion.portraitLook(card, read: read)) ?? "\(card.role). \(card.summary)"
            try await companion.drawWithGemini(look, role: card.role, name: card.name, key: key)
            portraits[card.name] = nil // same file URL on a redraw: drop the old image so the card loads the new one
            portraits = await companion.portraits(lore.map(\.name))
            if let url = portraits[card.name] {
                await recordPortraitInWorldArchive(
                    card: card,
                    fileURL: url,
                    threshold: threshold,
                    chapterIndex: spine,
                    locatorJSON: locatorJSON
                )
            }
        } catch {
            portraitError = "Couldn't draw \(card.name): \(error.localizedDescription)"
        }
    }

    /// The first six people in the Card file, painted together on one Gemini sheet and cut apart onto their cards.
    func drawCast(key: String) async {
        guard let reader, drawingPortrait == nil, castStatus == nil else { return }
        let people = lore.filter(Companion.isPerson), missing = people.filter { portraits[$0.name] == nil }
        let cast = Array((missing.isEmpty ? people : missing).prefix(Companion.castSize)) // the next six without portraits, else redraw the first six
        guard !cast.isEmpty else { return }
        portraitError = nil
        defer { castStatus = nil }
        let companion = Companion(bookId: reader.bookId)
        let threshold = progress
        let spine = reader.spineIndex
        let locatorJSON = reader.locator.json
        let read = await readSoFar()
        var looks: [(role: String, look: String)] = []
        for card in cast {
            castStatus = "Describing \(card.name)…"
            looks.append((card.role, (try? await companion.portraitLook(card, read: read)) ?? "\(card.role). \(card.summary)"))
        }
        castStatus = "Painting the cast…"
        do {
            try await companion.drawCast(looks, names: cast.map(\.name), key: key)
            for c in cast { portraits[c.name] = nil } // same file URLs on a redraw: drop the old images
            portraits = await companion.portraits(lore.map(\.name))
            for card in cast {
                if let url = portraits[card.name] {
                    await recordPortraitInWorldArchive(
                        card: card,
                        fileURL: url,
                        threshold: threshold,
                        chapterIndex: spine,
                        locatorJSON: locatorJSON
                    )
                }
            }
        } catch {
            portraitError = "Couldn't draw the cast: \(error.localizedDescription)"
        }
    }

    func currentEditionHash() async -> String {
        guard let reader else { return bookId }
        let url = try? await reader.library.fileURL(of: reader.bookId)
        return url?.deletingPathExtension().lastPathComponent ?? reader.bookId
    }

    func refreshClearedWorldAssets() async {
        guard let reader else { return }
        if let snap = try? await reader.library.worldCollectionSnapshot(bookId: reader.bookId) {
            clearedWorldAssets = snap.assets.filter { $0.clearedForExport && !$0.isArchived }
        }
    }

    func openSceneComposer(
        entryKey: String? = nil,
        kind: WorldAssetKind = .scene,
        title: String? = nil,
        summary: String? = nil
    ) {
        guard let reader else { return }
        let resolvedTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(reader.title) — Chapter \(reader.spineIndex + 1)"
        let resolvedKey = entryKey ?? SceneComposerService.entryKey(for: resolvedTitle)
        let spine = reader.spineIndex
        let threshold = progress
        let locatorJSON = reader.locator.json
        let aspect = kind == .portrait ? "1:1" : "4:3"
        Task {
            await refreshClearedWorldAssets()
            let hash = await currentEditionHash()
            sceneComposerTarget = SceneComposerTarget(
                bookId: reader.bookId,
                bookTitle: reader.title,
                entryKey: resolvedKey,
                kind: kind,
                title: resolvedTitle,
                subjectSummary: summary,
                chapterIndex: spine,
                spoilerThreshold: threshold,
                editionHash: hash,
                sourceLocatorJSON: locatorJSON,
                initialCaption: summary,
                defaultAspect: aspect
            )
        }
    }

    private func recordPortraitInWorldArchive(
        card: XRayCard,
        fileURL: URL,
        threshold: Double,
        chapterIndex: Int,
        locatorJSON: String
    ) async {
        guard let reader, let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return }
        let hash = await currentEditionHash()
        let ext = fileURL.pathExtension.isEmpty ? "jpg" : fileURL.pathExtension
        _ = try? await Companion(bookId: reader.bookId).recordWorldAsset(
            library: reader.library,
            entryKey: card.name,
            kind: .portrait,
            title: card.name,
            editionHash: hash,
            sourceLocatorJSON: locatorJSON,
            spoilerThreshold: threshold,
            chapterIndex: chapterIndex,
            imageData: data,
            fileExtension: ext,
            caption: card.summary
        )
        await refreshClearedWorldAssets()
    }

    func recordMapInWorldArchive(title: String, data: Data, ext: String) async {
        guard let reader, !data.isEmpty else { return }
        let hash = await currentEditionHash()
        _ = try? await Companion(bookId: reader.bookId).recordWorldAsset(
            library: reader.library,
            entryKey: "world-map",
            kind: .map,
            title: title.isEmpty ? "World Map" : title,
            editionHash: hash,
            sourceLocatorJSON: reader.locator.json,
            spoilerThreshold: progress,
            chapterIndex: reader.spineIndex,
            imageData: data,
            fileExtension: ext,
            caption: "Atlas view \(boundaryLabel)"
        )
        await refreshClearedWorldAssets()
    }

    /// Recap of the earlier volumes, each summarised whole (cached per book); nothing from this book.
    func previouslyInSeries() {
        guard let p = previous, let library = reader?.library else { return }
        run(.series, "Previously in \(p.series)", note: Self.missingNote(p.missing)) { companion, status, text in
            var books: [(title: String, summary: String)] = []
            for (k, v) in p.volumes.enumerated() {
                let volume = Companion(bookId: v.id)
                if let summary = await volume.cachedBookSummary() { // summarised before: don't open the book
                    books.append((v.title, summary))
                    continue
                }
                let chapters = try await library.chapterTexts(of: v.id)
                guard !chapters.isEmpty else {
                    self.appendNote("\(v.title) isn't on this device, so the recap skips it.")
                    continue
                }
                let title = v.title, count = p.volumes.count
                let summary = try await volume.bookSummary(chapters: chapters, progress: {
                    status("Reading \(title) (\(k + 1) of \(count)) · chapter \($0) of \($1)…")
                }, status: { _ in })
                books.append((v.title, summary))
            }
            try await companion.seriesRecap(series: p.series, books: books, status: status, text: text)
        }
    }

    /// "Book 2 isn't in your library…" for whole-number volumes missing before this one.
    nonisolated static func missingNote(_ missing: [Int]) -> String? {
        guard !missing.isEmpty else { return nil }
        let list = missing.map(String.init).formatted(.list(type: .and))
        return missing.count == 1 ? "Book \(list) isn't in your library, so the recap skips it."
            : "Books \(list) aren't in your library, so the recap skips them."
    }

    /// Local spoiler-free Q&A over what has been read so far and the user's personal notes.
    func askBook(_ query: String? = nil) async {
        let q = (query ?? askBookQuery).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let reader else { return }
        if query == nil { askBookQuery = "" }
        isAskingBook = true
        askBookError = nil
        defer { isAskingBook = false }
        do {
            if !reader.detourState.isActive {
                await reader.flush()
            }
            askBookAnswer = try await reader.library.askLibrary(question: q, bookIds: [reader.bookId])
        } catch is CancellationError {
        } catch {
            askBookError = error.localizedDescription
        }
    }

    /// Jumps to a grounded citation using a reversible detour and closes the companion back to reading.
    func previewCitation(_ citation: AskEvidenceCitation) async {
        guard let reader else { return }
        await reader.jumpToCitation(citation)
        showingMap = false
        showingCast = false
        isPresented = false
    }

    /// Jumps via reversible detour to a read-so-far passage matching `query` (used by Map / Cast).
    func previewPassage(matching query: String, label: String) async {
        guard let reader else { return }
        await reader.previewPassage(matching: query, label: label)
        showingMap = false
        showingCast = false
        isPresented = false
    }

    func returnFromDetour() async {
        await reader?.returnFromDetour()
    }

    func savePassageAndReturn() async {
        guard let reader else { return }
        _ = await reader.saveDetourPassageBookmark()
        await reader.returnFromDetour()
    }

    /// The panel closed: stop generating.
    func cancel() {
        task?.cancel()
        task = nil
        isWorking = false
        findingLore = false
        findingPlaces = false
        status = nil
        finishStreaming()
    }

    /// Chapters read so far in this book, cut at the current position. Uses the reader's cached chapter text.
    private func readSoFar() async -> [String] {
        guard let reader else { return [] }
        let spine = reader.spineIndex, progression = reader.position.progression
        return ReadText.readSoFar(chapters: await reader.chapterTexts(), spine: spine, progression: progression)
    }

    /// Appends a streaming entry (ending any earlier one) and makes it the target of `setText`.
    @discardableResult
    func begin(_ kind: Entry.Kind, _ title: String, quote: String? = nil, note: String? = nil) -> UUID {
        finishStreaming()
        var entry = Entry(kind: kind, title: title, quote: quote, note: note)
        entry.asOf = Self.asOf(page: page, progress: progress)
        entries.append(entry)
        currentId = entry.id
        runs += 1
        return entry.id
    }

    /// Ends streaming on every entry; one that never got text is dropped.
    private func finishStreaming() {
        for i in entries.indices { entries[i].isStreaming = false }
        entries.removeAll { $0.text.isEmpty }
        currentId = nil
    }

    func setText(_ s: String) {
        if currentId == nil { begin(.lore, "Characters & Lore") }
        if let i = entries.firstIndex(where: { $0.id == currentId }) { entries[i].text = s }
    }

    private func appendNote(_ s: String) {
        if let i = entries.firstIndex(where: { $0.id == currentId }) {
            entries[i].note = [entries[i].note, s].compactMap { $0 }.joined(separator: " ")
        }
    }

    /// One task at a time. `kind` nil (X-Ray) adds no entry unless something is said (empty result, error).
    private func run(_ kind: Entry.Kind?, _ title: String = "", quote: String? = nil, note: String? = nil, lore: Bool = false, places: Bool = false,
                     _ work: @escaping @MainActor (Companion, @escaping @MainActor @Sendable (String) -> Void,
                                                   @escaping @MainActor @Sendable (String) -> Void) async throws -> Void) {
        guard let reader else { return }
        task?.cancel()
        finishStreaming()
        if let kind { begin(kind, title, quote: quote, note: note) }
        if let reason = Companion.unavailableReason {
            status = nil; isWorking = false; findingLore = false; findingPlaces = false
            setText(reason)
            finishStreaming()
            return
        }
        isWorking = true
        findingLore = lore
        findingPlaces = places
        status = "Reading…"
        let companion = Companion(bookId: reader.bookId)
        task = Task {
            do {
                // A replaced run's work finishes off-main; drop its late updates.
                try await work(companion, { s in if !Task.isCancelled { self.status = s } },
                               { s in if !Task.isCancelled { self.status = nil; self.setText(s) } })
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { setText(Companion.message(for: error)) }
            }
            if !Task.isCancelled {
                if currentId != nil { completions += 1 }
                isWorking = false; findingLore = false; findingPlaces = false; status = nil
                finishStreaming()
            }
        }
    }
}

/// The reading companion as a floating card over the page, styled like the look-back panel: on the right on the
/// Mac, at the bottom on iPad (thumb reach). The page stays readable and clickable beside it. Put it in the reader's
/// ZStack, next to the look-back panel, so it is laid out inside the window.
struct FloatingCompanion: View {
    let companion: CompanionModel
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if companion.isPresented {
                CompanionPanel(companion: companion, palette: palette, typeface: typeface)
                    .floatingPanelFrame()
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .scale(scale: 0.96, anchor: .trailing)).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: companion.isPresented)
    }
}

/// Toolbar button that shows and hides the companion panel; tinted while it's open.
struct CompanionButton: View {
    let companion: CompanionModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { companion.isPresented.toggle() } label: {
            Image(systemName: "note.text")
                // Auto Intelligence finished: one soft bounce and a small dot until the panel opens.
                .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion ? false : companion.ready)
                .overlay(alignment: .topTrailing) {
                    if companion.ready {
                        Circle().fill(Color.accentColor).frame(width: 7, height: 7).offset(x: 5, y: -3)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.6), value: companion.ready)
                .frame(width: 44, height: 44)
        }
        .foregroundStyle(companion.isPresented ? Color.accentColor : .primary)
        .accessibilityLabel(companion.ready ? "Reading companion, ready" : "Reading companion")
        .accessibilityAddTraits(companion.isPresented ? .isSelected : [])
    }
}

/// The companion's card: the look-back panel's paper, hairline, shadow and copper accent, with its header row.
private struct CompanionPanel: View {
    let companion: CompanionModel
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface

    private var paperSurface: Color {
        Color(hex: ReaderSettings.Palette.mix(palette.background, palette.foreground, palette.isDark ? 0.12 : 0.06))
    }
    private var hairline: Color { palette.ink.opacity(palette.isDark ? 0.16 : 0.12) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(paperSurface)
                    .frame(width: 34, height: 48) // the look-back cover's size, so the two headers line up
                    .overlay { Image(systemName: "sparkles").font(.subheadline).foregroundStyle(LookBackRibbonGlyph.copper) }
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(hairline, lineWidth: 0.5))
                    .accessibilityHidden(true)
                Text("Reading Companion").font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Button { companion.isPresented = false } label: { // no Escape shortcut: the reader's close button owns it
                    Image(systemName: "xmark").font(.subheadline.weight(.semibold)).frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .background(paperSurface, in: .circle)
                .accessibilityLabel("Close Reading Companion")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            Divider().overlay(hairline)
            CompanionView(companion: companion, palette: palette, typeface: typeface)
                .padding(.top, 16)
        }
        .background(palette.color)
        .foregroundStyle(palette.ink)
        .tint(LookBackRibbonGlyph.copper)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(hairline, lineWidth: 1))
        .shadow(color: .black.opacity(palette.isDark ? 0.5 : 0.2), radius: 24, y: 10)
        // The panel sits on the reader's paper, not the system background: follow the paper's lightness.
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }
}

/// The companion as a few paper widgets on the reader's page: a header, the story so far, a card file, margin notes,
/// footnotes and a series flap. The tool tray is pinned at the bottom (thumb reach).
struct CompanionView: View {
    @Bindable var companion: CompanionModel
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface
    @FocusState private var asking: Bool
    @State private var openCard: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let suggestions = CompanionModel.Suggestion.allCases.map(\.rawValue)

    private var entries: [CompanionModel.Entry] { companion.entries }
    private func of(_ kind: CompanionModel.Entry.Kind) -> [CompanionModel.Entry] { entries.filter { $0.kind == kind } }
    private func status(_ e: CompanionModel.Entry) -> String? { e.isStreaming && !companion.findingLore ? companion.status : nil }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    header
                    if companion.isDetouring { detourCue }
                    askBookSection
                    if entries.isEmpty && companion.lore.isEmpty && !companion.findingLore && companion.askBookAnswer == nil { empty }
                    story.id("story")
                    cards.id("cards")
                    ForEach(of(.explain)) { e in
                        MarginNote(entry: e, status: status(e), palette: palette, typeface: typeface).id(e.id)
                            .transition(.opacity.combined(with: .offset(y: 10)))
                    }
                    ForEach(Array(of(.ask).enumerated()), id: \.element.id) { n, e in
                        Footnote(number: n + 1, entry: e, status: status(e), palette: palette, typeface: typeface).id(e.id)
                            .transition(.opacity.combined(with: .offset(y: 10)))
                    }
                    ForEach(of(.series)) { e in
                        SeriesFlap(entry: e, status: status(e), palette: palette, typeface: typeface).id(e.id)
                            .transition(.opacity.combined(with: .offset(y: 10)))
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: entries.map(\.id))
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .onChange(of: companion.runs) {
                guard let last = entries.last else { return }
                let target: AnyHashable = switch last.kind {
                case .catchUp: "story"
                case .whoIs, .lore: "cards"
                default: last.id
                }
                if last.kind == .whoIs { openCard = last.id.uuidString }
                withAnimation { proxy.scrollTo(target, anchor: .top) }
            }
            .onChange(of: companion.findingLore) { if companion.findingLore { withAnimation { proxy.scrollTo("cards", anchor: .top) } } }
        }
        .background { palette.color.ignoresSafeArea() }
        .foregroundStyle(palette.ink)
        .safeAreaInset(edge: .bottom, spacing: 0) { tray }
        .sensoryFeedback(.success, trigger: companion.completions)
        .onAppear { companion.loadCachedLore(); companion.loadSeries() }
        .onDisappear {
            if !companion.showingMap, !companion.showingCast, !companion.showingWorldGallery,
               !companion.showingTrailerStudio, companion.sceneComposerTarget == nil {
                companion.cancel()
            }
        } // a full-screen map, cast, or world sheet covers the panel
        .sheet(isPresented: $companion.showingCast) {
            CastView(companion: companion, palette: palette, typeface: typeface).frame(minWidth: 900, minHeight: 700)
        }
        .sheet(isPresented: $companion.showingMap) {
            WorldMapView(companion: companion, typeface: typeface).frame(minWidth: 900, minHeight: 700)
        }
        .sheet(isPresented: $companion.showingWorldGallery) {
            if let library = companion.library {
                BookWorldGalleryView(library: library, bookId: companion.bookId, title: companion.bookTitle)
            }
        }
        .sheet(isPresented: $companion.showingTrailerStudio) {
            if let library = companion.library {
                BookTrailerStudioView(library: library, bookId: companion.bookId, title: companion.bookTitle)
            }
        }
        .sheet(item: $companion.sceneComposerTarget) { target in
            if let library = companion.library {
                SceneComposerSheet(
                    library: library,
                    target: target,
                    clearedAssets: companion.clearedWorldAssets
                ) { _ in
                    Task { await companion.refreshClearedWorldAssets() }
                }
            }
        }
    }

    // MARK: Header (read-only)

    private var header: some View {
        let progress = min(max(companion.progress, 0), 1)
        let chapter = companion.chapterTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Reading"
        let page = companion.page.map { "p. \($0) · " } ?? ""
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Ribbon().fill(LookBackRibbonGlyph.copper).frame(width: 14, height: 40).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapter).font(.system(.subheadline, design: .serif).smallCaps().weight(.semibold)).lineLimit(2)
                    Text("\(page)\(Int((progress * 100).rounded()))% read").font(.system(.caption, design: .serif)).foregroundStyle(palette.ink.opacity(0.7))
                }
                .padding(.top, 6)
            }
            Rectangle().fill(palette.ink.opacity(0.2)).frame(height: 1)
                .overlay(alignment: .leading) {
                    GeometryReader { g in Rectangle().fill(palette.ink).frame(width: g.size.width * progress, height: 2) }
                }
                .accessibilityHidden(true)
            Text("Written on this device, from the pages you've read.").font(.system(.footnote, design: .serif).italic())
                .foregroundStyle(palette.ink.opacity(0.6))
        }
        .accessibilityElement(children: .combine)
    }

    private var empty: some View {
        BookmarkCard(palette: palette) {
            Text("Nothing written yet. Use the tools below to start your notes on this book.")
                .font(typeface.companionFont).lineSpacing(5)
        }
        .accessibilityElement(children: .combine)
    }

    private var detourCue: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                LookBackRibbonGlyph().scaleEffect(0.75).accessibilityHidden(true)
                Text("Previewing \(companion.detourLabel ?? "Passage") · Saved place held")
                    .font(.system(.caption, design: .serif).weight(.semibold))
                    .foregroundStyle(LookBackRibbonGlyph.copper)
            }
            HStack(spacing: 8) {
                Button {
                    Task { await companion.savePassageAndReturn() }
                } label: {
                    Label("Save Passage", systemImage: "bookmark")
                        .font(.system(.caption, design: .serif).weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    Task { await companion.returnFromDetour() }
                } label: {
                    Label("Return to Saved Place", systemImage: "arrow.uturn.backward")
                        .font(.system(.caption, design: .serif).weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.strip, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(LookBackRibbonGlyph.copper.opacity(0.45), lineWidth: 1))
    }

    private var askBookSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Ask Book (No Spoilers)")
                    .font(.system(.caption, design: .serif).smallCaps().weight(.semibold))
                    .foregroundStyle(palette.ink.opacity(0.75))
                Text("Searches only pages you’ve read and your personal notes. Previewing holds your place.")
                    .font(.system(.caption2, design: .serif))
                    .foregroundStyle(palette.ink.opacity(0.6))
            }

            HStack(spacing: 8) {
                TextField("Ask about a character, place, or note…", text: $companion.askBookQuery)
                    .textFieldStyle(.plain)
                    .font(.system(.subheadline, design: .serif))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(palette.strip, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.ink.opacity(0.14), lineWidth: 0.5))
                    .submitLabel(.search)
                    .onSubmit {
                        Task { await companion.askBook() }
                    }

                Button {
                    Task { await companion.askBook() }
                } label: {
                    if companion.isAskingBook {
                        ProgressView().controlSize(.small).frame(width: 44, height: 34)
                    } else {
                        Text("Ask")
                            .font(.system(.subheadline, design: .serif).weight(.semibold))
                            .frame(minWidth: 44, minHeight: 34)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(companion.isAskingBook || companion.askBookQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let error = companion.askBookError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let answer = companion.askBookAnswer {
                VStack(alignment: .leading, spacing: 10) {
                    Text(answer.headline)
                        .font(.system(.subheadline, design: .serif).weight(.semibold))
                    if !answer.body.isEmpty {
                        Text(answer.body)
                            .font(typeface.font(size: 14))
                            .lineSpacing(4)
                    }
                    ForEach(Array(answer.citations.enumerated()), id: \.offset) { _, citation in
                        askBookCitationCard(citation)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.strip, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.ink.opacity(0.12), lineWidth: 0.5))
            }
        }
    }

    private func askBookCitationCard(_ citation: AskEvidenceCitation) -> some View {
        let badge: String = switch citation.sourceKind {
        case .personalNote: "Personal Note"
        case .bookPassage: "Book Passage"
        case .libraryMetadata: "Book Info"
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(badge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(citation.sourceKind == .personalNote ? LookBackRibbonGlyph.copper : palette.ink.opacity(0.8))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(palette.ink.opacity(0.08), in: .capsule)
                if let chapter = citation.chapterTitle, !chapter.isEmpty {
                    Text(chapter)
                        .font(.caption2)
                        .foregroundStyle(palette.ink.opacity(0.6))
                        .lineLimit(1)
                }
                Spacer()
            }
            Text(citation.excerpt)
                .font(typeface.font(size: 14))
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if citation.sourceKind != .libraryMetadata || citation.locator != nil {
                HStack(spacing: 8) {
                    Button {
                        Task { await companion.previewCitation(citation) }
                    } label: {
                        Label("Preview Passage", systemImage: "book.pages")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Text("Save Passage / Return")
                        .font(.caption2)
                        .foregroundStyle(palette.ink.opacity(0.55))
                }
            }
        }
        .padding(10)
        .background(palette.color.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.ink.opacity(0.1), lineWidth: 0.5))
    }

    // MARK: Widgets

    @ViewBuilder private var story: some View {
        let recaps = of(.catchUp)
        if let latest = recaps.last {
            VStack(alignment: .leading, spacing: 10) {
                StorySoFarCard(text: latest.text, asOf: latest.asOf, status: status(latest), palette: palette, typeface: typeface)
                if recaps.count > 1 {
                    DisclosureGroup("Earlier recaps (\(recaps.count - 1))") {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(recaps.dropLast().reversed()) { r in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(r.asOf).font(.system(.caption, design: .serif).italic()).foregroundStyle(palette.ink.opacity(0.6))
                                    Text(inlineMarkdown(r.text)).font(typeface.font(size: 15)).lineSpacing(4).textSelection(.enabled)
                                }
                            }
                        }
                        .padding(.top, 8)
                    }
                    .font(.system(.subheadline, design: .serif))
                }
            }
            .transition(.opacity.combined(with: .offset(y: 10)))
        }
    }

    @ViewBuilder private var cards: some View {
        let found = of(.whoIs) + of(.lore)
        if !companion.lore.isEmpty || !found.isEmpty || companion.findingLore {
            VStack(alignment: .leading, spacing: 8) {
                Text("Card file").font(.system(.caption, design: .serif).smallCaps().weight(.semibold)).foregroundStyle(palette.ink.opacity(0.6))
                ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: -40) {
                        ForEach(Array(companion.lore.enumerated()), id: \.element.id) { n, card in
                            IndexCard(name: card.name, role: card.role, portrait: companion.portraits[card.name], text: card.summary, status: nil,
                                      open: openCard == card.id, tilt: n.isMultiple(of: 2) ? -1.5 : 1.5, palette: palette, typeface: typeface,
                                      disabled: companion.isWorking, toggle: { toggle(card.id) }, ask: { companion.whoIs(card.name) },
                                      drawing: companion.drawingPortrait == card.name,
                                      draw: Gemini.key != nil && Companion.unavailableReason == nil ? {
                                          Task { if let key = Gemini.key { await companion.drawWithGemini(card, key: key) } }
                                      } : nil)
                                .id(card.id)
                                .transition(.opacity.combined(with: .offset(y: 10)))
                        }
                        ForEach(Array(found.enumerated()), id: \.element.id) { n, e in
                            let id = e.id.uuidString
                            IndexCard(name: e.quote ?? e.title, role: e.quote == nil ? nil : e.title, text: e.text, status: status(e),
                                      open: openCard == id || e.isStreaming, tilt: (n + companion.lore.count).isMultiple(of: 2) ? -1.5 : 1.5,
                                      palette: palette, typeface: typeface, disabled: companion.isWorking, toggle: { toggle(id) }, ask: nil)
                                .id(id)
                                .transition(.opacity.combined(with: .offset(y: 10)))
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .animation(reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.2), value: openCard)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: companion.lore.map(\.id))
                }
                .scrollIndicators(.hidden)
                .onChange(of: openCard) { _, id in
                    // The lifted card is wider than the fan: slide it fully into view.
                    if let id { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .center) } }
                }
                }
                .padding(.horizontal, -14)
                if companion.findingLore, let status = companion.status { Pulse(text: status, palette: palette) }
                if let error = companion.portraitError {
                    Text(error).font(.system(.caption, design: .serif)).foregroundStyle(.red)
                }
            }
        }
    }

    private func toggle(_ id: String) {
        openCard = openCard == id ? nil : id
    }

    // MARK: Tool tray (bottom)

    private var tray: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    tool("Story so far", "bookmark") { companion.catchMeUp() }
                    tool("Last scene", "text.append") { companion.ask(CompanionModel.Suggestion.whatJustHappened.rawValue) }
                    tool("This chapter", "text.book.closed") { companion.ask(CompanionModel.Suggestion.recapChapter.rawValue) }
                    tool("Cast", "person.3") { companion.showingCast = true; if companion.lore.isEmpty { companion.findLore() } }
                    tool("Map", "map") { companion.showingMap = true; companion.drawMap() }
                    if companion.library != nil {
                        tool("World", "photo.on.rectangle.angled") { companion.showingWorldGallery = true }
                        tool("Scene", "wand.and.stars") { companion.openSceneComposer() }
                    }
                    if companion.previous != nil { tool("Previously", "books.vertical") { companion.previouslyInSeries() } }
                }
                .padding(.horizontal, 12)
            }
            .scrollIndicators(.hidden)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "pencil").foregroundStyle(palette.ink.opacity(0.6)).accessibilityHidden(true)
                    TextField("Write a question in the margin…", text: $companion.question)
                        .textFieldStyle(.plain)
                        .font(.system(.body, design: .serif))
                        .focused($asking)
                        .submitLabel(.send)
                        .onSubmit { companion.ask() }
                    Button { asking = false; companion.ask() } label: {
                        Image(systemName: "pencil.line").frame(width: 44, height: 44).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(companion.isWorking || companion.question.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Add note")
                }
                Rectangle().fill(palette.ink.opacity(0.4)).frame(height: 1)
            }
            .padding(.horizontal, 20)
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(palette.color)
        .overlay(alignment: .top) { Rectangle().fill(palette.ink.opacity(0.12)).frame(height: 1) }
    }

    private func tool(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button { asking = false; action() } label: {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.title3).frame(height: 24)
                Text(title).font(.system(.caption2, design: .serif)).lineLimit(1)
            }
            .frame(minWidth: 64, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink)
        .opacity(companion.isWorking ? 0.4 : 1)
        .disabled(companion.isWorking)
        .accessibilityLabel(title)
    }
}

// MARK: - Palette helpers

extension ReaderSettings.Palette {
    var ink: Color { Color(hex: foreground) }
}

private extension ReaderSettings.Palette {
    /// Paper nudged toward the ink: a strip or card that reads as paper in light, sepia and night alike.
    var strip: Color { Color(hex: Self.mix(background, foreground, isDark ? 0.12 : 0.06)) }
    var fold: Color { Color(hex: Self.mix(background, foreground, isDark ? 0.28 : 0.16)) }
}

private extension View {
    func copyable(_ text: String) -> some View {
        contextMenu { Button("Copy", systemImage: "doc.on.doc") { Pasteboard.copy(text) } }
    }
}

// MARK: - Shapes

/// Narrow ribbon with a V-notch tail.
private struct Ribbon: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.midX, y: r.maxY - r.width * 0.6))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

/// A rectangle with its top-right corner folded over.
private struct DogEar: Shape {
    static let size: CGFloat = 24
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - Self.size, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + Self.size))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

/// The turned-down flap of a `DogEar`.
private struct Flap: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Widgets

/// A paper strip with a ribbon tassel at the top edge.
private struct BookmarkCard<Content: View>: View {
    let palette: ReaderSettings.Palette
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(.leading, 16).padding(.trailing, 44).padding(.top, 16).padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.strip, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(palette.ink.opacity(0.1), lineWidth: 0.5))
            .overlay(alignment: .topTrailing) {
                Ribbon().fill(LookBackRibbonGlyph.copper).frame(width: 16, height: 42).padding(.trailing, 16).accessibilityHidden(true)
            }
    }
}

/// "The Story So Far": the latest Catch Me Up on a bookmark-shaped strip. Also used by the Duo pane.
struct StorySoFarCard: View {
    let text: String
    let asOf: String
    let status: String?
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        BookmarkCard(palette: palette) {
            VStack(alignment: .leading, spacing: 10) {
                Text("The Story So Far").font(.system(.headline, design: .serif).smallCaps()).tracking(0.5)
                if !text.isEmpty {
                    Text(inlineMarkdown(text)).font(typeface.companionFont).lineSpacing(5).textSelection(.enabled)
                        .contentTransition(.opacity).animation(.easeOut(duration: 0.3), value: text)
                }
                if let status { Pulse(text: status, palette: palette) }
                if !asOf.isEmpty && !text.isEmpty {
                    Text(asOf).font(.system(.caption, design: .serif).smallCaps().weight(.semibold)).tracking(0.8)
                        .foregroundStyle(LookBackRibbonGlyph.copper)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(LookBackRibbonGlyph.copper.opacity(0.6), lineWidth: 1))
                        .rotationEffect(.degrees(reduceMotion ? 0 : -2))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .copyable(text)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("The Story So Far\(asOf.isEmpty ? "" : ", \(asOf)"): \(text.isEmpty ? (status ?? "") : text)")
    }
}

/// A ruled index card with a red top rule; tap lifts it and shows the summary.
private struct IndexCard: View {
    let name: String
    let role: String?
    /// Saved portrait, pinned to the card's corner like a photo.
    var portrait: URL? = nil
    let text: String
    let status: String?
    let open: Bool
    let tilt: Double
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface
    let disabled: Bool
    let toggle: () -> Void
    let ask: (() -> Void)?
    var drawing = false
    var draw: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(name).font(.system(.subheadline, design: .serif).smallCaps().weight(.semibold)).lineLimit(open ? 4 : 2)
                    if let role, !role.isEmpty {
                        Text(role).font(.system(.caption, design: .serif).italic()).foregroundStyle(palette.ink.opacity(0.7)).lineLimit(open ? nil : 2)
                    }
                }
                if let portrait {
                    Spacer(minLength: 0)
                    AsyncImage(url: portrait) { $0.resizable().scaledToFill() } placeholder: { palette.ink.opacity(0.08) }
                        .frame(width: open ? 84 : 48, height: open ? 84 : 48)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.white, lineWidth: 2))
                        .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                        .rotationEffect(.degrees(reduceMotion ? 0 : 3))
                        .accessibilityHidden(true)
                }
            }
            if let status { Pulse(text: status, palette: palette) }
            if open {
                if !text.isEmpty { Text(inlineMarkdown(text)).font(typeface.font(size: 15)).lineSpacing(4).textSelection(.enabled).padding(.top, 4) }
                if let ask {
                    Button(action: ask) { Label("Ask about \(name)", systemImage: "pencil").font(.system(.subheadline, design: .serif)) }
                        .buttonStyle(.borderless).disabled(disabled).frame(minHeight: 44)
                }
                if let draw {
                    Button(action: draw) {
                        HStack(spacing: 6) {
                            Label("Draw Portrait", systemImage: "paintbrush.pointed").font(.system(.subheadline, design: .serif))
                            if drawing { ProgressView().controlSize(.small) }
                        }
                    }
                    .buttonStyle(.borderless).disabled(disabled || drawing).frame(minHeight: 44)
                }
            }
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 12)
        .frame(width: open ? 270 : 180, alignment: .topLeading)
        .frame(minHeight: 100, alignment: .topLeading)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 3).fill(palette.color)
                RoundedRectangle(cornerRadius: 3).fill(palette.strip)
                Canvas { ctx, size in
                    ctx.stroke(Path { $0.move(to: CGPoint(x: 0, y: 10)); $0.addLine(to: CGPoint(x: size.width, y: 10)) },
                               with: .color(.red.opacity(0.35)), lineWidth: 1)
                    var y: CGFloat = 30
                    while y < size.height {
                        ctx.stroke(Path { $0.move(to: CGPoint(x: 0, y: y)); $0.addLine(to: CGPoint(x: size.width, y: y)) },
                                   with: .color(LookBackRibbonGlyph.copper.opacity(0.15)), lineWidth: 0.5)
                        y += 18
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 3))
            }
            .shadow(color: .black.opacity(open ? 0.25 : 0.12), radius: open ? 8 : 3, y: open ? 4 : 1)
        }
        .rotationEffect(.degrees(open || reduceMotion ? 0 : tilt))
        .scaleEffect(open ? 1.03 : 1)
        .zIndex(open ? 1 : 0)
        .contentShape(.rect)
        .onTapGesture(perform: toggle)
        .copyable(text)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(role.map { "\(name), \($0)" } ?? name)
        .accessibilityHint(open ? "Collapses the card" : "Shows the card")
        .accessibilityAction(.default, toggle)
    }
}

/// `.explain`: the passage as highlighted in the book, the explanation beside a pencil rule.
private struct MarginNote: View {
    let entry: CompanionModel.Entry
    let status: String?
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let quote = entry.quote {
                Text(highlighted(quote)).font(.system(.callout, design: .serif).italic()).lineSpacing(3)
            }
            HStack(alignment: .top, spacing: 10) {
                Rectangle().fill(palette.ink.opacity(0.3)).frame(width: 1)
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: "pencil").font(.caption).foregroundStyle(palette.ink.opacity(0.6)).accessibilityHidden(true)
                    if let status { Pulse(text: status, palette: palette) }
                    if !entry.text.isEmpty {
                        Text(inlineMarkdown(entry.text)).font(typeface.font(size: 16)).lineSpacing(4).textSelection(.enabled)
                            .contentTransition(.opacity).animation(.easeOut(duration: 0.3), value: entry.text)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .copyable(entry.text)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Margin note on \(entry.quote ?? "a passage"): \(entry.text)")
    }

    private func highlighted(_ s: String) -> AttributedString {
        var a = AttributedString(s)
        a.backgroundColor = Color.yellow.opacity(palette.isDark ? 0.3 : 0.4)
        return a
    }
}

/// `.ask`: a numbered footnote under a short rule.
private struct Footnote: View {
    let number: Int
    let entry: CompanionModel.Entry
    let status: String?
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(palette.ink.opacity(0.35)).frame(width: 56, height: 1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(number)").font(.system(.caption2, design: .serif).weight(.bold)).baselineOffset(6)
                Text(entry.title).font(.system(.subheadline, design: .serif).smallCaps().weight(.semibold))
            }
            if let note = entry.note { Text(note).font(.system(.footnote, design: .serif).italic()).foregroundStyle(palette.ink.opacity(0.7)) }
            if let status { Pulse(text: status, palette: palette) }
            if !entry.text.isEmpty {
                Text(inlineMarkdown(entry.text)).font(typeface.font(size: 15)).lineSpacing(4).textSelection(.enabled)
                    .contentTransition(.opacity).animation(.easeOut(duration: 0.3), value: entry.text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .copyable(entry.text)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Footnote \(number), \(entry.title): \(entry.text)")
    }
}

/// `.series`: a book-flap card with a folded corner and the series name as its header.
private struct SeriesFlap: View {
    let entry: CompanionModel.Entry
    let status: String?
    let palette: ReaderSettings.Palette
    let typeface: ReaderSettings.Typeface

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(entry.title).font(.system(.headline, design: .serif).smallCaps()).tracking(0.5).padding(.trailing, DogEar.size)
            if let note = entry.note { Text(note).font(.system(.footnote, design: .serif).italic()).foregroundStyle(palette.ink.opacity(0.7)) }
            if let status { Pulse(text: status, palette: palette) }
            if !entry.text.isEmpty {
                Text(inlineMarkdown(entry.text)).font(typeface.companionFont).lineSpacing(5).textSelection(.enabled)
                    .contentTransition(.opacity).animation(.easeOut(duration: 0.3), value: entry.text)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.strip, in: DogEar())
        .overlay(DogEar().stroke(palette.ink.opacity(0.1), lineWidth: 0.5))
        .overlay(alignment: .topTrailing) {
            Flap().fill(palette.fold).frame(width: DogEar.size, height: DogEar.size).accessibilityHidden(true)
        }
        .copyable(entry.text)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.title): \(entry.text)")
    }
}

/// Status line in italic ink with a thin caret that breathes while the model works (static under Reduce Motion).
private struct Pulse: View {
    let text: String
    let palette: ReaderSettings.Palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.system(.footnote, design: .serif).italic())
            if reduceMotion { caret(24) } else {
                Rectangle().fill(.clear).frame(height: 1.5).overlay(alignment: .leading) {
                    caret(0).phaseAnimator([12, 44]) { v, w in v.frame(width: w) } animation: { _ in .easeInOut(duration: 1.1) }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func caret(_ w: CGFloat) -> some View {
        Rectangle().fill(palette.ink).frame(width: w == 0 ? nil : w, height: 1.5)
    }
}

enum Pasteboard {
    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

extension ReaderSettings.Typeface {
    /// Answers read in the same face as the book (bundled fonts included).
    var companionFont: Font { font(size: 17) }
}

/// Asked once, a moment after the first book opens: turn Auto Intelligence on? A small notification-style card in
/// the top-right corner that leaves the page usable (user decision 2026-12-10). The answer can be changed in
/// Aa › Controls; ignoring the card answers nothing, so a later book asks again.
struct AutoIntelligencePrompt: View {
    let choose: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "sparkles").font(.title3).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto Intelligence").font(.subheadline.weight(.semibold))
                    Text("Prepare the story so far, character cards and a map in the background as you read? Made on this device.")
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Not Now") { choose(false) }.buttonStyle(.bordered)
                Button("Turn On") { choose(true) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 320)
        .glassEffect(in: .rect(cornerRadius: 20))
        .accessibilityElement(children: .contain)
    }
}

/// The on-device model writes inline markdown (*titles*, **names**); plain `Text(String)` showed the asterisks.
func inlineMarkdown(_ s: String) -> AttributedString {
    (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
}
