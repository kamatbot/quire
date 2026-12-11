// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import ReaderKit
import SwiftUI

@main
struct QuireApp: App {
    let library: Result<Library, Error>
    let agents: AgentAccess?

    init() {
        let support = URL.applicationSupportDirectory.appending(path: "Quire")
        var root = support.appending(path: "Library")
        var seed = 0
        #if DEBUG
        // Performance work only: `-seedDemoBooks <n>` uses a separate DemoLibrary folder, seeded once when created.
        // Delete …/Quire/DemoLibrary to re-seed. Real data is never touched.
        seed = UserDefaults.standard.integer(forKey: "seedDemoBooks")
        if seed > 0 { root = support.appending(path: "DemoLibrary") }
        #endif
        let fresh = !FileManager.default.fileExists(atPath: root.path)
        library = Result {
            let library = try Library(root: root)
            if seed > 0, fresh {
                let start = ContinuousClock.now
                try library.seedSyntheticBooks(seed)
                Perf.log.notice("seeded \(seed) demo books in \(Perf.ms(.now - start), format: .fixed(precision: 0), privacy: .public) ms")
            }
            return library
        }
        // The demo library is synthetic: never expose it to agents.
        if case .success(let l) = library, seed == 0 { agents = AgentAccess(library: l) } else { agents = nil }
    }

    var body: some Scene {
        WindowGroup {
            switch library {
            case .success(let library):
                RootView(library: library).environment(agents)
            case .failure(let error):
                ContentUnavailableView("Can’t open the library", systemImage: "exclamationmark.triangle",
                                       description: Text(error.localizedDescription))
            }
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .importExport) {
                CalibreImportCommand()
            }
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
    case all, reading, unread, finished, recent, collection(id: String, name: String), authors, series, tags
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
    @State private var collectionActions = SidebarCollectionActions()
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("railExpanded") private var railExpanded = true
    @Environment(AgentAccess.self) private var agents: AgentAccess?
    /// 0: under 980pt, 1: under 1240pt, 2: wider. A coarse bucket, so a window drag doesn't re-render per pixel.
    @State private var widthClass = 2

    struct Problem { let title, message: String }

    var body: some View {
        content
            // Closing a book: a soft settle as it goes back on the shelf (opening has its own, in the reader).
            .sensoryFeedback(.impact(weight: .medium, intensity: 1.0), trigger: reading == nil) { old, new in new && !old }
            // Files / Mail / share sheet "Open in Quire", Finder "Open With": import, then read.
            .onOpenURL { url in Task { await openFile(url) } }
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"]) // Mac: reuse this window, no new one per file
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
        // iOS hands us a copy in Documents/Inbox; that copy is ours to remove, imported or not. Never touch a file elsewhere.
        let inbox = URL.documentsDirectory.appending(path: "Inbox").resolvingSymlinksInPath().standardizedFileURL
        if url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == inbox {
            try? FileManager.default.removeItem(at: url)
        }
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
        .task { await observeSidebar() }
        .preferredColorScheme(.dark)
    }

    @ToolbarContentBuilder private var macToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) { QuireMark().fixedSize() }
            .sharedBackgroundVisibility(.hidden)
        ToolbarItem(placement: .principal) {
            if Self.scopes.contains(where: { $0.1 == (selection ?? .all) }) { scopePicker }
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
                    railHeader("Browse")
                    railRow("Authors", "person.2", .authors, counts.authors)
                    railRow("Series", "books.vertical.circle", .series, counts.series)
                    railRow("Tags", "tag", .tags, counts.tags)
                }
                .padding(10)
            }
            Rectangle().fill(Nocturne.glassBorder).frame(height: 1)
            VStack(alignment: railCompact ? .center : .leading, spacing: 12) {
                actions
                // ponytail: DailyGoalView has no ring-only form yet; hidden when compact, add a `compact` flag when it does.
                if !railCompact { DailyGoalView() }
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
            .background(on ? Color.white.opacity(0.09) : .clear, in: .rect(cornerRadius: 9, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// MCP as a real button, above the reading goal.
    @ViewBuilder private var actions: some View {
        if let agents {
            RailAction(title: "MCP", icon: "sparkles", dot: agents.running ? Nocturne.syncGreen : nil,
                       compact: railCompact, on: selection == .agents) { selection = .agents }
                .help(agents.running ? "MCP is on: AI agents can use your library" : "Connect AI agents to your library")
        }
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

    private func libraryView(_ scope: Scope, root: Bool = false) -> LibraryView {
        LibraryView(library: library, scope: scope, root: root, open: { open($0) }, catchUp: { open($0.id, catchUp: true) })
    }

    @ViewBuilder private var detail: some View {
        if let scope = rootScope {
            // One view for every list: switching keeps the current books on screen until the new list's first page
            // is ready, instead of a new empty view each click.
            libraryView(scope, root: true)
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
        case .authors, .series, .tags, .agents: nil
        }
    }

    private func open(_ bookId: String, catchUp: Bool = false) {
        withAnimation(.smooth(duration: 0.35)) { reading = OpenBook(id: bookId, catchUp: catchUp) }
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
            .background(Color.white.opacity(on ? 0.12 : hovering ? 0.09 : 0.05), in: .rect(cornerRadius: 10, style: .continuous))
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
