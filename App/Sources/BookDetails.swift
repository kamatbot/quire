// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import ReaderKit
import SwiftUI

/// Book details: Mac inspector column, iPad sheet sized to its content with the actions at the bottom.
struct BookDetails: View {
    let library: Library
    let bookId: String
    let open: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var book: BookSummary?
    @State private var meta: BookMetadata?
    @State private var candidates: [MetadataCandidate]?
    @State private var fetching = false
    @State private var applying: MetadataCandidate?
    @State private var errorText: String?
    @State private var editing = false
    @State private var showingWorldGallery = false
    @State private var showingTrailerStudio = false
    @State private var confirmDelete = false
    @State private var hardcover = false
    @State private var hardcoverOn = false // read once in .task: Keychain is an IPC call and init runs on every parent update
    @State private var contentHeight: CGFloat = 400
    @State private var actionsHeight: CGFloat = 120
    @State private var review = ReviewDraft()
    @State private var savedReview = ReviewDraft()
    @State private var reviewLoaded = false

    struct ReviewDraft: Hashable { var rating = 0, note = "" }

    var body: some View {
        Group {
            if let book, let meta {
                ScrollView {
                    info(book, meta)
                        .padding(20)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .safeAreaInset(edge: .bottom) {
                    actions(book, meta)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { actionsHeight = $0 }
                }
                .sheet(isPresented: $editing) { EditDetails(library: library, bookId: bookId, metadata: meta) }
                .sheet(isPresented: $showingWorldGallery) {
                    BookWorldGalleryView(library: library, bookId: bookId, title: meta.title)
                        .frame(minWidth: 720, minHeight: 560)
                }
                .sheet(isPresented: $showingTrailerStudio) {
                    BookTrailerStudioView(library: library, bookId: bookId, title: meta.title)
                        .frame(minWidth: 680, minHeight: 620)
                }
                .sheet(isPresented: $hardcover, onDismiss: { hardcoverOn = Keychain.hardcoverToken != nil }) { HardcoverSheet() }
                .confirmationDialog("Delete “\(meta.title)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        Task { try? await library.deleteBook(bookId) }
                        dismiss()
                    }
                } message: {
                    Text("The book and its file are removed from this library.")
                }
            } else {
                ContentUnavailableView("Select a Book", systemImage: "book.closed")
            }
        }
        .task(id: bookId) {
            candidates = nil
            reviewLoaded = false
            let r = try? await library.review(of: bookId)
            review = ReviewDraft(rating: r?.rating ?? 0, note: r?.note ?? "")
            savedReview = review
            reviewLoaded = true
            hardcoverOn = Keychain.hardcoverToken != nil
            let id = bookId
            do {
                // The book's hlc changes on every metadata edit, so unrelated commits (other books' reading state) re-emit
                // an equal value and are skipped without the metadata read.
                var last: (BookSummary?, String?)?
                for try await now in library.observe({ db in
                    (try Library.summary(db, id: id), try String.fetchOne(db, sql: "SELECT hlc FROM book WHERE id = ?", arguments: [id]))
                }) where now.0 != last?.0 || now.1 != last?.1 {
                    last = now
                    book = now.0
                    meta = try? await library.metadata(of: id)
                }
            } catch {}
        }
    }

    private func info(_ book: BookSummary, _ m: BookMetadata) -> some View {
        VStack(spacing: 14) {
            CoverImage(book: book, library: library, size: .detail)
                .frame(width: 136)
                .shadow(color: .black.opacity(0.45), radius: 14, y: 8)
            VStack(spacing: 4) {
                Text(m.title).font(.system(size: 20, weight: .semibold)).foregroundStyle(Nocturne.textPrimary).lineLimit(3)
                if !m.authors.isEmpty {
                    Text(m.authors.map(\.name).joined(separator: ", ")).font(.system(size: 13)).foregroundStyle(Nocturne.goldText)
                }
                if let s = m.series {
                    Text(m.seriesIndex.map { "\(s) · Book \($0.formatted())" } ?? s).font(.system(size: 12)).foregroundStyle(Nocturne.textSecondary)
                }
            }
            .multilineTextAlignment(.center)
            RatingStars(rating: $review.rating)
                .tint(Nocturne.gold)
                .disabled(!reviewLoaded)
                .accessibilityLabel("Your rating")
            hairline
            VStack(spacing: 6) {
                field("Publisher", m.publisher)
                field("Published", m.publishedDate)
                field("Language", m.language.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 })
                field("ISBN", m.isbn)
                field("Format", [book.format.rawValue.uppercased(), Int64(book.fileSize).formatted(.byteCount(style: .file))]
                    .compactMap { $0 }.joined(separator: " · "))
                field("Progress", book.progress.map { $0.formatted(.percent.precision(.fractionLength(0))) })
                field("Tags", m.tags.isEmpty ? nil : m.tags.joined(separator: ", "))
            }
            .font(.system(size: 13))
            if let d = m.description, !d.isEmpty {
                hairline
                Text(d).font(.system(size: 13)).foregroundStyle(Nocturne.textSecondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            reviewSection
            if let candidates { candidateList(candidates) }
            if let errorText { Text(errorText).font(.callout).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity)
    }

    private var hairline: some View { Nocturne.wash.opacity(0.08).frame(height: 1) }

    /// Rating and note, edited in place: saved a moment after the last change, when another book is picked, or on dismiss.
    private var reviewSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("How did it feel?", text: $review.note, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(Nocturne.textPrimary)
                .padding(10)
                .background(Nocturne.wash.opacity(0.05), in: .rect(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Nocturne.glassBorder, lineWidth: 1))
            if review.note.count >= 400 {
                Text("\(review.note.count)/\(Library.maxNoteLength)").font(.caption2).monospacedDigit().foregroundStyle(Nocturne.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(!reviewLoaded)
        .onChange(of: review.note) { if review.note.count > Library.maxNoteLength { review.note = String(review.note.prefix(Library.maxNoteLength)) } }
        .task(id: review) {
            guard reviewLoaded, review != savedReview else { return }
            try? await Task.sleep(for: .milliseconds(800))
            if !Task.isCancelled { await saveReview(bookId, review) }
        }
        .onChange(of: bookId) { old, _ in
            let draft = review // still the old book's edits: the new book's review loads after this
            Task { await saveReview(old, draft) }
        }
        .onDisappear { Task { await saveReview(bookId, review) } }
    }

    private func saveReview(_ id: String, _ draft: ReviewDraft) async {
        guard reviewLoaded, draft != savedReview else { return }
        savedReview = draft
        try? await library.setReview(bookId: id, rating: draft.rating, note: draft.note)
    }

    @ViewBuilder private func field(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label).foregroundStyle(Nocturne.textSecondary)
                Spacer(minLength: 8)
                Text(value).monospacedDigit().foregroundStyle(Nocturne.textPrimary).multilineTextAlignment(.trailing).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func candidateList(_ list: [MetadataCandidate]) -> some View {
        hairline
        Text("Matches").font(.headline).foregroundStyle(Nocturne.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
        if list.isEmpty {
            Text("No matches found online.").foregroundStyle(Nocturne.textSecondary)
        }
        ForEach(list, id: \.self) { c in
            HStack(alignment: .top, spacing: 10) {
                AsyncImage(url: c.coverURL) { $0.resizable().scaledToFit() } placeholder: { Rectangle().fill(.quaternary) }
                    .frame(width: 40, height: 60)
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.title).font(.callout.weight(.semibold)).foregroundStyle(Nocturne.textPrimary)
                    Text(c.authors.joined(separator: ", ")).font(.caption).foregroundStyle(Nocturne.textSecondary)
                    if let s = c.series {
                        Text(c.seriesIndex.map { "\(s) · Book \($0.formatted())" } ?? s).font(.caption).foregroundStyle(Nocturne.textSecondary)
                    }
                    Text([c.publisher, c.publishedDate, c.isbn, c.source.label]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(Nocturne.textTertiary)
                }
                Spacer()
                if applying == c {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Use") { apply(c) }.disabled(applying != nil)
                }
            }
            .accessibilityElement(children: .combine)
        }
        Button { hardcover = true } label: {
            Label(hardcoverOn ? "Hardcover Connected" : "Add Hardcover for Series Numbers",
                  systemImage: hardcoverOn ? "checkmark.circle" : "books.vertical").frame(maxWidth: .infinity)
        }
        .buttonStyle(GlassPill())
    }

    private func actions(_ book: BookSummary, _ m: BookMetadata) -> some View {
        VStack(spacing: 10) {
            Button { open(book.id) } label: {
                Text((book.progress ?? 0) > 0 ? "Continue Reading" : "Read").frame(maxWidth: .infinity)
            }
            .buttonStyle(SilverPillStyle())
            Button { fetch(m) } label: {
                Label(fetching ? "Searching…" : "Fetch Metadata and Cover", systemImage: "magnifyingglass").frame(maxWidth: .infinity)
            }
            .buttonStyle(GlassPill())
            .disabled(fetching)
            HStack(spacing: 10) {
                Button { showingWorldGallery = true } label: { Label("World & Art", systemImage: "map").frame(maxWidth: .infinity) }
                    .buttonStyle(GlassPill())
                Button { showingTrailerStudio = true } label: { Label("Trailer", systemImage: "film").frame(maxWidth: .infinity) }
                    .buttonStyle(GlassPill())
            }
            HStack(spacing: 10) {
                Button { editing = true } label: { Label("Edit", systemImage: "pencil").frame(maxWidth: .infinity) }
                    .buttonStyle(GlassPill())
                Button { confirmDelete = true } label: { Label("Delete", systemImage: "trash").frame(maxWidth: .infinity) }
                    .buttonStyle(GlassPill(tint: Color(red: 1, green: 0.45, blue: 0.45)))
            }
        }
        .padding(16)
    }

    private func fetch(_ m: BookMetadata) {
        fetching = true
        errorText = nil
        Task {
            candidates = await MetadataLookup.search(title: m.title, author: m.authors.first?.name, isbn: m.isbn,
                                                     language: m.language, hardcoverToken: Keychain.hardcoverToken)
            fetching = false
        }
    }

    private func apply(_ c: MetadataCandidate) {
        applying = c
        errorText = nil
        Task {
            do {
                try await library.applyMetadata(c, to: bookId)
                candidates = nil
            } catch {
                errorText = "Couldn’t apply this match: \(error.localizedDescription)"
            }
            applying = nil
        }
    }
}

/// Secondary glass capsule for the drawer's actions.
private struct GlassPill: ButtonStyle {
    var tint = Nocturne.textPrimary
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 14).frame(minHeight: 34)
            .background(Nocturne.wash.opacity(configuration.isPressed ? 0.14 : 0.08), in: .capsule)
            .overlay(Capsule().strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }
}

/// Title, authors, series and tags. Authors and tags are comma-separated.
struct EditDetails: View {
    let library: Library
    let bookId: String
    let metadata: BookMetadata
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var authors = ""
    @State private var series = ""
    @State private var seriesIndex = ""
    @State private var tags = ""
    @State private var height: CGFloat = 420
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Details").font(.headline).frame(maxWidth: .infinity)
            labeled("Title") { TextField("Title", text: $title) }
            labeled("Authors") { TextField("Comma-separated", text: $authors) }
            HStack {
                labeled("Series") { TextField("Series", text: $series) }
                labeled("Number") { TextField("#", text: $seriesIndex).frame(width: 60) }
            }
            labeled("Tags") { TextField("Comma-separated", text: $tags) }
            if let saveError { Text(saveError).font(.callout).foregroundStyle(.red) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .controlSize(.large)
            .padding(.top, 8)
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(minWidth: 380)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .onAppear {
            title = metadata.title
            authors = metadata.authors.map(\.name).joined(separator: ", ")
            series = metadata.series ?? ""
            seriesIndex = metadata.seriesIndex.map { $0.formatted(.number.grouping(.never)) } ?? ""
            tags = metadata.tags.joined(separator: ", ")
        }
    }

    private func labeled(_ label: String, @ViewBuilder _ field: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            field()
        }
    }

    /// Reads what `onAppear` wrote (locale decimal separator, no grouping) or a plain "1.5".
    static func parseIndex(_ s: String) -> Double? {
        let s = s.trimmingCharacters(in: .whitespaces)
        return Double(s) ?? (try? Double(s, format: .number))
    }

    private func save() {
        func split(_ s: String) -> [String] {
            s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        var m = metadata
        m.title = title.trimmingCharacters(in: .whitespaces)
        // ponytail: comma-separated authors, so "Doe, Jane" style names can't be entered; a token field when that matters.
        let names = split(authors)
        if names != metadata.authors.map(\.name) {
            m.authors = names.map { name in metadata.authors.first { $0.name == name } ?? Person(name: name) }
        }
        let s = series.trimmingCharacters(in: .whitespaces)
        m.series = s.isEmpty ? nil : s
        m.seriesIndex = s.isEmpty ? nil : Self.parseIndex(seriesIndex)
        m.tags = split(tags)
        Task {
            do {
                try await library.updateMetadata(bookId, m)
                dismiss()
            } catch {
                saveError = "Couldn’t save: \(error.localizedDescription)"
            }
        }
    }
}

extension MetadataCandidate.Source {
    var label: String {
        switch self {
        case .appleBooks: "Apple Books"
        case .openLibrary: "Open Library"
        case .googleBooks: "Google Books"
        case .hardcover: "Hardcover"
        case .wikidata: "Wikidata"
        case .inventaire: "Inventaire"
        case .crossref: "Crossref"
        case .bookBrainz: "BookBrainz"
        case .isfdb: "ISFDB"
        case .openBD: "OpenBD"
        case .dnb: "DNB"
        case .bnf: "BnF"
        }
    }
}

/// The person's own Hardcover API token (hardcover.app/account/api), checked before it's saved. Kept in the Keychain.
struct HardcoverSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var checking = false
    @State private var problem: String?
    @State private var height: CGFloat = 300
    private let saved = Keychain.hardcoverToken != nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Hardcover").font(.headline).frame(maxWidth: .infinity)
            Text("Hardcover adds series names and book numbers to metadata matches. Copy the API token from your Hardcover account and paste it here. It stays on this device.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("Get Your Token at hardcover.app", destination: URL(string: "https://hardcover.app/account/api")!)
            SecureField(saved ? "Paste a new token to replace it" : "API token", text: $token)
                .textFieldStyle(.roundedBorder)
            if let problem { Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 8)
            Button { save() } label: {
                Text(checking ? "Checking…" : "Save").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(checking || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            HStack {
                if saved {
                    Button("Disconnect", role: .destructive) { Keychain.hardcoverToken = nil; dismiss() }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .controlSize(.large)
        .padding(20)
        .frame(minWidth: 380)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
    }

    private func save() {
        checking = true
        problem = nil
        Task {
            if await MetadataLookup.hardcoverUser(token: token) != nil {
                Keychain.hardcoverToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
                dismiss()
            } else {
                problem = "Hardcover didn’t accept this token. Check you copied all of it, and that you’re online."
            }
            checking = false
        }
    }
}
