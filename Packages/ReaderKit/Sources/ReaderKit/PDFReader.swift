// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import PDFKit
import SwiftUI

@MainActor @Observable
final class PDFReaderModel {
    let title: String
    let document: PDFDocument?
    private(set) var pageIndex = 0
    // ponytail: starts visible because a SwiftUI tap over PDFView may not reach us on macOS (Close must stay
    // reachable); move the toggle into a PDFView subclass if the chrome should start hidden.
    var chromeVisible = true
    @ObservationIgnored private let saver: PositionSaver

    /// `document` is opened by the caller, off the main actor: parsing a large file took ~60 ms of main-thread time.
    /// The attach itself (`go(to:)` in `PDFKitView`) is PDFKit layout and has to stay on the main thread.
    init(library: Library, bookId: String, document: PDFDocument?, title: String, saved: String?) {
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
    let model: PDFReaderModel
    let onClose: () -> Void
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
                            Spacer()
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    Spacer()
                    HStack {
                        Text("Page \(model.pageIndex + 1) of \(model.pageCount)")
                            .font(.caption).monospacedDigit()
                            .padding(.horizontal, 16).frame(height: 44)
                            .glassEffect(in: .capsule)
                        Spacer()
                    }
                    .padding(24)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.chromeVisible)
        .onChange(of: scenePhase) { if scenePhase != .active { Task { await model.flush() } } }
        .onDisappear { Task { await model.flush() } }
    }
}
