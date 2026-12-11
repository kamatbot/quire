// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import SwiftUI
import WebKit

typealias PlatformRepresentable = NSViewRepresentable

struct WebViewHost: PlatformRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

struct EPUBReaderView: View {
    @Bindable var model: EPUBReaderModel
    var catchUp = false
    let onClose: () -> Void

    @State private var showSettings = false
    @State private var showTOC = false
    @State private var showSearch = false
    @State private var searchQuery = ""
    @State private var showHighlights = false
    @State private var scrub: Double?
    @State private var scrubTask: Task<Void, Never>?
    /// Focus mode (in memory only): chrome and footer hidden, elapsed time in a small pill.
    @State private var focusStart: Date?
    @State private var companion = CompanionModel()
    /// Auto Intelligence: nil until the reader has been asked (once, in the first book opened).
    @AppStorage(CompanionModel.autoKey) private var autoIntelligence: Bool?
    @State private var askAuto = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Where the dock sits; the user drags it to any corner (per device).
    @AppStorage("ReaderKit.dockCorner") private var dockCorner = DockCorner.bottomLeading
    @State private var dockDrag = CGSize.zero
    @State private var bookmarkTaps = 0
    @State private var chromeSize = CGSize.zero
    /// 56 for the one-row dock, taller when it wraps to two rows.
    @State private var dockHeight: CGFloat = 56
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    private let landed = true
    private var textShown: Bool { model.isReady && landed }

    var body: some View {
        ZStack {
            palette.color.ignoresSafeArea()
            WebViewHost(webView: model.webView)
                .ignoresSafeArea(edges: .vertical) // not horizontal: the companion inspector must narrow the page
                .overlay { if model.isReady { turnZones } }
                .overlay { if let c = model.curl { PageCurlOverlay(curl: c, color: palette.color) { model.endCurl(c.id) } } }
                .opacity(textShown ? 1 : 0)
                .animation(.easeOut(duration: 0.3), value: textShown) // fades in over the second half of the zoom
            if model.showingEnd {
                EndOfBookView(model: model) { closeBook() }
                .transition(.opacity)
            } else if model.chromeVisible { chrome.transition(.opacity) }
            else {
                if let focusStart { focusPill(since: focusStart) } else if textShown { footer }
                Button("Search in book") {
                    model.chromeVisible = true
                    Task { @MainActor in showSearch = true }
                }
                .keyboardShortcut("f")
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.chromeVisible)
        .animation(.easeInOut(duration: 0.35), value: model.showingEnd)
        // Small physical moments: panels opening, a bookmark tucked in, the dock snapping, the last page.
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.8), trigger: showSettings) { _, open in open }
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.9), trigger: companion.isPresented) { _, open in open }
        .sensoryFeedback(.impact(weight: .medium, intensity: 1.0), trigger: bookmarkTaps)
        .sensoryFeedback(.impact(weight: .heavy, intensity: 0.8), trigger: dockCorner)
        .sensoryFeedback(.success, trigger: model.showingEnd) { _, end in end }
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .onChange(of: systemScheme) { model.systemDark = systemScheme == .dark }
        .onChange(of: scenePhase) {
            if scenePhase != .active { Task { await model.flush() } }
        }
        .onChange(of: model.chromeVisible) {
            if model.chromeVisible { focusStart = nil } else { showSettings = false; showSearch = false }
        }
        .onAppear { companion.attach(model) } // adds "Who Is This?" and "Explain" to the selection menu
        .companionInspector(companion, palette: palette, typeface: model.settings.typeface)
        .task(id: model.isReady) { // Catch Me Up from the library: run once the saved position is restored
            guard catchUp, model.isReady, !companion.isPresented else { return }
            companion.isPresented = true
            companion.catchMeUp()
        }
        .task(id: model.isReady) { // Auto Intelligence: ask once, a moment after the first book opens
            guard model.isReady, autoIntelligence == nil, !catchUp, Companion.unavailableReason == nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled, autoIntelligence == nil, !companion.isPresented, !model.showingEnd { askAuto = true }
        }
        // Auto Intelligence: a pass for each chapter reached, after 10 s on it; any change (a tool runs, the panel
        // opens, the app goes to the background) cancels it and the next pass picks up from the caches.
        .task(id: [model.spineIndex, model.isReady ? 1 : 0, companion.isPresented ? 1 : 0, companion.isWorking ? 1 : 0,
                   autoIntelligence == true ? 1 : 0, scenePhase == .active ? 1 : 0, model.showingEnd ? 1 : 0]) {
            guard autoIntelligence == true, model.isReady, scenePhase == .active, !model.showingEnd,
                  !companion.isPresented, !companion.isWorking else { return }
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { await companion.prepare() }
        }
        .overlay(alignment: .topTrailing) {
            if askAuto {
                AutoIntelligencePrompt { autoIntelligence = $0; askAuto = false }
                    .padding(.top, 12).padding(.trailing, 20)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.35), value: askAuto)
        .task(id: askAuto) { // unanswered, it slips away after a while and a later book asks again
            guard askAuto else { return }
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { askAuto = false }
        }
        .onDisappear {
            scrubTask?.cancel()
            Task { await model.flush() }
        }
        .confirmationDialog("Open link in browser?", isPresented: Binding(
            get: { model.externalLink != nil }, set: { if !$0 { model.externalLink = nil } }
        ), titleVisibility: .visible) {
            Button("Open \(model.externalLink?.host() ?? "Link")") {
                if let url = model.externalLink { openURL(url) }
                model.externalLink = nil
            }
            Button("Cancel", role: .cancel) { model.externalLink = nil }
        } message: {
            Text(model.externalLink?.absoluteString ?? "")
        }
        .sheet(item: $model.editingAnnotation) { state in
            AnnotationEditorSheet(model: model, initial: state)
        }
    }


    // MARK: - Quiet footer & Focus

    /// Always-on footer inside the page's bottom margin (the dock shows the same while the chrome is up).
    private var footer: some View {
        let page = model.settings.pageLayout == .scroll ? "" : "Page \(model.position.page + 1) of \(model.position.pages) · "
        return HStack(spacing: 12) {
            Text(model.chapterTitle ?? "").lineLimit(1)
            Spacer(minLength: 12)
            if companion.ready { // Auto Intelligence is ready: a soft glint, breathing twice, until the panel opens
                Image(systemName: "sparkles")
                    .symbolEffect(.breathe, options: .repeat(2), isActive: !reduceMotion)
                    .transition(.opacity)
            }
            Text("\(page)\(Int((model.progress * 100).rounded()))% · \(model.timeLeft)")
                .monospacedDigit().lineLimit(1).fixedSize()
        }
        .font(.caption2)
        .foregroundStyle(Color(hex: palette.foreground).opacity(0.55))
        .padding(.horizontal, max(model.settings.margins.points, 24))
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(reduceMotion ? nil : .easeInOut(duration: 1.2), value: companion.ready)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func focusPill(since start: Date) -> some View {
        Button { focusStart = nil } label: {
            TimelineView(.periodic(from: start, by: 1)) { ctx in
                let s = max(0, Int(ctx.date.timeIntervalSince(start)))
                Text("Focus · \(s / 60):\(String(format: "%02d", s % 60))").monospacedDigit()
            }
            .font(.caption)
            .padding(.horizontal, 14)
            .frame(height: 44)
        }
        .buttonStyle(.plain)
        .glassEffect(in: .capsule)
        .accessibilityLabel("End focus")
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 12)
    }

    private var palette: ReaderSettings.Palette { model.palette }

    // MARK: - Chrome

    private func closeBook() {
        Task { await model.flush(); onClose() }
    }

    private var chrome: some View {
        ZStack {
            topRow.frame(maxHeight: .infinity, alignment: .top)
            // Dock and Aa panel are placed by alignment (not stack order) so the dock keeps its identity and
            // animates to a new corner. The panel opens on the dock's page side: below it at the top, above at the bottom.
            if showSettings {
                settingsPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: dockCorner.alignment)
                    .padding(dockInsets)
                    .padding(dockCorner.top ? .top : .bottom, dockHeight + 12)
                    .transition(reduceMotion ? .opacity : .move(edge: dockCorner.top ? .top : .bottom).combined(with: .opacity))
            }
            toolbar
                .offset(dockDrag)
                .gesture(DragGesture(minimumDistance: 12, coordinateSpace: .named("chrome"))
                    .onChanged { showSettings = false; dockDrag = $0.translation }
                    .onEnded { drag in
                        let end = drag.predictedEndLocation
                        withAnimation(.snappy(duration: 0.3)) {
                            dockCorner = DockCorner(top: end.y < chromeSize.height / 2, leading: end.x < chromeSize.width / 2)
                            dockDrag = .zero
                        }
                    })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: dockCorner.alignment)
                .padding(dockInsets)
        }
        .coordinateSpace(.named("chrome"))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { chromeSize = $0 }
        .animation(.snappy(duration: 0.25), value: showSettings)
    }

    /// The outer 15% of each side, full height, turns the page natively. WebKit's click (the page's own tap zones)
    /// gets swallowed by a slight finger drag, a link or highlight near the edge, or a leftover selection.
    private var turnZones: some View {
        GeometryReader { g in
            HStack(spacing: 0) {
                turnZone(width: g.size.width * 0.15, forward: model.settings.tapZones != .rightForward)
                Spacer(minLength: 0)
                turnZone(width: g.size.width * 0.15, forward: model.settings.tapZones != .leftForward)
            }
        }
        .ignoresSafeArea(edges: .vertical) // right into the corners, like the page itself
    }

    private func turnZone(width: CGFloat, forward: Bool) -> some View {
        Color.clear
            .frame(width: width)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { d in
                let dx = d.translation.width, dy = d.translation.height
                // A horizontal swipe that starts here turns like a swipe anywhere else; anything short is a tap.
                if abs(dx) > 40, abs(dx) > 2 * abs(dy) { Task { dx < 0 ? await model.next() : await model.previous() } }
                else if hypot(dx, dy) < 30 { Task { forward ? await model.next() : await model.previous() } }
            })
            .accessibilityHidden(true)
    }

    /// Top corners sit below the close button's row.
    private var dockInsets: EdgeInsets {
        EdgeInsets(top: dockCorner.top ? 72 : 24, leading: 24, bottom: 24, trailing: 24)
    }

    @ViewBuilder private var settingsPanel: some View {
        SettingsPanel(settings: $model.settings)
    }

    private var topRow: some View {
        VStack(spacing: 0) {
            ZStack {
                Text([model.title, model.chapterTitle].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 80)
                HStack {
                    Button(action: closeBook) {
                        Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(in: .circle)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Close book")
                    Spacer()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }
    }

    private var toolbar: some View {
        let shown = scrub ?? model.progress
        return DockLayout {
            HStack(spacing: 4) {
                Button { showTOC.toggle() } label: {
                    Image(systemName: "list.bullet").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Contents")
                .popover(isPresented: $showTOC, arrowEdge: .top) { toc.frame(width: 320, height: 480) }
                Button { showHighlights.toggle() } label: {
                    Image(systemName: "highlighter").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Highlights")
                .popover(isPresented: $showHighlights, arrowEdge: .top) {
                    HighlightsList(model: model) { showHighlights = false }.frame(width: 340, height: 480)
                }
                Button { bookmarkTaps += 1; Task { await model.toggleBookmark() } } label: {
                    Image(systemName: model.pageBookmarks.isEmpty ? "bookmark" : "bookmark.fill").frame(width: 44, height: 44)
                }
                .accessibilityLabel(model.pageBookmarks.isEmpty ? "Add bookmark" : "Remove bookmark")
            }
            HStack(spacing: 4) {
                Slider(value: Binding(get: { shown }, set: {
                    scrub = $0
                    scrubTo($0, after: .milliseconds(300))
                }), in: 0...1) { editing in
                    guard !editing, let target = scrub else { return }
                    scrubTo(target)
                }
                .background { ChapterTicks(fractions: model.chapterTicks) }
                .frame(minWidth: 120, maxWidth: 420)
                .padding(.horizontal, 8)
                .accessibilityLabel("Position in book")
                Text("\(Int((shown * 100).rounded()))% · \(model.timeLeft(at: shown))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            HStack(spacing: 4) {
                Button { showSearch.toggle() } label: {
                    Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Search in book")
                .keyboardShortcut("f")
                .popover(isPresented: $showSearch, arrowEdge: .top) { search.frame(width: 360, height: 480) }
                Button {
                    focusStart = .now
                    model.chromeVisible = false
                } label: {
                    Image(systemName: "moon").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Focus")
                CompanionButton(companion: companion)
                Button { showSettings.toggle() } label: {
                    Text("Aa").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Reading settings")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .frame(minHeight: 56)
        // Type-erased so switching rows keeps the dock's identity (open sheets, an in-progress drag).
        .glassEffect(in: dockHeight > 56 ? AnyShape(.rect(cornerRadius: 28)) : AnyShape(.capsule))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
    }

    private var toc: some View {
        TOCList(rows: model.tocRows, current: model.currentTOCRow, bookmarks: model.bookmarks) { row in
            showTOC = false
            guard let spine = row.spineIndex else { return }
            Task { await model.go(toSpine: spine, fragment: row.fragment) }
        } pickBookmark: { bookmark in
            showTOC = false
            Task { await model.go(to: bookmark) }
        } deleteBookmark: { bookmark in
            Task { await model.deleteAnnotation(id: bookmark.id) }
        }
    }

    private var search: some View {
        SearchView(model: model, query: $searchQuery) { hit, q in
            showSearch = false
            Task { await model.go(to: hit, query: q) }
        }
    }

    /// Value changes can arrive with no editing-end callback (accessibility adjustments), so every change also commits by itself once the value has been still for a moment.
    private func scrubTo(_ target: Double, after delay: Duration = .zero) {
        scrubTask?.cancel()
        scrubTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await model.go(toProgress: target)
            if scrub == target { scrub = nil }
        }
    }
}

// MARK: - Table of contents

struct TOCList: View {
    let rows: [TOCRow]
    let current: Int?
    let bookmarks: [Bookmark]
    let pick: (TOCRow) -> Void
    let pickBookmark: (Bookmark) -> Void
    let deleteBookmark: (Bookmark) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            // List (not a stack) because bookmarks need swipe-to-delete; rows keep the old look.
            List {
                ForEach(rows) { row in
                    Button { pick(row) } label: {
                        Text(row.title.isEmpty ? "Untitled" : row.title)
                            .fontWeight(row.id == current ? .semibold : .regular)
                            .foregroundStyle(row.id == current ? Color.accentColor : row.spineIndex == nil ? .secondary : .primary)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.leading, 20 + CGFloat(min(row.depth, 4)) * 16)
                            .padding(.trailing, 20)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(row.spineIndex == nil)
                    .id(row.id)
                    .plainRow()
                }
                if !bookmarks.isEmpty {
                    Section {
                        ForEach(bookmarks) { b in
                            Button { pickBookmark(b) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    if !b.text.isEmpty { Text(b.text).font(.subheadline).lineLimit(2) }
                                    Text(b.chapter).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 4)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) { deleteBookmark(b) } label: { Label("Delete", systemImage: "trash") }
                            }
                            .plainRow()
                        }
                    } header: {
                        Text("Bookmarks").font(.headline).padding(.horizontal, 20).padding(.top, 8)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
        }
    }
}

private extension View {
    func plainRow() -> some View { listRowInsets(EdgeInsets()).listRowSeparator(.hidden) }
}

/// Chapter starts under the scrubber's track. Decoration only; one Canvas however many chapters the book has.
struct ChapterTicks: View {
    let fractions: [Double]
    // ponytail: assumes the slider thumb travels inset by ~14 pt at each end; measure the real track if it drifts.
    static let inset: CGFloat = 14

    var body: some View {
        Canvas { ctx, size in
            for x in Self.positions(fractions, width: size.width) {
                let tick = CGRect(x: x - 0.75, y: size.height / 2 - 4.5, width: 1.5, height: 9)
                ctx.fill(Capsule().path(in: tick), with: .style(.secondary.opacity(0.55)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Tick x positions across `width`, skipping any closer than `minGap` to the previous drawn tick
    /// (a 500-chapter book would otherwise paint a solid bar).
    static func positions(_ fractions: [Double], width: CGFloat, minGap: CGFloat = 6) -> [CGFloat] {
        var xs: [CGFloat] = []
        for f in fractions {
            let x = inset + f * (width - 2 * inset)
            if let last = xs.last, abs(x - last) < minGap { continue }
            xs.append(x)
        }
        return xs
    }
}

/// The reader dock: three children, leading buttons · scrubber (slider + progress label) · trailing buttons.
/// One row, laid out as `HStack(spacing: 4)` would, when the scrubber still gets its minimum width; otherwise two rows
/// in the same dock, scrubber on top, the buttons below. Children keep their identity in both arrangements, so a
/// resize mid-drag or with a sheet open only moves them.
struct DockLayout: Layout {
    private let spacing: CGFloat = 4, rowHeight: CGFloat = 44, inset: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (lead, scrub, trail) = (subviews[0].sizeThatFits(.unspecified), subviews[1], subviews[2].sizeThatFits(.unspecified))
        let buttons = lead.width + spacing + trail.width
        if let rest = oneRowScrubberWidth(proposal.width, subviews) {
            let s = scrub.sizeThatFits(ProposedViewSize(width: rest, height: nil))
            return CGSize(width: buttons + spacing + s.width, height: max(lead.height, s.height, trail.height))
        }
        let s = scrub.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: max(s.width, buttons), height: 2 * inset + max(rowHeight, s.height) + max(lead.height, trail.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (lead, scrub, trail) = (subviews[0], subviews[1], subviews[2])
        let leadSize = lead.sizeThatFits(.unspecified), trailSize = trail.sizeThatFits(.unspecified)
        if let rest = oneRowScrubberWidth(proposal.width, subviews) {
            let s = scrub.sizeThatFits(ProposedViewSize(width: rest, height: nil))
            var x = bounds.minX
            lead.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(leadSize))
            x += leadSize.width + spacing
            scrub.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(s))
            x += s.width + spacing
            trail.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(trailSize))
            return
        }
        let s = scrub.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        let topHeight = max(rowHeight, s.height)
        scrub.place(at: CGPoint(x: bounds.midX, y: bounds.minY + inset + topHeight / 2), anchor: .center, proposal: ProposedViewSize(s))
        let y = bounds.minY + inset + topHeight + max(leadSize.height, trailSize.height) / 2
        let x = bounds.midX - (leadSize.width + spacing + trailSize.width) / 2
        lead.place(at: CGPoint(x: x, y: y), anchor: .leading, proposal: ProposedViewSize(leadSize))
        trail.place(at: CGPoint(x: x + leadSize.width + spacing, y: y), anchor: .leading, proposal: ProposedViewSize(trailSize))
    }

    /// Width left for the scrubber in one row, or nil when even its minimum (slider floor + label) does not fit.
    private func oneRowScrubberWidth(_ width: CGFloat?, _ subviews: Subviews) -> CGFloat? {
        let rest = (width ?? .infinity) - subviews[0].sizeThatFits(.unspecified).width - subviews[2].sizeThatFits(.unspecified).width - 2 * spacing
        return subviews[1].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width <= rest ? rest : nil
    }
}

// MARK: - Reading settings

struct SettingsPanel: View {
    @Binding var settings: ReaderSettings
    @State private var tab = Tab.style
    @AppStorage(CompanionModel.autoKey) private var autoIntelligence: Bool?
    @State private var editingGeminiKey = false

    private enum Tab: String, CaseIterable, Identifiable {
        case style = "Style", layout = "Layout", controls = "Controls"
        var id: Self { self }
    }

    var body: some View {
        // Sized to its content (the current tab); scrolls only when the window is too short for it.
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }.scrollBounceBehavior(.basedOnSize)
        }
        .font(.subheadline)
        .frame(width: 360)
        .glassEffect(in: .rect(cornerRadius: 22))
        .sensoryFeedback(.impact(weight: .light, intensity: 1.0), trigger: tab)
        .sensoryFeedback(.impact(weight: .light, intensity: 1.0), trigger: settings.theme)
        .sensoryFeedback(.impact(weight: .light, intensity: 1.0), trigger: settings.typeface)
        .sensoryFeedback(.impact(weight: .light, intensity: 1.0), trigger: settings.pageTurn)
        .sensoryFeedback(.impact(weight: .medium, intensity: 1.0), trigger: settings.paper)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Settings", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch tab {
            case .style: style
            case .layout: layout
            case .controls: controls
            }
        }
        .padding(18)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Style

    @ViewBuilder private var style: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(ReaderSettings.Theme.allCases) { t in
                // A textured paper brings its own colours, so a theme is "on" only on smooth paper; picking one goes back to it.
                let p = settings.palette(t), on = settings.theme == t && settings.paper == .smooth
                Button { settings.theme = t; settings.paper = .smooth } label: {
                    VStack(spacing: 4) {
                        Text("Aa").font(.title3.weight(.semibold))
                            .foregroundStyle(Color(hex: p.foreground))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(p.color, in: .rect(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(on ? Color.accentColor : .secondary.opacity(0.4), lineWidth: on ? 3 : 1))
                        Text(t.name).font(.caption2).lineLimit(1).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.name)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ReaderSettings.Paper.allCases) { pp in
                    let on = settings.paper == pp
                    Button { settings.paper = pp } label: {
                        HStack(spacing: 8) {
                            PaperSwatch(paper: pp, color: (pp.palette ?? settings.palette(settings.theme)).color)
                                .clipShape(RoundedRectangle(cornerRadius: 4)).frame(width: 22, height: 28)
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.secondary.opacity(0.5), lineWidth: 0.5))
                            Text(pp.name).font(.subheadline)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                        .foregroundStyle(.primary)
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(on ? Color.accentColor : .secondary.opacity(0.4), lineWidth: on ? 3 : 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(pp.name)
                    .accessibilityHint(pp.blurb)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
        if settings.theme == .custom && settings.paper == .smooth {
            ColorPicker("Background", selection: hex(\.customBackground), supportsOpacity: false)
            ColorPicker("Text", selection: hex(\.customText), supportsOpacity: false)
        }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ReaderSettings.Typeface.allCases) { f in
                    let on = settings.typeface == f
                    Button { settings.typeface = f } label: {
                        Text(f.name)
                            .font(previewFont(f))
                            .padding(.horizontal, 12)
                            .frame(height: 44)
                            .foregroundStyle(on ? .white : .primary)
                            .background(on ? Color.accentColor : .clear, in: .rect(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.secondary.opacity(on ? 0 : 0.4)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        HStack {
            Text("Text size")
            Spacer()
            Button { settings.fontSize = max(ReaderSettings.fontSizes.lowerBound, settings.fontSize - 1) } label: {
                Text("A\u{2212}").font(.footnote).frame(width: 52, height: 44)
            }
            .accessibilityLabel("Smaller text")
            Text("\(Int(settings.fontSize)) pt").monospacedDigit().foregroundStyle(.secondary).frame(width: 48)
            Button { settings.fontSize = min(ReaderSettings.fontSizes.upperBound, settings.fontSize + 1) } label: {
                Text("A+").font(.title3).frame(width: 52, height: 44)
            }
            .accessibilityLabel("Larger text")
        }
        .buttonStyle(.bordered)
        .buttonRepeatBehavior(.enabled)
    }

    // MARK: Layout

    @ViewBuilder private var layout: some View {
        row("Page layout", $settings.pageLayout)
        row("Line spacing", $settings.spacing)
        row("Margins", $settings.margins)
        row("Indent", $settings.indent)
        row("Paragraph spacing", $settings.paragraphSpacing)
        Toggle("Drop caps", isOn: $settings.dropCap)
        Toggle("Justify", isOn: $settings.justify)
        Toggle("Hyphenation", isOn: $settings.hyphenate)
    }

    // MARK: Controls

    @ViewBuilder private var controls: some View {
        let scrolling = settings.pageLayout == .scroll
        HStack {
            Text("Page turn")
            Spacer()
            Picker("Page turn", selection: Binding(get: { settings.pageTurn == .scroll ? .curl : settings.pageTurn },
                                                   set: { settings.pageTurn = $0 })) {
                Text("Curl").tag(ReaderSettings.PageTurn.curl)
                Text("Slide").tag(ReaderSettings.PageTurn.slide)
                Text("Instant").tag(ReaderSettings.PageTurn.instant)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)
            .disabled(scrolling)
        }
        HStack {
            Text("Tap to turn")
            Spacer()
            Picker("Tap to turn", selection: $settings.tapZones) {
                ForEach(ReaderSettings.TapZones.allCases) { Text($0.name).tag($0) }
            }
            .labelsHidden()
            .accessibilityHint("Which side of the page goes forward")
        }
        .frame(minHeight: 44)
        Toggle("Match system appearance", isOn: $settings.matchSystem)
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Auto Intelligence", isOn: Binding(get: { autoIntelligence ?? false }, set: { autoIntelligence = $0 }))
            Text("Prepares the reading companion in the background as you read, on this device.")
                .font(.caption).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 4) {
            Button { editingGeminiKey = true } label: {
                HStack {
                    Text("Gemini API Key").foregroundStyle(.primary)
                    Spacer()
                    Text(Gemini.key == nil ? "Add" : "Added").foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Text("Your own key paints character portraits and the world map.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $editingGeminiKey) { GeminiKeySheet() }
    }

    private func hex(_ key: WritableKeyPath<ReaderSettings, String>) -> Binding<Color> {
        Binding(get: { Color(hex: settings[keyPath: key]) },
                set: { settings[keyPath: key] = ReaderSettings.validHex($0.hex) ?? settings[keyPath: key] })
    }

    private func previewFont(_ f: ReaderSettings.Typeface) -> Font { f == .publisher ? .subheadline : f.font(size: 15) }


    private func row<T: CaseIterable & Identifiable & Hashable & RawRepresentable>(_ label: String, _ value: Binding<T>) -> some View
    where T.AllCases: RandomAccessCollection, T.RawValue == String {
        HStack {
            Text(label)
            Spacer()
            Picker(label, selection: value) {
                ForEach(T.allCases) { Text($0.rawValue.capitalized).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)
        }
    }
}

/// The reader dock's corner; the drag ends in the quarter of the screen it was thrown towards.
enum DockCorner: String {
    case topLeading, topTrailing, bottomLeading, bottomTrailing

    init(top: Bool, leading: Bool) {
        self = top ? (leading ? .topLeading : .topTrailing) : (leading ? .bottomLeading : .bottomTrailing)
    }

    var top: Bool { self == .topLeading || self == .topTrailing }
    var leading: Bool { self == .topLeading || self == .bottomLeading }
    var alignment: Alignment {
        Alignment(horizontal: leading ? .leading : .trailing, vertical: top ? .top : .bottom)
    }
}

/// A thumbnail of a paper's texture (the page's real one is CSS in reader.js), so the options differ at a glance.
struct PaperSwatch: View {
    let paper: ReaderSettings.Paper
    let color: Color

    var body: some View {
        if let image = Self.image(paper) {
            // A piece of the texture near print size (the 1024px tile shown at 256pt), not the whole tile shrunk to a dot.
            image.resizable().interpolation(.medium).frame(width: 256, height: 256).frame(width: 22, height: 28).clipped()
                .contentShape(Rectangle()) // clipped() only clips drawing: without this the 256pt image takes taps meant for the next chips
        } else {
            color
        }
    }

    @MainActor private static var cache: [ReaderSettings.Paper: Image] = [:]
    @MainActor static func image(_ p: ReaderSettings.Paper) -> Image? {
        if let i = cache[p] { return i }
        guard let url = PaperTextures.url(p) else { return nil }
        guard let ns = NSImage(contentsOf: url) else { return nil }
        let i = Image(nsImage: ns)
        cache[p] = i
        return i
    }
}
