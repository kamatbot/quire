// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import SwiftUI

enum HighlightColor: String, CaseIterable, Identifiable, Sendable {
    case yellow, green, blue, pink, purple

    var id: String { rawValue }
    var name: String { rawValue.capitalized }

    var swiftUIColor: Color {
        switch self {
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .pink: .pink
        case .purple: .purple
        }
    }

    init(stored: String?) {
        self = stored.flatMap(Self.init(rawValue:)) ?? .yellow
    }
}

struct AnnotationEditorState: Identifiable, Equatable {
    let id: String
    var existingId: String?
    var selection: ReaderSelection?
    var text: String
    var color: HighlightColor
    var note: String
    let initialColor: HighlightColor
    let initialNote: String

    var isModified: Bool { color != initialColor || note != initialNote }
}

extension EPUBReaderModel {
    private struct PaintItem: Encodable {
        let id: String
        let start: String
        let end: String
        let color: String
    }

    func setupAnnotations() {
        rebuildSelectionActions()
        Task { [weak self] in await self?.loadAnnotations() }
    }

    func rebuildSelectionActions() {
        webView.selectionActions = [
            SelectionAction(title: "Highlight", systemImage: "highlighter") { [weak self] sel in
                Task { await self?.quickHighlight(sel) }
            },
            SelectionAction(title: "Add Note", systemImage: "note.text.badge.plus") { [weak self] sel in
                self?.beginNewNote(sel)
            },
        ]
    }

    func loadAnnotations() async {
        annotations = (try? await library.annotations(of: bookId)) ?? []
        if isReady { await paintAnnotations() }
        await refreshPageBookmarks()
    }

    func paintAnnotations() async {
        let items: [PaintItem] = annotations.compactMap { a in
            guard a.type == "highlight" || a.type == "note",
                  let loc = a.location, loc.spine == spineIndex else { return nil }
            return PaintItem(id: a.id, start: loc.start, end: loc.end, color: a.color ?? HighlightColor.yellow.rawValue)
        }
        guard let data = try? JSONEncoder().encode(items) else { return }
        let json = String(decoding: data, as: UTF8.self)
        _ = await call("Reader.paint(JSON.parse(list))", ["list": json])
    }

    func quickHighlight(_ selection: ReaderSelection, color: HighlightColor = .yellow) async {
        let locator = Annotation.Location(spine: selection.spineIndex, start: selection.start, end: selection.end).json
        _ = try? await library.addHighlight(bookId: bookId, locator: locator, text: selection.text,
                                            color: color.rawValue, note: nil)
        _ = await call("Reader.clearSelection()")
        await loadAnnotations()
    }

    func beginNewNote(_ selection: ReaderSelection) {
        Task { _ = await call("Reader.clearSelection()") }
        editingAnnotation = AnnotationEditorState(
            id: UUID().uuidString, existingId: nil, selection: selection,
            text: selection.text, color: .yellow, note: "", initialColor: .yellow, initialNote: ""
        )
    }

    var pencilColor: HighlightColor {
        let all = HighlightColor.allCases
        return all[(max(0, pencilColorIndex)) % all.count]
    }

    func cyclePencilColor() {
        let all = HighlightColor.allCases
        pencilColorIndex = (pencilColorIndex + 1) % all.count
        defaults.set(pencilColorIndex, forKey: "ReaderKit.pencilColorIndex")
        pencilToast = "Pencil: \(pencilColor.name)"
    }

    func pencilHighlight(_ selection: ReaderSelection) async {
        await quickHighlight(selection, color: pencilColor)
        pencilHighlightCount &+= 1
    }

    func openAnnotation(id: String) {
        guard let a = annotations.first(where: { $0.id == id }) else { return }
        let color = HighlightColor(stored: a.color)
        let note = a.note ?? ""
        editingAnnotation = AnnotationEditorState(
            id: a.id, existingId: a.id, selection: nil,
            text: a.text ?? "", color: color, note: note, initialColor: color, initialNote: note
        )
    }

    func saveAnnotation(_ state: AnnotationEditorState) async {
        if let id = state.existingId {
            try? await library.updateAnnotation(id, note: state.note, color: state.color.rawValue)
        } else if let sel = state.selection {
            let locator = Annotation.Location(spine: sel.spineIndex, start: sel.start, end: sel.end).json
            _ = try? await library.addHighlight(bookId: bookId, locator: locator, text: sel.text,
                                                color: state.color.rawValue, note: state.note)
        }
        await loadAnnotations()
    }

    func deleteAnnotation(id: String) async {
        try? await library.deleteAnnotation(id)
        await loadAnnotations()
    }

    func jump(to annotation: Annotation) async {
        let label = (annotation.note?.isEmpty == false) ? "Note" : "Highlight"
        if let loc = annotation.location, manifest.spine.indices.contains(loc.spine) {
            await performDetourLoad(
                spine: loc.spine,
                target: .anchor(loc.start, fallback: 0),
                source: .annotation,
                label: label
            )
        } else {
            await triggerBrokenLocatorDetour(
                querySource: annotation.text ?? annotation.note,
                source: .annotation,
                label: label
            )
        }
    }

    func chapterTitle(forSpine spine: Int) -> String? {
        guard let row = tocRow(forSpine: spine) else { return nil }
        let title = tocRows[row].title
        return title.isEmpty ? nil : title
    }

    /// Built on first use after `annotations` changes: SwiftUI asks for it on every render of the highlights sheet.
    var highlightsMarkdown: String {
        if let highlightsMarkdownCache { return highlightsMarkdownCache }
        let md = Self.exportMarkdown(title: title, annotations: annotations) { spine in
            self.chapterTitle(forSpine: spine)
        }
        highlightsMarkdownCache = md
        return md
    }

    static func exportMarkdown(title: String, annotations: [Annotation], chapterTitle: (Int) -> String?) -> String {
        var blocks: [String] = ["# \(title)"]
        var currentHeading: String?
        for a in annotations where a.type == "highlight" || a.type == "note" {
            let heading: String = if let spine = a.location?.spine {
                chapterTitle(spine) ?? "Chapter \(spine + 1)"
            } else {
                "Highlights"
            }
            if heading != currentHeading {
                blocks.append("## \(heading)")
                currentHeading = heading
            }
            let text = (a.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let quoted = text
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "> \($0)" }
                    .joined(separator: "\n")
                blocks.append(quoted)
            }
            if let note = a.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                blocks.append(note)
            }
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }
}
