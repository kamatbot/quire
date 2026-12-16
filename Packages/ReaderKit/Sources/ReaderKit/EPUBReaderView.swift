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
    @State private var showVoiceOffer = false
    @State private var showQuotePicker = false
    @State private var showBookTrailer = false
    @State private var showParallelReading = false
    @State private var parallelChapterText = ""
    @State private var reflowTask: Task<Void, Never>?
    @State private var searchQuery = ""
    @State private var showHighlights = false
    @State private var scrub: Double?
    @State private var scrubTask: Task<Void, Never>?
    @State private var showBrightness = false
    /// Counts brightness changes, so the indicator shows for a swipe or the slider, not when a book opens.
    @State private var brightnessChanges = 0
    @State private var lookBack: LookBackModel?
    @State private var didAutoOpenLookBack = false
    @State private var bookmarkTucking = false
    @State private var companion = CompanionModel()
    /// Auto Intelligence: nil until the reader has been asked (once, in the first book opened).
    @AppStorage(CompanionModel.autoKey) private var autoIntelligence: Bool?
    @State private var askAuto = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Where the dock sits; the user drags it to any corner (per device).
    @State private var bookmarkTaps = 0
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
                .allowsHitTesting(lookBack == nil) // no wheel/tap turns under the look-back panel
                .overlay { if model.isReady { turnZones } }
                .ignoresSafeArea(edges: .vertical)
                .overlay { if let c = model.curl { PageCurlOverlay(curl: c, color: palette.color) { model.endCurl(c.id) } } }
                .opacity(textShown ? 1 : 0)
                .animation(.easeOut(duration: 0.3), value: textShown) // fades in over the second half of the zoom
            if model.showingEnd {
                EndOfBookView(model: model) { closeBook() }
                .transition(.opacity)
            } else if model.chromeVisible { chrome.transition(.opacity) }
            else {
                if let focusStart = model.focusStart {
                    focusPill(since: focusStart)
                    Button("End focus") { model.focusStart = nil }
                        .keyboardShortcut(.escape, modifiers: [])
                        .disabled(lookBack != nil)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                } else if textShown, model.readAloud?.isActive != true { footer }
                Button("Search in book") {
                    model.chromeVisible = true
                    Task { @MainActor in showSearch = true }
                }
                .keyboardShortcut("f")
                .disabled(lookBack != nil)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
            FloatingCompanion(companion: companion, palette: palette, typeface: model.settings.typeface)
            if let lookBack {
                LookBackPanel(
                    lookBack: lookBack,
                    palette: palette,
                    typeface: model.settings.typeface,
                    onOpenCompanion: {
                        // Same card, same place: swap the contents in one frame instead of sliding one out and one in.
                        var swap = Transaction(); swap.disablesAnimations = true
                        withTransaction(swap) {
                            dismissLookBack(animated: false)
                            companion.isPresented = true
                        }
                        companion.catchMeUp()
                    },
                    onDismiss: { dismissLookBack() }
                )
                .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .scale(scale: 0.96, anchor: .trailing)).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.chromeVisible)
        .animation(.easeInOut(duration: 0.35), value: model.showingEnd)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: model.detourState.isActive)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: model.readAloud?.isActive == true)
        .overlay(alignment: .top) {
            if model.detourState.isActive && !model.showingEnd {
                detourReturnPill
                    .padding(.top, model.chromeVisible ? 60 : 16)
                    .padding(.horizontal, 20)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            if let readAloud = model.readAloud, readAloud.isActive, !model.showingEnd {
                ReadAloudBar(readAloud: readAloud)
                    .padding(.horizontal, 20)
                    .padding(.bottom, model.chromeVisible ? 24 + dockHeight + 12 : 20)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Small physical moments: panels opening, a bookmark tucked in, the dock snapping, the last page.
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.8), trigger: showSettings) { _, open in open }
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.9), trigger: companion.isPresented) { _, open in open }
        .sensoryFeedback(.impact(weight: .medium, intensity: 1.0), trigger: bookmarkTaps)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.9), trigger: model.pencilHighlightCount)
        .sensoryFeedback(.success, trigger: model.showingEnd) { _, end in end }
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .onChange(of: systemScheme) { model.systemDark = systemScheme == .dark }
        .onChange(of: model.settings) { _, _ in
            guard model.readAloud?.isActive == true else { return }
            reflowTask?.cancel()
            reflowTask = Task {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                await model.readAloud?.realignAfterReflow()
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase != .active { Task { await model.flush() } }
        }
        .onChange(of: model.chromeVisible) {
            if !model.chromeVisible { showSettings = false; showSearch = false }
        }
        .onAppear { companion.attach(model) } // adds "Who Is This?" and "Explain" to the selection menu
        .task(id: model.isReady) { // Catch Me Up from the library: open LookBackPanel once the saved position is restored
            guard catchUp, model.isReady, !didAutoOpenLookBack else { return }
            didAutoOpenLookBack = true
            openLookBack()
        }
        .task(id: model.isReady) { // Auto Intelligence: ask once, a moment after the first book opens
            guard model.isReady, autoIntelligence == nil, !catchUp, Companion.unavailableReason == nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled, autoIntelligence == nil, !companion.isPresented, !model.showingEnd, model.focusStart == nil, !model.chromeVisible { askAuto = true }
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
            if askAuto && model.focusStart == nil {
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
        .task(id: model.brokenLocatorSearchTrigger) {
            guard model.brokenLocatorSearchTrigger > 0 else { return }
            if let q = model.pendingSearchFallbackQuery {
                searchQuery = q
            }
            model.chromeVisible = true
            showSearch = true
        }
        .onChange(of: showSearch) { _, isOpen in
            if !isOpen {
                model.dismissBrokenLocatorFallbackIfUnmoved()
            }
        }
        .onChange(of: ReaderNavigationBridge.shared.revision) { _, _ in
            guard model.isReady, let req = ReaderNavigationBridge.shared.consume(for: model.bookId) else { return }
            Task { await model.applyJumpRequest(req) }
        }
        .onDisappear {
            scrubTask?.cancel()
            reflowTask?.cancel()
            lookBack?.cancel()
            model.readAloud?.stop()
            Task { await model.flush() }
        }
        .onChange(of: model.showingEnd) {
            if model.showingEnd { model.readAloud?.stop(); dismissLookBack() }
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
        .sheet(isPresented: $showQuotePicker) { QuoteCardPicker(model: model) }
        .sheet(isPresented: $showBookTrailer) {
            BookTrailerStudioView(library: model.library, bookId: model.bookId, title: model.title)
        }
        .sheet(isPresented: $showParallelReading) {
            ParallelReadingView(readerModel: model, chapterText: parallelChapterText, palette: palette) {
                showParallelReading = false
            }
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
        Button { model.focusStart = nil } label: {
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

    private func openParallelReading() async {
        let chapters = await model.chapterTexts()
        let text = chapters.indices.contains(model.spineIndex) ? chapters[model.spineIndex] : model.position.text
        parallelChapterText = text
        showParallelReading = true
    }

    private func closeBook() {
        model.readAloud?.stop()
        Task { await model.flush(); onClose() }
    }

    private func openLookBack() {
        guard let token = model.captureReturnToken() else { return }
        model.readAloud?.stop()
        let lb = LookBackModel(reader: model, token: token)
        model.lookBackOpen = true
        if reduceMotion {
            lookBack = lb
        } else {
            withAnimation(.easeOut(duration: 0.34)) { lookBack = lb }
        }
    }

    private func dismissLookBack(animated: Bool = true) {
        guard lookBack != nil else { return }
        lookBack?.cancel()
        model.lookBackOpen = false
        if reduceMotion || !animated {
            lookBack = nil
        } else {
            withAnimation(.easeInOut(duration: 0.195)) { lookBack = nil }
        }
    }

    private var chrome: some View {
        ZStack {
            topRow.frame(maxHeight: .infinity, alignment: .top)
            // Fixed places, so hands learn them (user layout 2026-12-16): the Aa panel opens above the left pod.
            if showSettings {
                settingsPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(dockInsets)
                    .padding(.bottom, dockHeight + 12)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
            if canOfferQuoteCard {
                quoteTip
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(dockInsets)
                    .padding(.bottom, dockHeight + 12)
                    .transition(.opacity)
                    .onAppear { model.markQuoteCardsSeen() }
            }
            toolbar
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(dockInsets)
        }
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

    private var dockInsets: EdgeInsets {
        let side: CGFloat = compact ? 12 : 24
        return EdgeInsets(top: 72, leading: side, bottom: compact ? 8 : 24, trailing: side)
    }

    @ViewBuilder private var settingsPanel: some View {
        SettingsPanel(settings: $model.settings) {
            showSettings = false
            Task { await openParallelReading() }
        }
    }

    private var topRow: some View {
        VStack(spacing: 0) {
            ZStack {
                Text([model.title, model.chapterTitle].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 120) // clear of the close button and the Search/Bookmark pod
                HStack {
                    Button(action: closeBook) {
                        Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(in: .circle)
                    .keyboardShortcut(.cancelAction)
                    .disabled(lookBack != nil)
                    .accessibilityLabel("Close book")
                    Spacer()
                    findAndMark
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
                Button { showSettings.toggle() } label: {
                    Text("Aa").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Reading settings")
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
                Button(action: toggleReadAloud) {
                    Image(systemName: model.readAloud?.isActive == true ? "speaker.wave.2.fill" : "headphones")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(model.readAloud?.isActive == true ? "Stop read aloud" : "Read aloud")
            }
            .dockPod()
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
                    .padding(.trailing, 12)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 56)
            .dockPod()
            HStack(spacing: 4) {
                if !compact {
                    Button(action: toggleFocus) {
                        Image(systemName: model.focusStart == nil ? "moon" : "moon.fill").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(model.focusStart == nil ? "Focus" : "End focus")
                    Menu { socialItems } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: 44, height: 44)
                    }
                    .menuIndicator(.hidden)
                    .accessibilityLabel("More")
                    .help("Quote Cards, book trailers and parallel reading")
                } else {
                    moreMenu // iPhone: the dock can't fit them all
                }
                Button {
                    if lookBack != nil { dismissLookBack() } else { openLookBack() }
                } label: {
                    // Not a ribbon: two ribbons (this and Bookmark) read as two bookmarks (user, 2026-12-16).
                    Image(systemName: "clock.arrow.circlepath")
                        .symbolVariant(lookBack != nil ? .fill : .none)
                        .foregroundStyle(LookBackRibbonGlyph.copper)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel("Look back without moving your place")
                .accessibilityAddTraits(lookBack != nil ? .isSelected : [])
                CompanionButton(companion: companion)
            }
            .dockPod()
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
        .sheet(isPresented: $showVoiceOffer) {
            NaturalVoiceOffer(defaults: model.defaults) {
                showVoiceOffer = false
                model.chromeVisible = false
                let readAloud = model.makeReadAloud()
                readAloud.setKnownLanguage(model.bookLanguage)
                readAloud.setVoice(model.defaults.string(forKey: ReadAloudController.voiceKey))
                Task { await readAloud.start(fromVisible: true) }
            }
        }
    }

    /// iPhone: the bottom pods can't fit every button, so Focus and Read Together move into a ⋯ menu (user decision 2026-12-16).
    private var compact: Bool {
        false
    }

    private func toggleBookmark() {
        Task {
            guard await model.toggleBookmark() else { return }
            bookmarkTaps += 1
            guard !reduceMotion else { return }
            withAnimation(.easeIn(duration: 0.08)) { bookmarkTucking = true }
            try? await Task.sleep(for: .milliseconds(80))
            withAnimation(.easeOut(duration: 0.25)) { bookmarkTucking = false }
        }
    }

    private func toggleReadAloud() {
        if model.readAloud?.isActive == true {
            model.readAloud?.stop()
        } else if NaturalVoice.shouldOffer(defaults: model.defaults), NaturalVoice.speaks(model.bookLanguage) {
            showVoiceOffer = true
        } else {
            model.chromeVisible = false
            let readAloud = model.makeReadAloud()
            readAloud.setKnownLanguage(model.bookLanguage)
            Task { await readAloud.start(fromVisible: true) }
        }
    }

    private func toggleFocus() {
        model.focusStart = model.focusStart == nil ? .now : nil
        askAuto = false
        model.chromeVisible = false
    }


    private var canOfferQuoteCard: Bool {
        return model.focusStart == nil && model.offerQuoteCard && !showSettings && !showSearch && !askAuto &&
            lookBack == nil && !companion.isPresented && !model.detourState.isActive &&
            model.readAloud?.isActive != true && !showBookTrailer
    }

    private func makeQuoteCard() {
        model.offerQuoteCard = false
        model.markQuoteCardsSeen()
        showQuotePicker = true
    }

    private var quoteTip: some View {
        HStack(spacing: 4) {
            Button(action: makeQuoteCard) {
                HStack(spacing: 12) {
                    Image(systemName: "text.quote").font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Make a Quote Card").font(.headline)
                        Text("Pick a line from this page to share.").font(.subheadline).foregroundStyle(.secondary)
                    }.multilineTextAlignment(.leading)
                }
                .padding(.leading, 16).padding(.vertical, 12).frame(minHeight: 44)
                .contentShape(.rect)
            }
            Button { model.offerQuoteCard = false } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(.rect)
            }.accessibilityLabel("Dismiss Quote Card tip")
        }
        .buttonStyle(.plain)
        .background(palette.color.opacity(0.9), in: .rect(cornerRadius: 18))
        .glassEffect(in: .rect(cornerRadius: 18))
    }

    @ViewBuilder private var socialItems: some View {
        Button("Make a Quote Card…", systemImage: "text.quote", action: makeQuoteCard)
        Button("Make a Book Trailer…", systemImage: "film") {
            model.offerQuoteCard = false
            showBookTrailer = true
        }
        Button { Task { await openParallelReading() } } label: {
            Label("Parallel Read Chapter", systemImage: "rectangle.split.2x1")
        }
    }

    private var moreMenu: some View {
        Menu {
            Button(action: toggleFocus) { Label(model.focusStart == nil ? "Focus" : "End Focus", systemImage: "moon") }
            socialItems
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
        }
        .menuIndicator(.hidden)
        .disabled(lookBack != nil)
        .accessibilityLabel("More")
    }

    /// Top right: Search and Bookmark, the two things you do to the page you're on (user layout 2026-12-16).
    private var findAndMark: some View {
        HStack(spacing: 4) {
            Button { showSearch.toggle() } label: {
                Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Search in book")
            .keyboardShortcut("f")
            .disabled(lookBack != nil)
            .popover(isPresented: $showSearch, arrowEdge: .bottom) { search.frame(width: 360, height: 480) }
            Button(action: toggleBookmark) {
                Image(systemName: model.pageBookmarks.isEmpty ? "bookmark" : "bookmark.fill")
                    .frame(width: 44, height: 44)
                    .offset(y: bookmarkTucking && !reduceMotion ? 4 : 0)
            }
            .accessibilityLabel(model.pageBookmarks.isEmpty ? "Add bookmark" : "Remove bookmark")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .glassEffect(in: .capsule)
    }

    private var toc: some View {
        TOCList(rows: model.tocRows, current: model.currentTOCRow, bookmarks: model.bookmarks) { row in
            showTOC = false
            guard let spine = row.spineIndex else { return }
            Task { model.commitDetourAsNewPlace(); await model.go(toSpine: spine, fragment: row.fragment) }
        } pickBookmark: { bookmark in
            showTOC = false
            Task { await model.go(to: bookmark) }
        } deleteBookmark: { bookmark in
            Task { await model.deleteAnnotation(id: bookmark.id) }
        }
    }

    private var search: some View {
        SearchView(model: model, query: $searchQuery, notice: model.brokenLocatorNotice) { hit, q in
            showSearch = false
            Task { await model.go(to: hit, query: q) }
        }
    }

    private var detourReturnPill: some View {
        HStack(spacing: 4) {
            Button {
                Task { await model.returnFromDetour() }
            } label: {
                HStack(spacing: 6) {
                    LookBackRibbonGlyph()
                        .scaleEffect(0.72)
                        .accessibilityHidden(true)
                    Text("Return to Saved Place")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .frame(minHeight: 38)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Return to Saved Place")

            Menu {
                Button {
                    Task { _ = await model.saveDetourPassageBookmark() }
                } label: {
                    Label("Save Passage", systemImage: "bookmark")
                }
                Button {
                    model.commitDetourAsNewPlace()
                } label: {
                    Label("Move Bookmark Here", systemImage: "mappin.and.ellipse")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 38)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Saved place options")
        }
        .padding(.trailing, 4)
        .glassEffect(in: .capsule)
    }

    /// Value changes can arrive with no editing-end callback (accessibility adjustments; seen with drags on
    /// iPadOS 27), so every change also commits by itself once the value has been still for a moment.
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

/// The reader's bottom controls: three pods, leading buttons · scrubber · trailing buttons.
/// One row when the scrubber still gets its minimum width: the button pods in the bottom corners, the scrubber centred
/// between them. Otherwise two rows, scrubber on top, pods in the corners below. Children keep their identity in both
/// arrangements, so a resize with a sheet open only moves them.
struct DockLayout: Layout {
    private let spacing: CGFloat = 10, maxScrubber: CGFloat = 560

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (lead, scrub, trail) = (subviews[0].sizeThatFits(.unspecified), subviews[1], subviews[2].sizeThatFits(.unspecified))
        let width = proposal.width ?? lead.width + trail.width + maxScrubber + 2 * spacing
        if let rest = oneRowScrubberWidth(width, subviews) {
            let s = scrub.sizeThatFits(ProposedViewSize(width: min(rest, maxScrubber), height: nil))
            return CGSize(width: width, height: max(lead.height, s.height, trail.height))
        }
        let s = scrub.sizeThatFits(ProposedViewSize(width: min(width, maxScrubber), height: nil))
        return CGSize(width: width, height: s.height + spacing + max(lead.height, trail.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (lead, scrub, trail) = (subviews[0], subviews[1], subviews[2])
        let leadSize = lead.sizeThatFits(.unspecified), trailSize = trail.sizeThatFits(.unspecified)
        lead.place(at: CGPoint(x: bounds.minX, y: bounds.maxY), anchor: .bottomLeading, proposal: ProposedViewSize(leadSize))
        trail.place(at: CGPoint(x: bounds.maxX, y: bounds.maxY), anchor: .bottomTrailing, proposal: ProposedViewSize(trailSize))
        if let rest = oneRowScrubberWidth(bounds.width, subviews) {
            let s = scrub.sizeThatFits(ProposedViewSize(width: min(rest, maxScrubber), height: nil))
            // Centred on the screen when there's room, else pushed off whichever pod it would overlap.
            let lo = bounds.minX + leadSize.width + spacing + s.width / 2, hi = bounds.maxX - trailSize.width - spacing - s.width / 2
            let x = min(max(bounds.midX, lo), hi)
            scrub.place(at: CGPoint(x: x, y: bounds.maxY), anchor: .bottom, proposal: ProposedViewSize(s))
            return
        }
        let s = scrub.sizeThatFits(ProposedViewSize(width: min(bounds.width, maxScrubber), height: nil))
        scrub.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top, proposal: ProposedViewSize(s))
    }

    /// Width left for the scrubber in one row, or nil when even its minimum (slider floor + label) does not fit.
    private func oneRowScrubberWidth(_ width: CGFloat, _ subviews: Subviews) -> CGFloat? {
        let rest = width - subviews[0].sizeThatFits(.unspecified).width - subviews[2].sizeThatFits(.unspecified).width - 2 * spacing
        return subviews[1].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width <= rest ? rest : nil
    }
}

private extension View {
    /// One glass capsule per group of dock controls.
    func dockPod() -> some View {
        padding(.horizontal, 4).frame(minHeight: 56).glassEffect(in: .capsule)
    }
}

/// iPad: a bottom sheet sized to its content (title read-only on top, list reachable at the bottom).
/// Also used for highlights, search and the AI companion: pass their `title`.
struct TOCSheet<Content: View>: View {
    var title = "Contents"
    /// The reader's theme, passed in: read inside the sheet, the colour scheme flipped between the window's and the
    /// reader's, and each flip rebuilt the sheet, which flipped it again (main thread hung; system dark + light theme).
    let dark: Bool
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 400

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.headline).padding(.top, 20).padding(.bottom, 8)
            content
                // Bottom inset counts: footers added with safeAreaInset (Highlights' Export bar) live there, not in contentSize. Not the top: a bottom-anchored scroll view pads short content there, which would grow with the sheet.
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height + $0.contentInsets.bottom } action: { _, h in height = h }
        }
        .presentationDetents([.height(min(height + 56, 720))])
        .presentationDragIndicator(.visible)
        // The environment carries a dark theme's text colours into the sheet, but the sheet's own background
        // follows the window: without this a Dark/Black theme drew white text on a light sheet.
        // (Not preferredColorScheme: inside a sheet that loops forever re-resolving the scheme.)
        .darkSheetBackground(dark)
    }
}

private extension View {
    @ViewBuilder func darkSheetBackground(_ dark: Bool) -> some View {
        if dark { presentationBackground(.regularMaterial) } else { self }
    }
}

// MARK: - Reading settings

struct SettingsPanel: View {
    @Binding var settings: ReaderSettings
    /// Screen brightness (iPad only; nil elsewhere hides the slider).
    var brightness: Binding<Double>?
    var onParallelRead: (() -> Void)? = nil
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
        .frame(maxWidth: 560) // narrower only when the window is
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
        // Plain stacks, not lazy grids: a lazy grid inside the panel's ViewThatFits sent SwiftUI into a layout loop.
        VStack(spacing: 8) { ForEach([0, 3], id: \.self) { start in HStack(spacing: 8) {
                ForEach(ReaderSettings.Edition.allCases[start..<start + 3]) { e in
                    let on = settings.edition == e, ink = Color(hex: e.paper.palette?.foreground ?? "#000000")
                    Button { settings.apply(e) } label: {
                        VStack(spacing: 2) {
                            Text(e.name).font(e.typeface.font(size: 17)).lineLimit(1).minimumScaleFactor(0.7)
                            Text(e.typeface.name).font(.caption2).lineLimit(1).opacity(0.8)
                        }
                        .foregroundStyle(ink)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity).frame(height: 64)
                        .background { PaperSwatch(paper: e.paper, color: Color(hex: e.paper.palette?.background ?? "#FFFFFF"), size: CGSize(width: 180, height: 64)) }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(on ? Color.accentColor : .secondary.opacity(0.4), lineWidth: on ? 3 : 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(e.name), \(e.paper.name), \(e.typeface.name)")
                    .accessibilityHint(e.blurb)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
        } } }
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
            VStack(alignment: .leading, spacing: 8) { ForEach(halves(ReaderSettings.Paper.allCases), id: \.first) { row in HStack(spacing: 8) {
                ForEach(row) { pp in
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
            } } }
        }
        if settings.theme == .custom && settings.paper == .smooth {
            ColorPicker("Background", selection: hex(\.customBackground), supportsOpacity: false)
            ColorPicker("Text", selection: hex(\.customText), supportsOpacity: false)
        }
        if let brightness {
            HStack(spacing: 10) {
                Image(systemName: "sun.min")
                Slider(value: brightness, in: 0.05...1).accessibilityLabel("Brightness")
                Image(systemName: "sun.max")
            }
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
        }
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) { ForEach(halves(ReaderSettings.Typeface.allCases), id: \.first) { row in HStack(spacing: 6) {
                ForEach(row) { f in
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
            } } }
        }
        HStack {
            Text("Chapter titles")
            Spacer()
            Picker("Chapter titles", selection: $settings.chapterStyle) {
                ForEach(ReaderSettings.ChapterStyle.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)
            .disabled(settings.typeface == .publisher)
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
        if let onParallelRead {
            Button {
                onParallelRead()
            } label: {
                HStack {
                    Label("Parallel Read Chapter", systemImage: "rectangle.split.2x1")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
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

/// A list split into two rows (first row gets the extra item), for the panel's two-row scrollers.
private func halves<T>(_ all: [T]) -> [[T]] {
    let mid = (all.count + 1) / 2
    return [Array(all[..<mid]), Array(all[mid...])]
}

/// A thumbnail of a paper's finished tile (the page's real one is CSS in reader.js), so the options differ at a glance.
struct PaperSwatch: View {
    let paper: ReaderSettings.Paper
    let color: Color
    var size = CGSize(width: 22, height: 28)

    var body: some View {
        if let image = Self.image(paper) {
            // A piece of the texture near print size (the 1024px tile shown at 256pt), not the whole tile shrunk to a dot.
            image.resizable().interpolation(.medium).frame(width: 256, height: 256).frame(width: size.width, height: size.height).clipped()
                .contentShape(Rectangle()) // clipped() only clips drawing: without this the 256pt image takes taps meant for the next chips
        } else {
            color
        }
    }

    @MainActor private static var cache: [ReaderSettings.Paper: Image] = [:]
    @MainActor static func image(_ p: ReaderSettings.Paper) -> Image? {
        if let i = cache[p] { return i }
        guard let data = PaperTextures.data(named: p.rawValue + ".jpg") else { return nil }
        guard let ns = NSImage(data: data) else { return nil }
        let i = Image(nsImage: ns)
        cache[p] = i
        return i
    }
}
