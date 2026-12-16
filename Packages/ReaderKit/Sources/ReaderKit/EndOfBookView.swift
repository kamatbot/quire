// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI

/// Five tappable stars. Tap sets, tapping the current star again clears (0), dragging across sets.
public struct RatingStars: View {
    @Binding var rating: Int
    @State private var startRating: Int?
    @State private var dragging = false

    private static let size: CGFloat = 44, gap: CGFloat = 8

    public init(rating: Binding<Int>) { _rating = rating }

    public var body: some View {
        HStack(spacing: Self.gap) {
            ForEach(1...5, id: \.self) { i in
                Image(systemName: i <= rating ? "star.fill" : "star")
                    .font(.system(size: 34))
                    .foregroundStyle(i <= rating ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary.opacity(0.6)))
                    .frame(width: Self.size, height: Self.size)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { d in
                if startRating == nil { startRating = rating }
                if abs(d.translation.width) > 8 { dragging = true }
                if dragging { rating = star(at: d.location.x) }
            }
            .onEnded { d in
                if !dragging { let tapped = star(at: d.location.x); rating = tapped == startRating ? 0 : tapped }
                startRating = nil
                dragging = false
            })
        .sensoryFeedback(.selection, trigger: rating)
        .accessibilityElement()
        .accessibilityLabel("Rating")
        .accessibilityValue("\(rating) of 5 stars")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: rating = min(rating + 1, 5)
            case .decrement: rating = max(rating - 1, 0)
            @unknown default: break
            }
        }
    }

    private func star(at x: CGFloat) -> Int { min(max(Int(x / (Self.size + Self.gap)) + 1, 1), 5) }
}

/// The page after the last page of an EPUB: what you read, a rating and a note. Done saves and closes the book.
struct EndOfBookView: View {
    let model: EPUBReaderModel
    let onDone: () -> Void

    @State private var book: BookSummary?
    @State private var rating = 0
    @State private var showTrailer = false
    @State private var note = ""
    @State private var saved = (rating: 0, note: "")
    @State private var loaded = false
    @FocusState private var keys: Bool

    private var library: Library { model.library }
    private var foreground: Color { Color(hex: model.palette.foreground) }

    var body: some View {
        VStack(spacing: 0) {
            top.frame(maxHeight: .infinity)
            controls
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(model.palette.color.ignoresSafeArea())
        .foregroundStyle(foreground)
        .overlay(alignment: .leading) { // the left strip turns back, like on the page itself
            Color.clear.frame(width: 28).contentShape(Rectangle())
                .onTapGesture { goBack() }
                .accessibilityHidden(true)
        }
        .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { d in
            if d.translation.width > 60, abs(d.translation.height) < d.translation.width / 2 { goBack() }
        })
        .focusable()
        .focused($keys)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { goBack(); return .handled }
        .onChange(of: note) { if note.count > Library.maxNoteLength { note = String(note.prefix(Library.maxNoteLength)) } }
        .task {
            keys = true
            await loadBook()
        }
        .task {
            if let r = try? await library.review(of: model.bookId) { rating = r.rating; note = r.note }
            saved = (rating, note)
            loaded = true
        }
        .onDisappear { Task { await save() } }
    }

    private func loadBook() async {
        let id = model.bookId
        do { for try await b in library.observe({ db in try Library.summary(db, id: id) }) { book = b; break } } catch {}
    }

    private var top: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            if let sha = book?.coverSHA {
                AsyncImage(url: library.existingCoverURL(sha: sha, size: .detail)) { $0.resizable().scaledToFit() } placeholder: { Color.clear }
                    .frame(maxHeight: 220)
                    .clipShape(.rect(cornerRadius: 6))
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    .padding(.bottom, 8)
                    .accessibilityHidden(true)
            }
            Text("The End").font(.system(.largeTitle, design: .serif, weight: .semibold))
            Text("You finished").font(.subheadline).opacity(0.6)
            Text(model.title).font(.system(.title3, design: .serif)).multilineTextAlignment(.center).padding(.top, 6)
            if let authors = book?.authors, !authors.isEmpty { Text(authors).font(.subheadline).opacity(0.7) }
            if let facts { Text(facts).font(.footnote).opacity(0.55).padding(.top, 2) }
            Spacer(minLength: 0)
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }

    // ponytail: no per-book reading time or day count exists (ReadingLog is per day, not per book); show added → finished.
    private var facts: String? {
        guard let book else { return nil }
        let day = Date.FormatStyle(date: .abbreviated, time: .omitted)
        let finished = book.finishedAt.map { Date(timeIntervalSince1970: $0) } ?? .now
        return "Added \(Date(timeIntervalSince1970: book.addedAt).formatted(day)) · Finished \(finished.formatted(day))"
    }

    private var controls: some View {
        VStack(spacing: 18) {
            RatingStars(rating: $rating)
            VStack(alignment: .trailing, spacing: 4) {
                TextField("How did it feel?", text: $note, axis: .vertical)
                    .lineLimit(3...5)
                    .textFieldStyle(.plain)
                    .padding(12)
                    .background(foreground.opacity(0.08), in: .rect(cornerRadius: 12))
                if note.count >= 400 {
                    Text("\(note.count)/\(Library.maxNoteLength)").font(.caption2).monospacedDigit().opacity(0.55)
                }
            }
            HStack {
                Button("Make a Trailer", systemImage: "film") { showTrailer = true }
                    .buttonStyle(.bordered)
                Button {
                    Task { await save(); onDone() }
                } label: {
                    Text("Done").frame(maxWidth: .infinity).foregroundStyle(.white)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .sheet(isPresented: $showTrailer) {
                BookTrailerStudioView(library: library, bookId: model.bookId, title: model.title)
            }
        }
        .frame(maxWidth: 480)
        .padding(.bottom, 32)
        .disabled(!loaded)
    }

    private func goBack() { Task { await model.previous() } }

    /// Writes only when something changed since the last save (Done, then the page leaving, saves once).
    private func save() async {
        guard loaded, (rating, note) != (saved.rating, saved.note) else { return }
        saved = (rating, note)
        try? await library.setReview(bookId: model.bookId, rating: rating, note: note)
    }
}
