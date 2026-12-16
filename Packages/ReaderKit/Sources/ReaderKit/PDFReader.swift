// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import PDFKit
import SwiftUI

/// Stores per-page PencilKit drawings alongside the library without modifying original PDFs.
public enum PDFDrawingStore {
    public static func directory(libraryRoot: URL, bookId: String) -> URL {
        libraryRoot.appending(path: "PDFDrawings/\(bookId)")
    }

    public static func fileURL(libraryRoot: URL, bookId: String, pageIndex: Int) -> URL {
        directory(libraryRoot: libraryRoot, bookId: bookId).appending(path: "page-\(pageIndex).pkdrawing")
    }

    public static func save(_ data: Data, libraryRoot: URL, bookId: String, pageIndex: Int) throws {
        let url = fileURL(libraryRoot: libraryRoot, bookId: bookId, pageIndex: pageIndex)
        if data.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public static func load(libraryRoot: URL, bookId: String, pageIndex: Int) -> Data? {
        try? Data(contentsOf: fileURL(libraryRoot: libraryRoot, bookId: bookId, pageIndex: pageIndex))
    }
}

@MainActor @Observable
final class PDFReaderModel {
    let libraryRoot: URL
    let bookId: String
    let title: String
    let document: PDFDocument?
    private(set) var pageIndex = 0
    // ponytail: starts visible because a SwiftUI tap over PDFView may not reach us on macOS (Close must stay
    // reachable); move the toggle into a PDFView subclass if the chrome should start hidden.
    var chromeVisible = true
    var markupEnabled = false
    @ObservationIgnored private let saver: PositionSaver

    /// `document` is opened by the caller, off the main actor: parsing a large file took ~60 ms of main-thread time.
    /// The attach itself (`go(to:)` in `PDFKitView`) is PDFKit layout and has to stay on the main thread.
    init(library: Library, bookId: String, document: PDFDocument?, title: String, saved: String?) {
        self.libraryRoot = library.root
        self.bookId = bookId
        self.title = title
        self.document = document
        saver = PositionSaver(library: library, bookId: bookId)
        let count = document?.pageCount ?? 0
        pageIndex = Locator.decode(saved, spineCount: max(count, 1))?.spineIndex ?? 0
    }

    var pageCount: Int { document?.pageCount ?? 0 }

    func pageChanged(_ index: Int) {
        guard index != pageIndex, pageCount > 0 else { return }
        pageIndex = index
        let progress = pageCount > 1 ? Double(index) / Double(pageCount - 1) : 1
        saver.schedule(Locator(spineIndex: index, progression: 0), progress: progress)
    }

    func flush() async { await saver.flush() }
}

struct PDFKitView: PlatformRepresentable {
    let model: PDFReaderModel

    final class Coordinator: NSObject {
        let model: PDFReaderModel
        init(model: PDFReaderModel) { self.model = model }

        @MainActor @objc func pageChanged(_ note: Notification) {
            guard let view = note.object as? PDFView, let page = view.currentPage, let i = view.document?.index(for: page) else { return }
            model.pageChanged(i)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeView(_ coordinator: Coordinator) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.document = model.document
        if let page = model.document?.page(at: model.pageIndex) { view.go(to: page) }
        // Selector-based observers are removed automatically when the coordinator goes away.
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.pageChanged), name: .PDFViewPageChanged, object: view)
        return view
    }

    func makeNSView(context: Context) -> PDFView { makeView(context.coordinator) }
    func updateNSView(_ view: PDFView, context: Context) {}
}


struct PDFReaderView: View {
    @Bindable var model: PDFReaderModel
    let onClose: () -> Void
    @State private var lookBackState: PDFLookBackState?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            PDFKitView(model: model)
                .ignoresSafeArea()
                .simultaneousGesture(TapGesture().onEnded { model.chromeVisible.toggle() })
            if model.chromeVisible {
                VStack {
                    ZStack {
                        Text(model.title).font(.caption).foregroundStyle(.secondary).lineLimit(1).padding(.horizontal, 80)
                        HStack {
                            Button {
                                Task { await model.flush(); onClose() }
                            } label: {
                                Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .glassEffect(in: .circle)
                            .keyboardShortcut(.cancelAction)
                            .accessibilityLabel("Close book")
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    Spacer()
                    HStack(spacing: 10) {
                        Text("Page \(model.pageIndex + 1) of \(model.pageCount)")
                            .font(.caption).monospacedDigit()
                            .padding(.horizontal, 16).frame(height: 44)
                            .glassEffect(in: .capsule)
                        Button {
                            lookBackState = PDFLookBackState(heldPageIndex: model.pageIndex, pageCount: model.pageCount)
                        } label: {
                            LookBackRibbonGlyph()
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(in: .circle)
                        .accessibilityLabel("Look back without moving your place")
                        Spacer()
                    }
                    .padding(24)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.chromeVisible)
        .sheet(item: $lookBackState) { initial in
            PDFLookBackSheet(model: model, initial: initial) { lookBackState = nil }
        }
        .onChange(of: scenePhase) { if scenePhase != .active { Task { await model.flush() } } }
        .onDisappear { Task { await model.flush() } }
    }
}

/// Bounded read-only look-back state for PDFs (`0..<heldPageIndex`). Never drives `PDFView` or mutates `PDFReaderModel.pageIndex`.
struct PDFLookBackState: Identifiable, Equatable, Sendable {
    let id = UUID()
    /// Clamped once to `0...pageCount`; only pages before it can be looked at.
    let heldPageIndex: Int
    private(set) var selectedPageIndex: Int?

    var safePageIndices: Range<Int> { 0..<heldPageIndex }

    init(heldPageIndex: Int, pageCount: Int) {
        self.heldPageIndex = min(max(0, heldPageIndex), max(0, pageCount))
        selectedPageIndex = self.heldPageIndex > 0 ? self.heldPageIndex - 1 : nil
    }

    var canStepPrevious: Bool { (selectedPageIndex ?? 0) > 0 }
    var canStepNext: Bool { (selectedPageIndex ?? heldPageIndex) + 1 < heldPageIndex }

    mutating func selectPage(_ page: Int) {
        selectedPageIndex = heldPageIndex > 0 ? min(max(page, 0), heldPageIndex - 1) : nil
    }

    mutating func stepPrevious() { if let p = selectedPageIndex { selectPage(p - 1) } }
    mutating func stepNext() { if let p = selectedPageIndex { selectPage(p + 1) } }
}

private struct PDFLookBackSheet: View {
    let model: PDFReaderModel
    @State private var state: PDFLookBackState
    @State private var preview: PlatformImage?
    let onDismiss: () -> Void

    init(model: PDFReaderModel, initial: PDFLookBackState, onDismiss: @escaping () -> Void) {
        self.model = model
        self._state = State(initialValue: initial)
        self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close look back")
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text("Place held at Page \(state.heldPageIndex + 1) of \(max(1, model.pageCount))")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(LookBackRibbonGlyph.copper)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            if let pageIdx = state.selectedPageIndex {
                ScrollView {
                    pagePreview(at: pageIdx)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                }
                .task(id: pageIdx) {
                    // ponytail: rendered on the main actor (PDFPage isn't Sendable) after a short debounce so a drag
                    // only renders where it settles; move to a detached render of a copied page if big pages stutter.
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled, let page = model.document?.page(at: pageIdx) else { return }
                    preview = page.thumbnail(of: CGSize(width: 720, height: 960), for: .cropBox)
                }
                controls(pageIdx)
            } else {
                ContentUnavailableView(
                    "First Page",
                    systemImage: "book.pages",
                    description: Text("You are on page 1 — there are no earlier pages to look back at yet.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            Button(action: onDismiss) {
                Text("Back to my place")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.plain)
            .background(LookBackRibbonGlyph.copper, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(.white)
            .padding(16)
        }
        .frame(minWidth: 420, minHeight: 540)
    }

    /// Page stepper and slider, in the bottom block above "Back to my place".
    private func controls(_ pageIdx: Int) -> some View {
        VStack(spacing: 8) {
            if state.safePageIndices.count > 1 {
                Slider(
                    value: Binding(get: { Double(pageIdx) }, set: { state.selectPage(Int($0.rounded())) }),
                    in: 0...Double(state.heldPageIndex - 1),
                    step: 1
                )
                .accessibilityLabel("Earlier PDF page")
            }
            HStack {
                Button { state.stepPrevious() } label: {
                    Image(systemName: "chevron.left").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(!state.canStepPrevious)
                .opacity(state.canStepPrevious ? 1 : 0.35)
                .accessibilityLabel("Previous page")

                Spacer()
                Text("Peeking at Page \(pageIdx + 1) (read-only)")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                Spacer()

                Button { state.stepNext() } label: {
                    Image(systemName: "chevron.right").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(!state.canStepNext)
                .opacity(state.canStepNext ? 1 : 0.35)
                .accessibilityLabel("Next page")
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func pagePreview(at index: Int) -> some View {
        if let preview {
            Image(nsImage: preview).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
        } else if model.document?.page(at: index) == nil {
            Text("Page \(index + 1) isn’t available here.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding()
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 240)
        }
    }
}
