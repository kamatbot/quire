// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI
import UniformTypeIdentifiers

/// Pure local Markdown export preview for Journal groups.
/// Lists exact included fields, shows escaped Markdown preview, and supports Cancel without touching sync.
struct JournalExportSheet: View {
    let groups: [JournalBookGroup]
    let onSaveMarkdown: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var state = JournalExportState()

    private var preview: JournalMarkdownExportPreview {
        state.buildPreview(from: groups)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Form {
                    Section("Export Options") {
                        TextField("Document Title", text: $state.title)
                        Toggle("Include private margin notes", isOn: $state.includeNotes)
                        Toggle("Include passage locators", isOn: $state.includeLocators)
                    }

                    Section("Included Fields") {
                        Text(preview.includedFields.joined(separator: ", "))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        LabeledContent("Books", value: "\(preview.bookCount)")
                        LabeledContent("Entries", value: "\(preview.entryCount)")
                    }

                    Section("Escaped Markdown Preview") {
                        ScrollView {
                            Text(preview.markdown)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4)
                        }
                        .frame(minHeight: 200, maxHeight: 320)
                    }
                }
                .formStyle(.grouped)
            }
            .navigationTitle("Export Journal Markdown")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Markdown…") {
                        let md = preview.markdown
                        dismiss()
                        onSaveMarkdown(md)
                    }
                    .disabled(preview.entryCount == 0)
                }
            }
        }
        .frame(minWidth: 520, idealWidth: 580, minHeight: 540, idealHeight: 620)
    }
}
