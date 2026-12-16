// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI

struct FirstImport: View {
    var guide: BookSummary?
    var chooseFiles: () -> Void
    var chooseFolder: () -> Void
    var importHistory: () -> Void
    var open: (String) -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(Importer.self) private var importer

    var body: some View {
        GeometryReader { geo in
            let short = geo.size.height < 750
            ScrollView {
                VStack(spacing: short ? 11 : 16) {
                    if sizeClass == .compact { QuireMark() }
                    ZStack {
                        Image("FirstLeft").resizable().frame(width: 108, height: 162)
                            .clipShape(.rect(cornerRadius: 5)).rotationEffect(.degrees(-14)).offset(x: -75, y: 12)
                        Image("FirstRight").resizable().frame(width: 108, height: 162)
                            .clipShape(.rect(cornerRadius: 5)).rotationEffect(.degrees(14)).offset(x: 75, y: 12)
                        Image("FirstBook").resizable().frame(width: 130, height: 195)
                            .clipShape(.rect(cornerRadius: 5)).shadow(color: .black.opacity(0.45), radius: 10, y: 5)
                    }
                    .frame(width: 300, height: 218)
                    .background(RadialGradient(colors: [Nocturne.gold.opacity(0.17), .clear], center: .center,
                                               startRadius: 30, endRadius: 165))
                    .scaleEffect(short ? 0.72 : 1)
                    .frame(height: short ? 154 : 218)
                    .accessibilityHidden(true)
                    Text("Start your library").font(.system(.largeTitle, design: .serif, weight: .medium))
                        .accessibilityAddTraits(.isHeader)
                    Text("Open a book you own or bring in your reading history.")
                        .font(.body).foregroundStyle(Nocturne.textSecondary).fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 12) {
                        Button(action: chooseFiles) {
                            Label("Choose books…", systemImage: "folder")
                        }
                        .buttonStyle(ReadingButton())
                        .accessibilityIdentifier("first-import-files")
                        VStack(spacing: 0) {
                            choice("Import Calibre library", "books.vertical", chooseFolder)
                            Divider()
                            choice("Import reading history…", "clock.arrow.circlepath", importHistory)
                        }
                        .padding(.horizontal, 16)
                        .background(Nocturne.panel.opacity(0.8), in: .rect(cornerRadius: 20))
                        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(Nocturne.glassBorder) }
                    }
                    .disabled(importer.running)
                    Text("DRM-free EPUB, PDF, MOBI, AZW3 and CBZ")
                        .font(.caption).foregroundStyle(Nocturne.textSecondary)
                    if let guide {
                        Button("Read the Quire guide", systemImage: "book") { open(guide.id) }
                            .buttonStyle(.plain).foregroundStyle(Nocturne.goldText).frame(minHeight: 44)
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 355)
                .padding(22)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
        }
    }

    private func choice(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(Nocturne.goldText).frame(width: 24)
                Text(title).multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .frame(minHeight: 55).contentShape(.rect)
        }.buttonStyle(.plain)
    }
}

struct ReadingButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 46)
            .foregroundStyle(Nocturne.silverInk)
            .background(Nocturne.silver, in: .capsule)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(.capsule)
    }
}

struct ImportStatusBar: View {
    let importer: Importer

    var body: some View {
        if importer.running {
            HStack {
                if importer.total > 0 {
                    ProgressView(value: Double(importer.done), total: Double(importer.total)).frame(width: 90)
                    Text("Importing \(importer.done) of \(importer.total)…").monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                    Text("Reading library…")
                }
            }
            .font(.callout).padding().background(.bar, in: .capsule).padding(8)
        }
    }
}

struct ImportResults: View {
    let library: Library
    let result: ImportSummary
    let open: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var preview: [BookSummary] = []
    @State private var expanded = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Text("^[\(result.added.count) book](inflect: true) added")
                        .font(.system(.title, design: .serif)).accessibilityAddTraits(.isHeader)
                    if !result.existing.isEmpty { Text("\(result.existing.count) already in library").foregroundStyle(.secondary) }
                    if result.firstID == nil && result.skipped.isEmpty {
                        Text("No EPUBs or PDFs were found in this Calibre library.")
                    }
                    if !result.skipped.isEmpty {
                        Button {
                            expanded.toggle()
                        } label: {
                            Label("\(result.skipped.count) skipped · \(expanded ? "Hide reasons" : "Show reasons")",
                                  systemImage: "exclamationmark.circle")
                        }
                        if expanded {
                            ForEach(result.skipped.indices, id: \.self) { index in
                                let item = result.skipped[index]
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title).fontWeight(.medium)
                                    Text(item.reason).foregroundStyle(.secondary)
                                }.textSelection(.enabled)
                            }
                        }
                    }
                    ForEach(preview) { book in
                        Button { open(book.id) } label: {
                            HStack(spacing: 12) {
                                CoverImage(book: book, library: library).frame(width: 39, height: 58)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(book.title).lineLimit(2).fontWeight(.medium)
                                    Text(book.authors).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.contentShape(.rect)
                        }.buttonStyle(.plain)
                    }
                }.padding(22)
            }
            .safeAreaInset(edge: .bottom) {
                if let id = result.firstID {
                    Button("Open \(preview.first?.title ?? "book")", systemImage: "book") { open(id) }
                        .buttonStyle(ReadingButton()).lineLimit(2).padding()
                }
            }
            .background(Nocturne.obsidian)
            .toolbar { Button("View library") { dismiss() } }
            .task {
                expanded = result.firstID == nil
                preview = []
                var seen = Set<String>()
                let ids = result.added.isEmpty ? result.existing : result.added
                for id in ids.prefix(6) where seen.insert(id).inserted {
                    if let summary = try? await library.summary(id: id) { preview.append(summary) }
                }
            }
        }
        .frame(width: 475, height: 540)
    }
}
