// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI

struct AnnotationEditorSheet: View {
    let model: EPUBReaderModel
    @State private var state: AnnotationEditorState
    @State private var resolved = false
    @Environment(\.dismiss) private var dismiss

    init(model: EPUBReaderModel, initial: AnnotationEditorState) {
        self.model = model
        self._state = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !state.text.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(state.color.swiftUIColor)
                        .frame(width: 4)
                    Text(state.text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            TextField("Add a note…", text: $state.note, axis: .vertical)
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)

            HStack {
                ForEach(HighlightColor.allCases) { c in
                    Button { state.color = c } label: {
                        Circle().fill(c.swiftUIColor)
                            .overlay {
                                if state.color == c {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .overlay(Circle().strokeBorder(
                                state.color == c ? Color.primary.opacity(0.6) : .secondary.opacity(0.3),
                                lineWidth: state.color == c ? 2.5 : 1
                            ))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(c.name)
                    .accessibilityAddTraits(state.color == c ? .isSelected : [])
                    if c != HighlightColor.allCases.last { Spacer(minLength: 0) }
                }
            }

            HStack {
                Button(role: .destructive) {
                    resolved = true
                    let id = state.existingId
                    dismiss()
                    if let id { Task { await model.deleteAnnotation(id: id) } }
                } label: {
                    Label("Delete", systemImage: "trash")
                        .frame(minHeight: 36)
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Done") {
                    resolved = true
                    let snapshot = state
                    dismiss()
                    Task { await model.saveAnnotation(snapshot) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 380)
        .onDisappear {
            if !resolved && state.isModified {
                let snapshot = state
                Task { await model.saveAnnotation(snapshot) }
            }
        }
    }
}

struct HighlightsList: View {
    let model: EPUBReaderModel
    let close: () -> Void
    @State private var showQuotePicker = false
    @State private var shareCardPresentation: QuoteCardPresentation?
    @State private var editingState: AnnotationEditorState?

    private var highlights: [Annotation] {
        model.annotations.filter { $0.type == "highlight" || $0.type == "note" }
    }

    var body: some View {
        if highlights.isEmpty {
            ContentUnavailableView {
                Label("No Highlights", systemImage: "highlighter")
            } description: {
                Text("Select text while reading and choose Highlight or Add Note.")
            }
            .padding()
        } else {
            List {
                ForEach(highlights) { annotation in
                    Button {
                        close()
                        Task { await model.jump(to: annotation) }
                    } label: {
                        row(annotation)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button {
                            beginEditing(annotation)
                        } label: {
                            Label("Edit Note", systemImage: "pencil")
                        }
                        .tint(.accentColor)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            Task { await model.deleteAnnotation(id: annotation.id) }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        if let text = annotation.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let quoteOnly = QuoteShareSupport.quoteOnlyShareText(
                                quote: text,
                                bookTitle: model.title,
                                authors: model.authors
                            )
                            if !quoteOnly.isEmpty {
                                ShareLink(item: quoteOnly) {
                                    Label("Share Quote", systemImage: "square.and.arrow.up")
                                }
                            }
                            Button {
                                model.markQuoteCardsSeen()
                                model.offerQuoteCard = false
                                shareCardPresentation = QuoteShareSupport.quoteCardPresentation(
                                    quote: text,
                                    bookTitle: model.title,
                                    authors: model.authors,
                                    coverData: model.coverData
                                )
                            } label: {
                                Label("Share Quote Card", systemImage: "rectangle.portrait.on.rectangle.angled")
                            }
                            if let note = annotation.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                                Button {
                                    shareCardPresentation = QuoteShareSupport.quoteWithNoteImagePresentation(
                                        quote: text,
                                        bookTitle: model.title,
                                        authors: model.authors,
                                        note: note,
                                        coverData: model.coverData
                                    )
                                } label: {
                                    Label("Share Quote + Private Note Image", systemImage: "note.text")
                                }
                            }
                        }
                        Button {
                            beginEditing(annotation)
                        } label: {
                            Label("Edit Note", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            Task { await model.deleteAnnotation(id: annotation.id) }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Text(highlights.count == 1 ? "1 highlight" : "\(highlights.count) highlights")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if highlights.contains(where: { $0.type == "highlight" && $0.text?.isEmpty == false }) {
                        Button("Quote Card") {
                            model.markQuoteCardsSeen()
                            model.offerQuoteCard = false
                            showQuotePicker = true
                        }
                        .buttonStyle(.bordered)
                    }
                    ShareLink(item: model.highlightsMarkdown, subject: Text("\(model.title) — Highlights")) {
                        Label("Export", systemImage: "square.and.arrow.up")
                            .frame(minHeight: 36)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
            }
            .sheet(item: $editingState) { state in
                AnnotationEditorSheet(model: model, initial: state)
            }
            .sheet(isPresented: $showQuotePicker) {
                QuoteCardPicker(library: model.library, bookId: model.bookId)
            }
            .sheet(item: $shareCardPresentation) { presentation in
                ShareCardPreviewSheet(title: presentation.title, pngData: presentation.pngData)
            }
        }
    }

    private func beginEditing(_ annotation: Annotation) {
        let color = HighlightColor(stored: annotation.color)
        let note = annotation.note ?? ""
        editingState = AnnotationEditorState(
            id: annotation.id,
            existingId: annotation.id,
            selection: nil,
            text: annotation.text ?? "",
            color: color,
            note: note,
            initialColor: color,
            initialNote: note
        )
    }

    private func row(_ annotation: Annotation) -> some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(HighlightColor(stored: annotation.color).swiftUIColor)
                .frame(width: 4)
            VStack(alignment: .leading, spacing: 4) {
                if let text = annotation.text, !text.isEmpty {
                    Text(text)
                        .font(.subheadline)
                        .lineLimit(3)
                }
                if let note = annotation.note, !note.isEmpty {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                if let chapter = chapterTitle(for: annotation) {
                    Text(chapter)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
    }

    private func chapterTitle(for annotation: Annotation) -> String? {
        guard let spine = annotation.location?.spine else { return nil }
        return model.chapterTitle(forSpine: spine) ?? "Chapter \(spine + 1)"
    }
}
