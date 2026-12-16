// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Combine
import CoreTransferable
import LibraryCore
import ReaderKit
import SwiftUI
import UniformTypeIdentifiers

enum SortOption: String, CaseIterable, Identifiable {
    case title, author, dateAdded, recentlyRead, progress
    // List-view column headers only (not in the toolbar menu).
    case finished, series, published, size, format
    static let menu: [SortOption] = [.title, .author, .dateAdded, .recentlyRead, .progress]
    var id: Self { self }
    var label: String {
        switch self {
        case .title: "Title"; case .author: "Author"; case .dateAdded: "Date Added"; case .recentlyRead: "Recently Read"
        case .progress: "Progress"; case .finished: "Date Finished"; case .series: "Series"; case .published: "Published"
        case .size: "Size"; case .format: "Format"
        }
    }
    var sort: BookQuery.Sort {
        switch self {
        case .title: .title; case .author: .author; case .dateAdded: .dateAdded; case .recentlyRead: .recentlyRead
        case .progress: .progress; case .finished: .finished; case .series: .series; case .published: .published
        case .size: .size; case .format: .format
        }
    }
    /// The first click on a date/number header shows newest/largest first, like Finder.
    var descendingFirst: Bool { [.dateAdded, .recentlyRead, .progress, .finished, .published, .size].contains(self) }
}

enum ViewMode: String { case covers, series, list }

/// The grid/list for one scope, with continue-reading row, toolbar, search, import and details.
struct LibraryView: View {
    let library: Library
    let scope: Scope
    /// Shown straight from the sidebar (not pushed from Authors/Series/Tags).
    let root: Bool
    let open: (String) -> Void
    let catchUp: (BookSummary) -> Void

    @State private var window: BookWindow
    @State private var search = ""
    @AppStorage("sort") private var sort = SortOption.title
    @AppStorage("sortReversed") private var sortReversed = false
    @AppStorage("viewMode") private var viewMode = ViewMode.covers
    @AppStorage("showInspector") private var showInspector = false
    @State private var selectedIndex: Int?
    @State private var selectedID: String?
    @State private var featuredReadingSelection = ReadingFeatureSelection()
    @State private var detailsSheet: OpenBook?
    @State private var pendingOpen: String?
    @State private var deleting: BookSummary?
    @State private var collectionMenu = CollectionMenuState()
    @State private var newCollectionBookId: String?
    @State private var showHistoryImport = false
    @State private var showQuotePicker = false
    @State private var showMonthlyRecap = false
    @State private var trailerBook: BookSummary?
    @State private var showRescueSheet = false
    @State private var showAskLibrarySheet = false
    @State private var showGardenSheet = false
    @State private var pendingSheetAction: (() -> Void)?
    @State private var inProgress: [BookSummary] = []
    @State private var seriesCards: [SeriesCard] = []
    @Environment(Importer.self) private var importer
    @State private var guideID: String?
    @State private var explainCalibre = false
    @State private var showImporter = false
    @State private var showCalibreImporter = false
    @State private var shape = GridShape(width: 800) // only changes when the column count or the wide flag does, not per pixel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFocused: Bool
    @FocusState private var gridFocused: Bool

    init(library: Library, scope: Scope, root: Bool = false, open: @escaping (String) -> Void,
         catchUp: @escaping (BookSummary) -> Void) {
        self.library = library
        self.scope = scope
        self.root = root
        self.open = open
        self.catchUp = catchUp
        let sort = SortOption(rawValue: UserDefaults.standard.string(forKey: "sort") ?? "") ?? .title
        let reversed = !scope.recentOnly && UserDefaults.standard.bool(forKey: "sortReversed")
        _window = State(initialValue: BookWindow(library: library,
                                                 query: BookQuery(filter: scope.filter, sort: scope.recentOnly ? .dateAdded : sort.sort,
                                                                  reversed: reversed),
                                                 recentOnly: scope.recentOnly))
    }

    private var monitoredShelf: some View {
        shelf
            .task(id: guideCandidate?.id) {
                guard let id = guideCandidate?.id,
                      let url = Bundle.main.url(forResource: "Quire-Readers-Guide", withExtension: "epub"),
                      (try? await library.matchesFile(url, bookID: id)) == true, !Task.isCancelled else { return }
                guideID = id
            }
            .confirmationDialog("Import Calibre library", isPresented: $explainCalibre, titleVisibility: .visible) {
                Button("Choose folder…") { showCalibreImporter = true }
            } message: {
                Text("Choose the folder containing metadata.db. Quire copies EPUBs and PDFs into your library and leaves the originals in place.")
            }
    }

    private var libraryContent: some View {
        monitoredShelf
            .modifier(ColumnTitle(title: scope.title,
                                  subtitle: window.hasLoaded ? "\(window.count.formatted()) \(window.count == 1 ? "book" : "books")" : "",
                                  root: root))
            .searchable(text: $search, prompt: "Search library…")
            .searchFocused($searchFocused)
            .toolbar { toolbar }
            .task(id: WindowTaskID(query: window.query, recentOnly: window.recentOnly)) { await window.run() }
            .onChange(of: scope) { old, new in
                guard old.filter != new.filter || old.recentOnly != new.recentOnly else { return } // a rename
                search = ""
                select(nil)
                featuredReadingSelection.reset()
                window.recentOnly = new.recentOnly
                window.query = BookQuery(filter: new.filter, sort: new.recentOnly ? .dateAdded : sort.sort,
                                         reversed: !new.recentOnly && sortReversed)
            }
            .task(id: search) {
                guard search != window.query.search else { return }
                // Keep the longer delay for broad single-character prefixes. Clear immediately.
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(search.count == 1 ? 150 : 65)) }
                if !Task.isCancelled { window.query.search = search }
            }
            .onChange(of: sort) { applySort() }
            .onChange(of: sortReversed) { applySort() }
            .task(id: [compact, spotlightScope || compactPill]) {
                guard spotlightScope || compactPill else { return }
                let q = BookQuery(filter: .status(.reading), sort: .recentlyRead)
                do { for try await rows in library.observe({ try q.fetch($0, limit: 5) }) where rows != inProgress { inProgress = rows } } catch {}
            }
            .task(id: FeaturedObserveID(on: showReadingFeature, id: featuredReadingSelection.selectedID)) {
                guard showReadingFeature, let id = featuredReadingSelection.selectedID else { return }
                do {
                    for try await summary in library.observe({ db in try Library.summary(db, id: id) }) {
                        if Task.isCancelled { break }
                        featuredReadingSelection.sync(summary: summary, for: id)
                    }
                } catch {}
            }
            .task(id: SeriesTaskID(query: window.query, on: mode == .series)) {
                guard mode == .series else { return }
                let q = window.query
                do { for try await cards in library.observe({ try q.seriesCards($0) }) where cards != seriesCards { seriesCards = cards } } catch {}
            }
    }

    var body: some View {
        libraryContent
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.epub, .pdf, .mobi, .azw3, .cbz], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { importer.run(urls, into: library) }
                if case .failure(let error) = result { importer.failed(error) }
            }
            .background {
                Color.clear.fileImporter(isPresented: $showCalibreImporter, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result { importer.runCalibre(url, into: library) }
                    if case .failure(let error) = result { importer.failed(error) }
                }
            }
            .focusedSceneValue(\.importCalibre) { showCalibreImporter = true }
            .dropDestination(for: DroppedBook.self) { items, _ in
                importer.run(items.map(\.url), into: library, removeAfter: true)
                return true
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    if case .series(let name) = scope.filter { SeriesBar(library: library, series: name, open: open) }
                    ImportStatusBar(importer: importer)
                }
            }
            .task { do { for try await m in library.observeCollectionMenu() { collectionMenu = m } } catch {} }
            .modifier(NewCollectionForBookAlert(library: library, bookId: $newCollectionBookId))
            .sheet(isPresented: $showQuotePicker) { QuoteCardPicker(library: library) }
            .sheet(isPresented: $showMonthlyRecap) {
                let calendar = Calendar(identifier: .gregorian)
                let now = Date.now
                ReadingWrappedSheet(library: library,
                    initialPeriod: .month(year: calendar.component(.year, from: now), month: calendar.component(.month, from: now)))
            }
            .sheet(item: $trailerBook) { book in
                BookTrailerStudioView(library: library, bookId: book.id, title: book.title)
            }
            .sheet(isPresented: $showHistoryImport) {
                ReadingHistoryImportSheet(library: library)
            }
            .sheet(isPresented: $showRescueSheet, onDismiss: runPendingSheetAction) {
                RescueBooksView(
                    library: library,
                    openBook: { id in pendingSheetAction = { open(id) } },
                    catchUp: { book in pendingSheetAction = { catchUp(book) } }
                )
            }
            .sheet(isPresented: $showAskLibrarySheet, onDismiss: runPendingSheetAction) {
                AskLibraryView(library: library) { id in
                    pendingSheetAction = { open(id) }
                    showAskLibrarySheet = false
                }
            }
            .sheet(isPresented: $showGardenSheet) {
                GardenView(library: library)
            }
            .confirmationDialog("Delete “\(deleting?.title ?? "")”?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let id = deleting?.id { Task { try? await library.deleteBook(id) } }
                }
            } message: {
                Text("The book and its file are removed from this library.")
            }
            .toolbar(removing: .title) // the toolbar shows the rail toggle, mark and scope switcher instead
            .onExitCommand { if showInspector { showInspector = false } }
            .background {
                // ⌘F focuses search (the toolbar field has no shortcut of its own).
                Button("Find") { searchFocused = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true)
            }
    }

    // MARK: - Content

    /// The books, plus the details drawer floating over them on the Mac (not inside the ScrollView).
    @ViewBuilder private var shelf: some View {
        content.overlay(alignment: .trailing) {
            ZStack {
                if showInspector && !firstImport {
                    drawer.transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.28), value: showInspector)
        }
    }

    private static let drawerWidth: CGFloat = 316
    /// Trailing room the open drawer takes from the shelf, so the grid reflows instead of hiding under it.
    private var drawerRoom: CGFloat { showInspector ? Self.drawerWidth + 28 : 0 }

    private var drawer: some View {
        Group {
            if let selectedID {
                BookDetails(library: library, bookId: selectedID, open: open)
            } else {
                ContentUnavailableView("Select a Book", systemImage: "book.closed",
                                       description: Text("Select a book to see its details."))
            }
        }
        .frame(width: Self.drawerWidth).frame(maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            Button { showInspector = false } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Nocturne.textSecondary)
                    .frame(width: 28, height: 28).background(Nocturne.wash.opacity(0.08), in: .circle)
            }
            .buttonStyle(.plain).help("Close").padding(10)
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .nocturneGlass(cornerRadius: 22)
        .padding(14)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(scope.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Nocturne.textPrimary)
            Text("\(window.count.formatted()) \(window.count == 1 ? "book" : "books")")
                .font(.system(size: 13)).monospacedDigit().foregroundStyle(Nocturne.textTertiary)
        }
    }

    @State private var showSkeleton = false

    private var allBooks: Bool {
        scope.filter == .all && !scope.recentOnly && search.isEmpty && window.query.search.isEmpty &&
            window.shownQuery == window.query && window.query.filter == .all
    }

    private var guideCandidate: BookSummary? { allBooks && window.count == 1 ? window[0] : nil }
    private var firstImport: Bool {
        allBooks && (window.count == 0 || (guideID != nil && guideCandidate?.id == guideID))
    }

    @ViewBuilder private var content: some View {
        if !window.hasLoaded {
            // Placeholders only for a slow load; a normal one goes straight to covers.
            Group { if showSkeleton { skeleton } else { Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity) } }
                .task { try? await Task.sleep(for: .milliseconds(250)); showSkeleton = true }
        } else if window.count == 0, window.shownQuery != window.query {
            // Leaving an empty list: its message would show under the next list's title until that one loads.
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if firstImport {
            FirstImport(guide: guideCandidate, chooseFiles: { showImporter = true },
                        chooseFolder: { explainCalibre = true }, importHistory: { showHistoryImport = true },
                        open: open)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if window.count == 0 {
            if isReadingScope && search.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        dailyPageSection(showLeadCard: true)
                        emptyState
                            .frame(maxWidth: .infinity, minHeight: 280)
                    }
                    .padding(pad)
                }
            } else {
                emptyState
                    // An empty state sizes to its text; without this the Mac window (and its rail overlay) shrank to fit it.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if mode == .list {
            VStack(spacing: 0) {
                if isReadingScope && search.isEmpty {
                    dailyPageSection(showLeadCard: true)
                        .padding(.horizontal, pad)
                        .padding(.top, 12)
                }
                list.id(scope)
            }
        } else if mode == .series {
            seriesView.id(scope)
        } else {
            grid.id(scope)
        }
    }

    @ViewBuilder private var emptyState: some View {
        if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            emptyFiltered
        }
    }

    private var skeleton: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28, alignment: .top), count: columns), spacing: 30) {
            ForEach(0..<12, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 5).fill(.quaternary).aspectRatio(2 / 3, contentMode: .fit)
                    RoundedRectangle(cornerRadius: 3).fill(.quaternary).frame(height: 10)
                    RoundedRectangle(cornerRadius: 3).fill(.quaternary).frame(width: 60, height: 8)
                }
            }
        }
        .padding(pad)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading library")
    }

    @ViewBuilder private var emptyFiltered: some View {
        let img = "books.vertical"
        if scope.recentOnly {
            ContentUnavailableView {
                Label("Nothing added recently", systemImage: img)
            } description: {
                Text("Books you import show up here.")
            } actions: {
                Button("Import Books") { showImporter = true }.buttonStyle(.borderedProminent)
            }
        } else {
            switch scope.filter {
            case .status(.reading):
                ContentUnavailableView("Nothing in progress", systemImage: img, description: Text("Books you’ve started show up here."))
            case .status(.unread):
                ContentUnavailableView("Everything’s been started", systemImage: img, description: Text("Books you haven’t opened yet show up here."))
            case .status(.finished):
                ContentUnavailableView("No finished books yet", systemImage: img, description: Text("Books you finish show up here."))
            case .upNext:
                ContentUnavailableView("Nothing up next", systemImage: img,
                                       description: Text("When you start a series, its next unfinished book shows up here."))
            case .collection:
                ContentUnavailableView("This collection is empty", systemImage: img,
                                       description: Text("To add a book, right-click or long-press it and choose Add to Collection."))
            default:
                ContentUnavailableView("No books", systemImage: img, description: Text("No books match."))
            }
        }
    }

    /// A series page has one series, so the Series view means nothing there; show its covers.
    private var mode: ViewMode {
        if case .series = scope.filter, viewMode == .series { return .covers }
        return viewMode
    }

    private var isReadingScope: Bool { scope.filter == .status(.reading) }
    private var spotlightScope: Bool { (scope.filter == .all && !scope.recentOnly) || isReadingScope }
    private var showSpotlight: Bool { spotlightScope && !inProgress.isEmpty && search.isEmpty }
    private var showReadingFeature: Bool { isReadingScope && !compactPill && showSpotlight }
    private var compact: Bool { sizeClass == .compact }
    /// Folded phone: the Continue Reading pill replaces the spotlight, on the four lists the filter chips switch between.
    private var compactPill: Bool {
        guard compact, !scope.recentOnly else { return false }
        switch scope.filter {
        case .all, .upNext: return true
        case .status(let s): return s != .finished
        default: return false
        }
    }

    private var activeFeaturedBook: BookSummary? {
        featuredReadingSelection.selectedBook ?? inProgress.first
    }

    @ViewBuilder private var spotlight: some View {
        if isReadingScope && search.isEmpty {
            if showReadingFeature, let featured = activeFeaturedBook {
                ReadingFeatureSection(book: featured, library: library, open: open, catchUp: catchUp)
                dailyPageSection(showLeadCard: false)
            } else {
                dailyPageSection(showLeadCard: true)
            }
        } else if compactPill {
            if let book = inProgress.first, search.isEmpty { ContinuePill(book: book, library: library, open: open) }
        } else if showSpotlight {
            ReadingNowSection(books: inProgress, count: window.count, wide: shape.wide, library: library,
                              open: open, catchUp: catchUp)
        }
    }

    private func dailyPageSection(showLeadCard: Bool) -> some View {
        DailyPageSection(
            library: library,
            fallbackCurrentBook: activeFeaturedBook,
            showLeadCard: showLeadCard,
            open: open,
            catchUp: catchUp,
            openRescue: { showRescueSheet = true },
            openAskLibrary: { showAskLibrarySheet = true },
            openGarden: { showGardenSheet = true }
        )
    }

    private struct SeriesTaskID: Hashable { var query: BookQuery; var on: Bool }
    private struct WindowTaskID: Hashable { var query: BookQuery; var recentOnly: Bool }
    private struct FeaturedObserveID: Hashable { var on: Bool; var id: String? }

    /// One query change per header click, even though a click sets both `sort` and `sortReversed`.
    private func applySort() {
        guard !scope.recentOnly else { return }
        var q = window.query
        q.sort = sort.sort
        q.reversed = sortReversed
        if q != window.query { window.query = q }
    }

    private var seriesView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                spotlight
                header
                if seriesCards.isEmpty {
                    ContentUnavailableView("No series yet", systemImage: "books.vertical",
                                           description: Text("Series come from book metadata, or from the Series field in a book’s details."))
                        .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 20, alignment: .top)], spacing: 20) {
                        ForEach(seriesCards) { card in
                            NavigationLink(value: Scope(title: card.name, filter: .series(card.name))) {
                                SeriesCardView(card: card, library: library)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(pad)
        }
        .onGeometryChange(for: GridShape.self) { GridShape(width: $0.size.width) } action: { shape = $0 }
        .padding(.trailing, drawerRoom)
    }

    private var columns: Int { compact ? 2 : shape.columns }
    private var pad: CGFloat { compact ? 20 : 28 }

    private var grid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    spotlight
                    header
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28, alignment: .top), count: columns),
                              spacing: 30) {
                        ForEach(0..<window.count, id: \.self) { i in
                            cell(i)
                        }
                    }
                }
                .padding(pad)
            }
            .onGeometryChange(for: GridShape.self) { GridShape(width: $0.size.width) } action: { shape = $0 }
            .padding(.trailing, drawerRoom)
            .focusable()
            .focusEffectDisabled()
            .focused($gridFocused)
            .onKeyPress(.leftArrow) { move(-1, proxy) }
            .onKeyPress(.rightArrow) { move(1, proxy) }
            .onKeyPress(.upArrow) { move(-columns, proxy) }
            .onKeyPress(.downArrow) { move(columns, proxy) }
            .onKeyPress("/") { searchFocused = true; return .handled }
            .onKeyPress(keys: [KeyEquivalent("r")], phases: .down) { press in
                guard showReadingFeature, !searchFocused,
                      press.modifiers.subtracting(.shift).isEmpty,
                      let featured = activeFeaturedBook else { return .ignored }
                catchUp(featured)
                return .handled
            }
            .onKeyPress(.return) {
                if showReadingFeature {
                    if let book = activeFeaturedBook {
                        activateReadingBook(book, announce: true)
                        return .handled
                    }
                    return .ignored
                }
                guard let id = selectedID else { return .ignored }
                open(id)
                return .handled
            }
            .onKeyPress(.delete) {
                guard let book = selectedIndex.flatMap({ window[$0] }) else { return .ignored }
                deleting = book
                return .handled
            }
            .onAppear { gridFocused = true } // hardware-keyboard arrows/Return/Delete work without a Tab first
            .onDeleteCommand { deleting = selectedIndex.flatMap { window[$0] } }
        }
    }

    private func cell(_ i: Int) -> some View {
        GridCellView(
            window: window,
            library: library,
            index: i,
            selected: selectedIndex == i && !showReadingFeature,
            featuredID: showReadingFeature ? activeFeaturedBook?.id : nil,
            lift: !reduceMotion,
            openBook: { open($0) },
            onSelect: { select(i) },
            onFocusInspector: {
                gridFocused = true
                showInspector = true
            },
            onActivateReading: showReadingFeature ? { book in
                gridFocused = true
                activateReadingBook(book, announce: true)
            } : nil,
            menuBuilder: { book in AnyView(menu(book, index: i)) }
        )
        .id(i)
    }

    @ViewBuilder private func menu(_ book: BookSummary, index: Int) -> some View {
        Button((book.progress ?? 0) > 0 ? "Continue Reading" : "Read", systemImage: "book") { open(book.id) }
        Button("Details", systemImage: "info.circle") {
            select(index)
            showInspector = true
        }
        BookCollectionMenu(library: library, bookId: book.id, scope: scope, state: collectionMenu) {
            newCollectionBookId = $0
        }
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive) { deleting = book }
    }

    private func select(_ i: Int?) {
        selectedIndex = i
        selectedID = i.flatMap { window[$0]?.id }
    }

    private func activateReadingBook(_ book: BookSummary, announce: Bool) {
        let changed = featuredReadingSelection.selectedID != book.id
        featuredReadingSelection.select(book)
        if announce, changed {
            let pct = (book.progress ?? 0).formatted(.percent.precision(.fractionLength(0)))
            AccessibilityNotification.Announcement("Now featured: \(book.title), \(pct) read").post()
        }
    }

    private func move(_ delta: Int, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        guard window.count > 0 else { return .ignored }
        let i = min(max((selectedIndex ?? -delta) + delta, 0), window.count - 1)
        window.prefetch(i)
        select(i)
        if showReadingFeature, let book = window[i] {
            activateReadingBook(book, announce: true)
        }
        proxy.scrollTo(i)
        return .handled
    }

    // MARK: - List

    @ViewBuilder private var list: some View {
        LibraryTable(window: window, library: library, selected: selectedIndex,
                     select: { select($0); if $0 != nil { showInspector = true } }, // a click shows details, a double click opens
                     sort: scope.recentOnly ? .dateAdded : sort, reversed: !scope.recentOnly && sortReversed,
                     onSort: { option, reversed in if !scope.recentOnly { sort = option; sortReversed = reversed } },
                     open: { open($0.id) }, delete: { deleting = $0 }, menu: { AnyView(menu($0, index: $1)) })
            .ignoresSafeArea(.container, edges: .top) // scrolls under the toolbar like the rest of the window's lists
            .padding(.trailing, drawerRoom)
    }

    // MARK: - Toolbar

    // Mac and iPad: every library control in the top toolbar, next to search (the user wants them there: a bottom
    // bar on iPad sat over the books and was hard to see).
    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        // The segmented picker draws its own capsule: no shared glass behind it (it showed as a capsule in a capsule).
        ToolbarItem { viewPicker.fixedSize() }.sharedBackgroundVisibility(.hidden)
        ToolbarSpacer(.fixed)
        ToolbarItem { sortMenu }
        ToolbarItem { importButton }
        ToolbarItem { shareMenu }
        ToolbarItem {
            Button("Details", systemImage: "info.circle") { showInspector.toggle() }
                .keyboardShortcut("i").help("Show book details (⌘I)")
        }
    }

    private var viewPicker: some View {
        Picker("View", selection: $viewMode) {
            Label("Grid", systemImage: "square.grid.2x2").tag(ViewMode.covers)
            Label("Series", systemImage: "books.vertical").tag(ViewMode.series)
            Label("List", systemImage: "list.bullet").tag(ViewMode.list)
        }
        .pickerStyle(.segmented)
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort", selection: Binding(get: { sort }, set: { sort = $0; sortReversed = false })) {
                ForEach(SortOption.menu) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Sort: \(scope.recentOnly ? SortOption.dateAdded.label : sort.label)", systemImage: "arrow.up.arrow.down")
        }
        .disabled(scope.recentOnly)
    }

    private var importButton: some View {
        Menu("Import", systemImage: "plus") {
            Button("Import Books…", systemImage: "doc.badge.plus") { showImporter = true }
                .keyboardShortcut("o")
            Button("Import Calibre Library…", systemImage: "folder.badge.plus") { explainCalibre = true }
            Button("Import Reading History…", systemImage: "clock.arrow.circlepath") { showHistoryImport = true }
        }
        .disabled(importer.running)
        .help("Import books, a Calibre library, or reading history")
    }

    private var shareMenu: some View {
        Menu("Share", systemImage: "square.and.arrow.up") {
            Button("Make a Quote Card…", systemImage: "text.quote") { showQuotePicker = true }
            Button("This Month’s Recap…", systemImage: "calendar") { showMonthlyRecap = true }
            if let book = (showReadingFeature ? activeFeaturedBook : selectedIndex.flatMap { window[$0] }) ?? inProgress.first {
                Section(book.title) {
                    Button("Make a Book Trailer…", systemImage: "film") { trailerBook = book }
                }
            }
        }
        .help("Share a Quote Card or reading recap")
    }

    private func runPendingSheetAction() {
        let action = pendingSheetAction
        pendingSheetAction = nil
        action?()
    }
}

/// Columns and wide flag derived from the grid's width; `onGeometryChange` only fires when one of them changes.
private struct GridShape: Equatable {
    var columns: Int
    var wide: Bool
    init(width: CGFloat) {
        columns = max(1, Int((width - 56 + 28) / (160 + 28))) // 28pt padding and spacing, 160pt minimum cover
        wide = width >= 760
    }
}

private struct GridCellView: View {
    let window: BookWindow
    let library: Library
    let index: Int
    let selected: Bool
    var featuredID: String? = nil
    let lift: Bool
    let openBook: (String) -> Void
    let onSelect: () -> Void
    let onFocusInspector: () -> Void
    var onActivateReading: ((BookSummary) -> Void)? = nil
    let menuBuilder: (BookSummary) -> AnyView

    var body: some View {
        BookSlot(window: window, index: index) { book in
            let isCellSelected = selected || (featuredID != nil && book?.id == featuredID)
            let cell = CoverCell(book: book, library: library, selected: isCellSelected, lift: lift)

            if let onActivateReading {
                cell
                    // A click features the book above; a double click opens it, as in every other Mac view.
                    .onTapGesture(count: 2) { if let book { openBook(book.id) } }
                    .simultaneousGesture(TapGesture().onEnded {
                        onSelect()
                        if let book { onActivateReading(book) }
                    })
                    .accessibilityAction {
                        onSelect()
                        if let book { onActivateReading(book) }
                    }
                    .contextMenu { if let book { menuBuilder(book) } }
            } else {
                cell
                    .onTapGesture(count: 2) { if let book { openBook(book.id) } }
                    .simultaneousGesture(TapGesture().onEnded { onSelect(); onFocusInspector() })
                    .accessibilityAction { if let book { openBook(book.id) } }
                    .contextMenu { if let book { menuBuilder(book) } }
            }
        }
    }
}

/// Reads one book in its own body, so a page landing re-renders only the cells on that page, and asks for the
/// page when it appears (and again after a new query dropped every page).
private struct BookSlot<Content: View>: View {
    let window: BookWindow
    let index: Int
    @ViewBuilder let content: (BookSummary?) -> Content

    var body: some View {
        content(window[index])
            .onAppear { window.prefetch(index) }
            .onChange(of: window.epoch) { window.prefetch(index) }
    }
}

// MARK: - Cells

struct CoverCell: View {
    let book: BookSummary?
    let library: Library
    let selected: Bool
    /// Mac hover lift; LibraryView passes false under Reduce Motion (read once there, not per cell).
    var lift = true
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            CoverImage(book: book, library: library)
                // ponytail: 4pt blur like before; the spec's 14pt blur on every visible cell made scrolling sluggish. Pre-rendered shadow image if it must be softer.
                .shadow(color: .black.opacity(0.45), radius: 4, y: 3)
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(selected ? Nocturne.gold : Nocturne.wash.opacity(0.09), lineWidth: selected ? 2 : 1)
                }
                .overlay(alignment: .topTrailing) {
                    if (book?.progress ?? 0) >= 1 {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .green)
                            .font(.title3).padding(6)
                    }
                }
                .offset(y: hovering && lift ? -4 : 0)
                .animation(.snappy(duration: 0.18), value: hovering)
                .onHover { hovering = $0 }
                .padding(.bottom, 6)
            Text(book?.title ?? " ").font(.system(size: 12, weight: .semibold)).foregroundStyle(Nocturne.textPrimary).lineLimit(1)
            Text(book?.authors ?? " ").font(.system(size: 11)).foregroundStyle(Nocturne.textSecondary).lineLimit(1)
            status
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(book.map(Self.accessibilityLabel) ?? "Loading")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    /// Same height in every cell: a progress hairline with its percent, or a quiet Unread / Finished label.
    private var status: some View {
        let p = book?.progress
        let inProgress = (p ?? 0) > 0 && (p ?? 0) < 1
        return HStack(spacing: 8) {
            if let p, inProgress {
                Capsule().fill(Nocturne.wash.opacity(0.12)).frame(height: 2)
                    .overlay(alignment: .leading) { Capsule().fill(Nocturne.gold).scaleEffect(x: p, anchor: .leading) }
                    .frame(minWidth: 22).layoutPriority(-1)
                Text(p.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
            } else {
                Text(book == nil ? " " : (p ?? 0) >= 1 ? "Finished" : "Unread")
            }
        }
        .font(.system(size: 11)).foregroundStyle(Nocturne.textTertiary).frame(height: 14)
    }

    static func accessibilityLabel(_ b: BookSummary) -> String {
        var parts = [b.title]
        if !b.authors.isEmpty { parts.append(b.authors) }
        if let p = b.progress, p > 0 { parts.append(p >= 1 ? "finished" : "\(Int((p * 100).rounded())) percent read") }
        return parts.joined(separator: ", ")
    }
}

/// Cover thumbnail, decoded off the main actor through `CoverCache`; typographic placeholder when there is none.
struct CoverImage: View {
    let book: BookSummary?
    let library: Library
    var size: Library.CoverSize = .grid
    /// Decode to this longest side instead of the whole file (the slot is smaller than the stored thumbnail).
    var maxPixel: Int?
    @State private var loaded: (url: URL, image: CGImage)?

    private var url: URL? { book?.coverSHA.map { library.coverURL(sha: $0, size: size) } }

    var body: some View {
        let url = url
        let image = loaded.flatMap { $0.url == url ? $0.image : nil } ?? url.flatMap { CoverCache.shared.cached($0, maxPixel: maxPixel) }
        Color.clear
            .aspectRatio(2 / 3, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else if let book {
                    Placeholder(title: book.title, authors: book.authors)
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .clipShape(.rect(cornerRadius: 6)) // the shadow is CoverCell's; other callers sit flat
            .task(id: url) {
                guard let url, CoverCache.shared.cached(url, maxPixel: maxPixel) == nil else { return }
                if let image = await CoverCache.shared.awaitImage(for: url, maxPixel: maxPixel), !Task.isCancelled { loaded = (url, image) }
            }
    }
}

/// Collector Cloth edition (a handful of flat shapes: this is drawn for every cover-less cell in a 10k grid).
struct Placeholder: View {
    let title: String
    let authors: String

    var body: some View {
        let cloth = Nocturne.cloth(for: title)
        LinearGradient(colors: [cloth.0, cloth.1], startPoint: .top, endPoint: .bottom)
            .overlay(alignment: .leading) {
                LinearGradient(colors: [.black.opacity(0.34), .clear], startPoint: .leading, endPoint: .trailing).frame(width: 10)
            }
            .overlay { RoundedRectangle(cornerRadius: 2).strokeBorder(Nocturne.gold.opacity(0.34), lineWidth: 1).padding(7) }
            .overlay(alignment: .topLeading) {
                Text(title).font(.system(.subheadline, design: .serif, weight: .semibold)).foregroundStyle(Nocturne.ivory)
                    .lineLimit(4).minimumScaleFactor(0.6).padding(.horizontal, 16).padding(.top, 16)
            }
            .overlay(alignment: .bottomLeading) {
                Text(authors.uppercased()).font(.system(size: 10)).tracking(0.6).foregroundStyle(Nocturne.ivory.opacity(0.78))
                    .lineLimit(2).padding(.horizontal, 16).padding(.bottom, 14)
            }
    }
}

// MARK: - Import

/// Declared in Info.plist (UTImportedTypeDeclarations); the system has no stable identifiers for these.
extension UTType {
    static let mobi = UTType(importedAs: "com.amazon.mobi", conformingTo: .data)
    static let azw3 = UTType(importedAs: "com.amazon.azw3", conformingTo: .data)
    static let cbz = UTType(importedAs: "app.quire.cbz", conformingTo: .zip)
}

/// A dropped book, copied out of the drag session's temporary file (works for Finder and Files drops alike).
struct DroppedBook: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .epub) { try DroppedBook(url: copy($0.file)) }
        FileRepresentation(importedContentType: .pdf) { try DroppedBook(url: copy($0.file)) }
        FileRepresentation(importedContentType: .mobi) { try DroppedBook(url: copy($0.file)) }
        FileRepresentation(importedContentType: .azw3) { try DroppedBook(url: copy($0.file)) }
        FileRepresentation(importedContentType: .cbz) { try DroppedBook(url: copy($0.file)) }
    }

    private static func copy(_ file: URL) throws -> URL {
        let dir = URL.temporaryDirectory.appending(path: "Drops/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appending(path: file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: dest)
        return dest
    }
}

extension FocusedValues {
    @Entry var importCalibre: (@MainActor () -> Void)?
}
