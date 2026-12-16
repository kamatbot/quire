// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI

struct SearchView: View {
    let model: EPUBReaderModel
    @Binding var query: String
    var notice: String? = nil
    let onPick: (BookSearch.Hit, String) -> Void

    @State private var hits: [BookSearch.Hit] = []
    @State private var searchedQuery = ""
    @State private var isSearching = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        content
            .onAppear { fieldFocused = true }
            .task { _ = await model.chapterTexts() }
            .task(id: query) {
                let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard q.count >= 2 else {
                    hits = []
                    searchedQuery = ""
                    isSearching = false
                    return
                }
                isSearching = true
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                let chapters = await model.chapterTexts()
                guard !Task.isCancelled else { return }
                let search = Task.detached(priority: .userInitiated) { BookSearch.search(q, in: chapters) }
                let found = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() } // next keystroke stops the scan
                guard !Task.isCancelled else { return }
                hits = found
                searchedQuery = q
                isSearching = false
            }
    }

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 0) {
            if let cleanNotice {
                noticeBanner(cleanNotice)
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
            }
            searchBar
                .padding(12)
            Divider()
            if !hits.isEmpty {
                countLine
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                Divider()
                ScrollView {
                    resultsList
                }
            } else if isSearching {
                searchingLabel
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else if !searchedQuery.isEmpty {
                ContentUnavailableView.search(text: searchedQuery)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Search This Book", systemImage: "magnifyingglass",
                                       description: Text("Type two or more letters."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var cleanNotice: String? {
        guard let clean = notice?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
        return clean
    }

    private func noticeBanner(_ clean: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass.circle")
                .foregroundStyle(.secondary)
            Text(clean)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.fill.quaternary, in: .rect(cornerRadius: 8))
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search in book", text: $query)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .onSubmit {
                    if let first = hits.first { onPick(first, searchedQuery) }
                }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 8))
    }

    private var searchingLabel: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Searching…").foregroundStyle(.secondary)
        }
        .padding(.top, 16)
    }

    private var countLine: some View {
        Text(hits.count == 1 ? "1 match" : "\(hits.count) matches")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var resultsList: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(hits) { hit in
                Button { onPick(hit, searchedQuery) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(chapterTitle(for: hit.spineIndex))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(highlightedSnippet(hit))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 16)
            }
        }
    }

    private func chapterTitle(for spineIndex: Int) -> String {
        if let title = model.tocRows.last(where: { ($0.spineIndex ?? .max) <= spineIndex })?.title, !title.isEmpty {
            return title
        }
        return "Chapter \(spineIndex + 1)"
    }

    private func highlightedSnippet(_ hit: BookSearch.Hit) -> AttributedString {
        var s = AttributedString(hit.snippet)
        if let range = Range(hit.matchRange, in: s) {
            s[range].font = .subheadline.bold()
            s[range].foregroundColor = .primary
        }
        return s
    }
}
