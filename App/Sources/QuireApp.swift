// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreSpotlight
import LibraryCore
import ReaderKit
import SwiftUI

@main
struct QuireApp: App {
    let library: Result<Library, Error>
    let agents: AgentAccess?
    let watchFolder: WatchFolderMonitor?

    init() {
        let support = URL.applicationSupportDirectory.appending(path: "Quire")
        var root = support.appending(path: "Library")
        var seed = 0
        #if DEBUG
        // Demo library: `-seedDemoBooks <n>` uses a separate DemoLibrary folder, seeded once when created.
        // Delete …/Quire/DemoLibrary to re-seed. Real data is never touched.
        seed = UserDefaults.standard.integer(forKey: "seedDemoBooks")
        if seed > 0 { root = support.appending(path: "DemoLibrary") }
        #endif
        let fresh = !FileManager.default.fileExists(atPath: root.path)
        library = Result {
            let library = try Library(root: root)
            if seed > 0, fresh {
                try library.seedSyntheticBooks(seed)
            }
            // A new library starts with the bundled guide.
            if fresh, seed == 0, let guide = Bundle.main.url(forResource: "Quire-Readers-Guide", withExtension: "epub") {
                Task.detached(priority: .utility) { _ = await library.importFiles([guide]) }
            }
            return library
        }
        if case .success(let l) = library {
            LibraryAccessor.shared.activeLibrary = l
            let bridge = ReaderNavigationBridge.shared
            ReaderDetourBridge.shared.onQueueDetour = { req in
                bridge.queue(ReaderJumpRequest(
                    bookId: req.bookId,
                    locatorJSON: req.locatorJSON ?? "",
                    searchFallback: req.searchFallback,
                    isDetour: req.isDetour
                ))
            }
            let runExtras = seed == 0
            Task.detached(priority: .utility) { [l, runExtras] in
                await l.runDeferredStartupMaintenance()
                if runExtras {
                    await SpotlightIndexer.sync(l)
                }
            }
        }
        // The demo library is synthetic: never expose it to agents.
        if case .success(let l) = library, seed == 0 {
            agents = AgentAccess(library: l)
            let monitor = WatchFolderMonitor(library: l)
            monitor.restoreSavedFolder()
            watchFolder = monitor
        } else {
            agents = nil
            watchFolder = nil
        }
    }

    var body: some Scene {
        // A fixed id: without one, macOS saves the window frame under the content's type name, so any change to
        // the root view's modifiers forgot the user's window size (build 12 reopened at 900×450).
        WindowGroup(id: "library") {
            switch library {
            case .success(let library):
                RootView(library: library)
                    .environment(agents)
                    .environment(watchFolder)
            case .failure(let error):
                ContentUnavailableView("Can’t open the library", systemImage: "exclamationmark.triangle",
                                       description: Text(error.localizedDescription))
            }
        }
        .defaultSize(width: 1320, height: 860)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .importExport) {
                CalibreImportCommand()
                WatchFolderCommandGroup(monitor: watchFolder)
            }
            CommandGroup(after: .toolbar) { AppearanceCommand() }
        }
    }
}

private struct AppearanceCommand: View {
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.dark

    var body: some View {
        Picker("Appearance", selection: $appearance) {
            Text("Dark").tag(AppAppearance.dark)
            Text("Light").tag(AppAppearance.light)
        }
    }
}

private struct CalibreImportCommand: View {
    @FocusedValue(\.importCalibre) private var importCalibre

    var body: some View {
        Button("Import calibre Library…") { importCalibre?() }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(importCalibre == nil)
    }
}

enum SidebarItem: Hashable {
    case all, reading, unread, finished, recent
    case collection(id: String, name: String)
    case smartShelf(id: String, name: String)
    case authors, series, tags, highlights, stats
    case upNext
    /// Mac: the MCP screen.
    case agents
}

/// What the book grid shows: a title and a filter.
struct Scope: Hashable {
    var title: String
    var filter: BookQuery.Filter = .all
    var recentOnly = false
}

struct OpenBook: Identifiable { let id: String; var catchUp = false }

struct RootView: View {
    let library: Library
    @State private var selection: SidebarItem? = .all
    @State private var path = NavigationPath()
    @State private var counts = SidebarCounts()
    @State private var reading: OpenBook?
    @State private var problem: Problem?
    @State private var openAfterSheet: String?
    @State private var importer = Importer()
    @State private var collectionActions = SidebarCollectionActions()
    @State private var smartShelves: [SmartShelf] = []
    @State private var smartShelfActions = SidebarSmartShelfActions()
    @State private var intentRouter = QuireIntentRouter.shared
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.dark
    @AppStorage("railExpanded") private var railExpanded = true
    @Environment(AgentAccess.self) private var agents: AgentAccess?
    @Environment(WatchFolderMonitor.self) private var watchFolder: WatchFolderMonitor?
    @State private var pickingDropFolder = false
    /// 0: under 980pt, 1: under 1240pt, 2: wider. A coarse bucket, so a window drag doesn't re-render per pixel.
    @State private var widthClass = 2

    struct Problem { let title, message: String }

    var body: some View {
        content
            .environment(importer)
            .onChange(of: importer.openID) { _, id in
                guard let id else { return }
                importer.openID = nil
                open(id)
            }
            .sheet(item: $importer.report, onDismiss: openPending) { report in
                ImportResults(library: library, result: report) { id in
                    openAfterSheet = id
                    importer.report = nil
                }
            }
            // Closing a book: a soft settle as it goes back on the shelf (opening has its own, in the reader).
            .sensoryFeedback(.impact(weight: .medium, intensity: 1.0), trigger: reading == nil) { old, new in new && !old }
            // Files / Mail / share sheet "Open in Quire", Finder "Open With", deep links: route safely.
            .onOpenURL { url in
                switch QuireDeepLink.parse(url) {
                case .continueReading:
                    Task {
                        if (try? await intentRouter.openMostRecentBook(in: library)) == nil {
                            problem = Problem(title: "No books to continue", message: "Import a book into your library to start reading.")
                        }
                    }
                case .openBook(let bookId):
                    Task {
                        if (try? await library.summary(id: bookId)) != nil {
                            open(bookId)
                        } else {
                            problem = Problem(title: "Book unavailable", message: "This book is no longer in your library.")
                        }
                    }
                case .file(let fileURL):
                    Task { await openFile(fileURL) }
                case .unsupported:
                    break
                }
            }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let bookId = SpotlightIndexer.bookId(from: activity) {
                    open(bookId)
                }
            }
            .onChange(of: intentRouter.pendingRequest, initial: true) {
                if let req = intentRouter.consume() {
                    open(req.bookId, catchUp: req.catchUp)
                }
            }
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"]) // Mac: reuse this window, no new one per file
            // ponytail: on iPad this alert can't present over an open reader (fullScreenCover), so a failed import while
            // reading goes unseen; attach a second alert inside the cover if that turns out to matter.
            .alert(problem?.title ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem?.message ?? "")
            }
    }

    /// Untrusted input: only local files get through, and LibraryCore validates their content.
    private func openFile(_ url: URL) async {
        guard url.isFileURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let result = await library.importFiles([url]).first
        switch result {
        case .imported(let id), .duplicate(let id): open(id)
        case .failed(let reason): problem = Problem(title: "Can’t import this book", message: reason)
        case nil: problem = Problem(title: "Can’t import this book", message: "Nothing was imported.")
        }
    }

    @ViewBuilder private var content: some View {
        // Mac: the reader replaces the window content.
        if let reading {
            ReaderView(library: library, bookId: reading.id, catchUp: reading.catchUp) {
                withAnimation(.smooth(duration: 0.3)) { self.reading = nil }
            }
            .transition(.opacity.combined(with: .scale(0.98)))
        } else {
            split.transition(.opacity)
        }
    }

    private static let scopes: [(String, SidebarItem)] = [("All", .all), ("Reading", .reading), ("Up Next", .upNext), ("Unread", .unread), ("Finished", .finished)]
    private var railCompact: Bool { !railExpanded || widthClass < 2 } // ponytail: a narrow window forces compact; the toggle only matters when wide
    private var railWidth: CGFloat { railCompact ? 68 : 212 }

    private var split: some View {
        NavigationStack(path: $path) {
            detail
                .navigationDestination(for: Scope.self) { libraryView($0) }
                .toolbar(removing: .title)
                .toolbar { macToolbar }
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        .onChange(of: selection) {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { path = NavigationPath() }
        }
        .safeAreaPadding(.leading, railWidth + 28)
        .background(Nocturne.obsidian.ignoresSafeArea())
        .overlay(alignment: .topLeading) { rail }
        .animation(.smooth(duration: 0.25), value: railCompact)
        .onGeometryChange(for: Int.self) { $0.size.width < 980 ? 0 : $0.size.width < 1240 ? 1 : 2 } action: { widthClass = $0 }
        .modifier(SidebarCollectionDialogs(library: library, actions: collectionActions, selection: $selection))
        .modifier(SidebarSmartShelfDialogs(library: library, actions: smartShelfActions, selection: $selection))
        .background {
            Color.clear.fileImporter(isPresented: $pickingDropFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result {
                    do { try watchFolder?.setFolder(url) }
                    catch { problem = Problem(title: "Can’t watch folder", message: error.localizedDescription) }
                }
            }
        }
        .focusedSceneValue(\.chooseDropFolder) { pickingDropFolder = true }
        .task { await library.migrateLegacyReadingDaysIfNeeded() }
        .task { await observeSidebar() }
        .task { await observeSmartShelves() }
        .preferredColorScheme(appearance.scheme)
    }

    @ToolbarContentBuilder private var macToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) { QuireMark().fixedSize() }
            .sharedBackgroundVisibility(.hidden)
        ToolbarItem(placement: .principal) {
            if Self.scopes.contains(where: { $0.1 == (selection ?? .all) }) { scopePicker }
        }
        if let watchFolder {
            ToolbarItem {
                WatchFolderToolbarButton(monitor: watchFolder) { pickingDropFolder = true }
            }
        }
    }

    @ViewBuilder private var scopePicker: some View {
        let binding = Binding<SidebarItem>(get: { selection ?? .all }, set: { selection = $0 })
        if widthClass == 0 {
            Picker("Scope", selection: binding) { ForEach(Self.scopes, id: \.1) { Text($0.0).tag($0.1) } }.pickerStyle(.menu)
        } else {
            Picker("Scope", selection: binding) { ForEach(Self.scopes, id: \.1) { Text($0.0).tag($0.1) } }.pickerStyle(.segmented)
        }
    }

    /// Detached floating rail. Plain buttons, not a List: a List would paint its accent selection over the glass.
    private var rail: some View {
        VStack(spacing: 0) {
            // Target captured at render: the rail's tap-to-open gesture may run first and must not be undone.
            Button { [next = !railExpanded] in railExpanded = next } label: {
                Image(systemName: "sidebar.left").font(.system(size: 14, weight: .medium)).foregroundStyle(Nocturne.textSecondary)
                    .frame(width: 32, height: 28).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("s", modifiers: [.command, .option])
            .help(railCompact ? "Show the sidebar" : "Hide the sidebar")
            .accessibilityLabel(railCompact ? "Show Sidebar" : "Hide Sidebar")
            .frame(maxWidth: .infinity, alignment: railCompact ? .center : .trailing)
            .padding(.horizontal, 10).padding(.top, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    railHeader("Library")
                    railRow("All Books", "books.vertical", .all, counts.all)
                    railRow("Reading", "book", .reading, counts.reading)
                    railRow("Up Next", "text.line.first.and.arrowtriangle.forward", .upNext, counts.upNext)
                    railRow("Unread", "circle", .unread, counts.unread)
                    railRow("Finished", "checkmark.circle", .finished, counts.finished)
                    railRow("Recently Added", "clock", .recent, counts.recentlyAdded)
                    railHeader("Collections")
                    ForEach(counts.collections) { c in
                        railRow(c.name, "rectangle.stack", .collection(id: c.id, name: c.name), c.count)
                            .contextMenu {
                                Button("Rename…", systemImage: "pencil") { collectionActions.beginRename(c) }
                                Button("Delete", systemImage: "trash", role: .destructive) { collectionActions.deleting = c }
                            }
                    }
                    NewCollectionSidebarButton { collectionActions.beginCreate() }
                        .labelStyle(RailLabelStyle(compact: railCompact))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Nocturne.textSecondary)
                        .padding(.horizontal, 10).frame(height: 32)
                        .help("New Collection")
                    railHeader("Smart Shelves")
                    ForEach(smartShelves) { shelf in
                        railRow(shelf.name, "sparkles.rectangle.stack", .smartShelf(id: shelf.id, name: shelf.name), shelf.bookCount ?? 0)
                            .contextMenu {
                                Button("Edit Rules…", systemImage: "slider.horizontal.3") { smartShelfActions.editing = shelf }
                                Button("Delete", systemImage: "trash", role: .destructive) { smartShelfActions.deleting = shelf }
                            }
                    }
                    NewSmartShelfSidebarButton { smartShelfActions.creating = true }
                        .labelStyle(RailLabelStyle(compact: railCompact))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Nocturne.textSecondary)
                        .padding(.horizontal, 10).frame(height: 32)
                        .help("New Smart Shelf")
                    railHeader("Browse")
                    railRow("Authors", "person.2", .authors, counts.authors)
                    railRow("Series", "books.vertical.circle", .series, counts.series)
                    railRow("Tags", "tag", .tags, counts.tags)
                    railRow("Highlights", "highlighter", .highlights, 0)
                    railRow("Reading Stats", "chart.bar.xaxis", .stats, 0)
                }
                .padding(10)
            }
            Rectangle().fill(Nocturne.glassBorder).frame(height: 1)
            VStack(alignment: railCompact ? .center : .leading, spacing: 12) {
                actions
                // ponytail: DailyGoalView has no ring-only form yet; hidden when compact, add a `compact` flag when it does.
                if !railCompact { DailyGoalView(library: library) { selection = .stats } }
                buildLine
            }
            .padding(12)
        }
        .frame(width: railWidth)
        // A click anywhere on the collapsed rail opens it (rows still select).
        .simultaneousGesture(TapGesture().onEnded { if !railExpanded { railExpanded = true } })
        .clipShape(.rect(cornerRadius: 22, style: .continuous))
        .nocturneGlass(cornerRadius: 22)
        .padding(.leading, 14).padding(.vertical, 14)
    }

    @ViewBuilder private func railHeader(_ title: String) -> some View {
        if !railCompact {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(Nocturne.textTertiary)
                .padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 4)
        } else {
            Spacer().frame(height: 8)
        }
    }

    private func railRow(_ title: String, _ icon: String, _ item: SidebarItem, _ count: Int) -> some View {
        let on = selection == item
        return Button { selection = item } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 20)
                if !railCompact {
                    Text(title).lineLimit(1)
                    Spacer(minLength: 4)
                    if count > 0 { Text(count, format: .number).monospacedDigit().font(.system(size: 11)).foregroundStyle(Nocturne.textTertiary) }
                }
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(on ? Nocturne.textPrimary : Nocturne.textSecondary)
            .padding(.horizontal, 10).frame(height: 32)
            .frame(maxWidth: .infinity, alignment: railCompact ? .center : .leading)
            .background(on ? Nocturne.wash.opacity(0.09) : .clear, in: .rect(cornerRadius: 9, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// MCP and appearance as real buttons, above the reading goal (MCP serves the library on localhost).
    @ViewBuilder private var actions: some View {
        let layout = railCompact ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            if let agents {
                RailAction(title: "MCP", icon: "sparkles", dot: agents.running ? Nocturne.syncGreen : nil,
                           compact: railCompact, on: selection == .agents) { selection = .agents }
                    .help(agents.running ? "MCP is on: AI agents can use your library" : "Connect AI agents to your library")
            }
            appearanceToggle
        }
    }

    private var appearanceToggle: some View {
        RailAction(title: appearance == .dark ? "Light Mode" : "Dark Mode", icon: appearance == .dark ? "sun.max" : "moon",
                   dot: nil, compact: true, on: false) { appearance = appearance.toggled }
            .help(appearance == .dark ? "Switch to light mode" : "Switch to dark mode")
    }

    @ViewBuilder private var buildLine: some View {
        #if DEBUG
        if !railCompact { Text("Build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")").font(.caption).foregroundStyle(.secondary) }
        #endif
    }

    private func observeSidebar() async {
        do {
            for try await c in library.observeSidebar() where c != counts {
                counts = c
                if case .collection(let id, let name) = selection {
                    if let match = c.collections.first(where: { $0.id == id }) {
                        if match.name != name { selection = .collection(id: id, name: match.name) }
                    } else {
                        selection = .all
                    }
                }
            }
        } catch {}
    }

    private func observeSmartShelves() async {
        do {
            for try await shelves in library.observeSmartShelves() where shelves != smartShelves {
                smartShelves = shelves
                if case .smartShelf(let id, let name) = selection {
                    if let match = shelves.first(where: { $0.id == id }) {
                        if match.name != name { selection = .smartShelf(id: id, name: match.name) }
                    } else {
                        selection = .all
                    }
                }
            }
        } catch {}
    }

    private func libraryView(_ scope: Scope, root: Bool = false) -> LibraryView {
        LibraryView(library: library, scope: scope, root: root, open: { open($0) }, catchUp: { open($0.id, catchUp: true) })
    }

    @ViewBuilder private var detail: some View {
        if let scope = rootScope {
            // One view for every list: switching keeps the current books on screen until the new list's first page
            // is ready, instead of a new empty view each click.
            libraryView(scope, root: true)
        } else if selection == .highlights {
            GlobalHighlightsView(library: library, openBook: { open($0) })
        } else if selection == .stats {
            ReadingStatsView(library: library)
        } else if selection == .agents {
            if let agents { AgentsScreen(access: agents) }
        } else {
            GroupList(library: library, kind: selection ?? .authors)
        }
    }

    private var rootScope: Scope? {
        switch selection ?? .all {
        case .all: Scope(title: "All Books")
        case .reading: Scope(title: "Reading", filter: .status(.reading))
        case .unread: Scope(title: "Unread", filter: .status(.unread))
        case .finished: Scope(title: "Finished", filter: .status(.finished))
        case .recent: Scope(title: "Recently Added", recentOnly: true)
        case .upNext: Scope(title: "Up Next", filter: .upNext)
        case .collection(let id, let name): Scope(title: name, filter: .collection(id: id))
        case .smartShelf(let id, let name):
            if let shelf = smartShelves.first(where: { $0.id == id }) {
                Scope(title: shelf.name, filter: .smartShelf(shelf.definition))
            } else {
                Scope(title: name, filter: .smartShelf(SmartShelfDefinition()))
            }
        case .authors, .series, .tags, .highlights, .stats, .agents: nil
        }
    }

    /// Wait for the import sheet to close before presenting the reader.
    private func openPending() {
        defer { openAfterSheet = nil }
        if let id = openAfterSheet { open(id) }
    }

    private func open(_ bookId: String, catchUp: Bool = false) {
        withAnimation(.smooth(duration: 0.35)) { reading = OpenBook(id: bookId, catchUp: catchUp) }
    }
}

private extension Library {
    @MainActor
    func migrateLegacyReadingDaysIfNeeded() async {
        // Only the real library: the DEBUG demo and screenshot libraries must not take the user's reading history.
        guard root.lastPathComponent == "Library" else { return }
        let legacy = ReadingLog.shared.legacyDays
        guard !legacy.isEmpty, (try? await migrateLegacyReadingDays(legacy)) != nil else { return }
        ReadingLog.shared.clearLegacyDays()
    }
}

/// Rail footer labels: icon only when the rail is compact.
private struct RailLabelStyle: LabelStyle {
    let compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        if compact { configuration.icon } else { Label(configuration) }
    }
}

/// Authors, Series or Tags as a grid of cover-stack cards; each card drills into the filtered grid.
struct GroupList: View {
    let library: Library
    let kind: SidebarItem
    @State private var groups: [SeriesCard] = []
    @State private var shown: [SeriesCard] = [] // `groups` filtered by `search`, recomputed only when either changes
    @State private var loaded = false
    @State private var search = ""
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        ScrollView {
            (Text(title).font(.system(size: 22, weight: .semibold)).foregroundStyle(Nocturne.textPrimary)
                + Text(" · \(shown.count) titles").font(.system(size: 22)).foregroundStyle(Nocturne.textSecondary))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28).padding(.top, 28)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: sizeClass == .compact ? 220 : 300), spacing: 24, alignment: .top)], spacing: 24) {
                ForEach(shown) { g in
                    NavigationLink(value: scope(g)) {
                        SeriesCardView(card: g, library: library, showAuthor: kind == .series)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(28)
        }
        .background(Nocturne.obsidian)
        .toolbar(removing: .title)
        .overlay {
            if loaded && shown.isEmpty {
                if search.isEmpty {
                    ContentUnavailableView("No \(title.lowercased())", systemImage: "books.vertical")
                } else {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .modifier(ColumnTitle(title: title, subtitle: groups.count.formatted(), root: true))
        .searchable(text: $search, prompt: "Filter \(title.lowercased())")
        .onChange(of: search) { shown = filtered() }
        .onChange(of: kind) { groups = []; shown = []; search = ""; loaded = false } // the sidebar switched list; no view rebuild does it for us
        .task(id: kind) {
            let kind = kind
            do {
                for try await g in library.observe({ db in
                    switch kind {
                    case .series: try BookQuery().seriesCards(db)
                    case .tags: try Library.tagCards(db)
                    default: try Library.authorCards(db)
                    }
                }) where g != groups || !loaded { groups = g; shown = filtered(); loaded = true }
            } catch {}
        }
    }

    private func filtered() -> [SeriesCard] {
        search.isEmpty ? groups : groups.filter { $0.name.localizedStandardContains(search) }
    }

    private var title: String {
        switch kind { case .series: "Series"; case .tags: "Tags"; default: "Authors" }
    }

    private func scope(_ g: SeriesCard) -> Scope {
        switch kind {
        case .series: Scope(title: g.name, filter: .series(g.name))
        case .tags: Scope(title: g.name, filter: .tag(g.name))
        default: Scope(title: g.name, filter: .author(g.name))
        }
    }
}

/// A sidebar action button: icon, title and a status dot, on a visible glass key so it reads as a button.
struct RailAction: View {
    let title: String
    let icon: String
    let dot: Color?
    let compact: Bool
    let on: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 13, weight: .medium))
                if !compact { Text(title).font(.system(size: 13, weight: .semibold)) }
            }
            .foregroundStyle(on ? Nocturne.textPrimary : Nocturne.textSecondary)
            .frame(maxWidth: compact ? 40 : .infinity).frame(height: 34)
            .background(Nocturne.wash.opacity(on ? 0.12 : hovering ? 0.09 : 0.05), in: .rect(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(on ? Nocturne.gold.opacity(0.5) : Nocturne.glassBorder, lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                if let dot { Circle().fill(dot).frame(width: 6, height: 6).shadow(color: dot, radius: 3).padding(6) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
