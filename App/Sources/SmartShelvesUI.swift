// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sidebar State & Helpers

/// Sidebar state for creating, editing, and deleting smart shelves.
@MainActor @Observable final class SidebarSmartShelfActions {
    var creating = false
    var editing: SmartShelf?
    var deleting: SmartShelf?

    func commitDelete(in library: Library, selection: Binding<SidebarItem?>) {
        guard let target = deleting else { return }
        deleting = nil
        if case .smartShelf(let id, _) = selection.wrappedValue, id == target.id {
            selection.wrappedValue = .all
        }
        Task { try? await library.deleteSmartShelf(target.id) }
    }
}

struct NewSmartShelfSidebarButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("New Smart Shelf…", systemImage: "plus")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct SidebarSmartShelfDialogs: ViewModifier {
    let library: Library
    @Bindable var actions: SidebarSmartShelfActions
    @Binding var selection: SidebarItem?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $actions.creating) {
                SmartShelfEditorSheet(library: library)
            }
            .sheet(item: $actions.editing) { shelf in
                SmartShelfEditorSheet(library: library, shelf: shelf)
            }
            .confirmationDialog(
                "Delete “\(actions.deleting?.name ?? "")”?",
                isPresented: Binding(
                    get: { actions.deleting != nil },
                    set: { if !$0 { actions.deleting = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    actions.commitDelete(in: library, selection: $selection)
                }
            } message: {
                Text("The books in this smart shelf stay in your library.")
            }
    }
}

// MARK: - Smart Shelf Editor Sheet

private struct EditableRule: Identifiable, Hashable {
    let id = UUID()
    var rule: SmartShelfRule
}

private enum RuleKind: String, CaseIterable, Identifiable {
    case status
    case tag
    case notTag
    case author
    case series
    case inSeries
    case format
    case minRating
    case hasCover
    case addedWithinDays

    var id: Self { self }

    var label: String {
        switch self {
        case .status: "Reading Status"
        case .tag: "Has Tag"
        case .notTag: "Excludes Tag"
        case .author: "Author Contains"
        case .series: "Series Contains"
        case .inSeries: "Series Membership"
        case .format: "Format"
        case .minRating: "Minimum Rating"
        case .hasCover: "Cover"
        case .addedWithinDays: "Added Within"
        }
    }

    init(rule: SmartShelfRule) {
        switch rule {
        case .status: self = .status
        case .tag: self = .tag
        case .notTag: self = .notTag
        case .author: self = .author
        case .series: self = .series
        case .inSeries: self = .inSeries
        case .format: self = .format
        case .minRating: self = .minRating
        case .hasCover: self = .hasCover
        case .addedWithinDays: self = .addedWithinDays
        }
    }

    func defaultRule(preservingTextFrom previous: SmartShelfRule?) -> SmartShelfRule {
        let carriedText: String = switch previous {
        case .tag(let s), .notTag(let s), .author(let s), .series(let s): s
        default: ""
        }
        return switch self {
        case .status: .status(.unread)
        case .tag: .tag(carriedText)
        case .notTag: .notTag(carriedText)
        case .author: .author(carriedText)
        case .series: .series(carriedText)
        case .inSeries: .inSeries(true)
        case .format: .format(.epub)
        case .minRating: .minRating(4)
        case .hasCover: .hasCover(true)
        case .addedWithinDays: .addedWithinDays(30)
        }
    }
}

private struct SmartShelfPreset: Identifiable {
    let id: String
    let name: String
    let definition: SmartShelfDefinition

    init(name: String, definition: SmartShelfDefinition) {
        self.id = name
        self.name = name
        self.definition = definition
    }

    static let all: [SmartShelfPreset] = [
        SmartShelfPreset(
            name: "Unread Fantasy",
            definition: SmartShelfDefinition(match: .all, rules: [.status(.unread), .tag("Fantasy")])
        ),
        SmartShelfPreset(
            name: "Top Rated",
            definition: SmartShelfDefinition(match: .all, rules: [.minRating(4)])
        ),
        SmartShelfPreset(
            name: "Recent Additions",
            definition: SmartShelfDefinition(match: .all, rules: [.addedWithinDays(30)])
        ),
        SmartShelfPreset(
            name: "Series in Progress",
            definition: SmartShelfDefinition(match: .all, rules: [.status(.reading), .inSeries(true)])
        ),
        SmartShelfPreset(
            name: "Missing Covers",
            definition: SmartShelfDefinition(match: .all, rules: [.hasCover(false)])
        ),
    ]
}

struct SmartShelfEditorSheet: View {
    let library: Library
    let shelf: SmartShelf?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var match: SmartShelfDefinition.MatchMode
    @State private var rules: [EditableRule]
    @State private var previewCount: Int?
    @State private var saving = false
    @State private var errorMessage: String?

    init(library: Library, shelf: SmartShelf? = nil) {
        self.library = library
        self.shelf = shelf
        _name = State(initialValue: shelf?.name ?? "")
        _match = State(initialValue: shelf?.definition.match ?? .all)
        let initialRules = shelf?.definition.rules ?? [.status(.unread)]
        _rules = State(initialValue: initialRules.map { EditableRule(rule: $0) })
    }

    private var definition: SmartShelfDefinition {
        SmartShelfDefinition(match: match, rules: rules.map(\.rule))
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && !rules.isEmpty && !saving && !rules.contains { r in
            // A blank text rule would silently match nothing (or everything, for "excludes tag").
            switch r.rule {
            case .tag(let t), .notTag(let t), .author(let t), .series(let t): t.trimmingCharacters(in: .whitespaces).isEmpty
            default: false
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                nameSection
                presetsSection
                matchSection
                rulesSection
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            .padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            footer
        }
        .frame(width: 500)
        .frame(minHeight: 380, maxHeight: 620)
        .task(id: definition) {
            previewCount = try? await library.bookCount(for: definition)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(shelf == nil ? "New Smart Shelf" : "Edit Smart Shelf")
                .font(.title3.weight(.semibold))
            Spacer()
            let count = previewCount ?? 0
            Label("\(count.formatted()) \(count == 1 ? "book" : "books")", systemImage: "books.vertical")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private var nameSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Name").font(.caption).foregroundStyle(.secondary)
            TextField("e.g. Unread Fantasy", text: $name)
                .textFieldStyle(.roundedBorder)
        }
    }

    private var presetsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Templates").font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SmartShelfPreset.all) { preset in
                        Button(preset.name) {
                            applyPreset(preset)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var matchSection: some View {
        HStack {
            Text("Match")
                .font(.subheadline.weight(.medium))
            Spacer()
            Picker("Match", selection: $match) {
                Text("All rules").tag(SmartShelfDefinition.MatchMode.all)
                Text("Any rule").tag(SmartShelfDefinition.MatchMode.any)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
        }
    }

    private var rulesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rules").font(.caption).foregroundStyle(.secondary)
            ForEach($rules) { $entry in
                RuleEditorRow(rule: $entry.rule, canRemove: rules.count > 1) {
                    rules.removeAll { $0.id == entry.id }
                }
            }
            Button("Add Rule", systemImage: "plus.circle") {
                rules.append(EditableRule(rule: .tag("")))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var footer: some View {
        HStack {
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button(shelf == nil ? "Create" : "Save") { save() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.bar)
    }

    private func applyPreset(_ preset: SmartShelfPreset) {
        if trimmedName.isEmpty || SmartShelfPreset.all.contains(where: { $0.name == trimmedName }) {
            name = preset.name
        }
        match = preset.definition.match
        rules = preset.definition.rules.map { EditableRule(rule: $0) }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        errorMessage = nil
        let targetName = trimmedName
        let targetDef = definition
        Task {
            do {
                if let shelf {
                    try await library.updateSmartShelf(id: shelf.id, name: targetName, definition: targetDef)
                } else {
                    _ = try await library.createSmartShelf(named: targetName, definition: targetDef)
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                saving = false
            }
        }
    }
}

private struct RuleEditorRow: View {
    @Binding var rule: SmartShelfRule
    let canRemove: Bool
    let onRemove: () -> Void

    private var kindBinding: Binding<RuleKind> {
        Binding(
            get: { RuleKind(rule: rule) },
            set: { newKind in
                guard newKind != RuleKind(rule: rule) else { return }
                rule = newKind.defaultRule(preservingTextFrom: rule)
            }
        )
    }

    var body: some View {
        HStack(spacing: 8) {
            Picker("Rule", selection: kindBinding) {
                ForEach(RuleKind.allCases) { kind in
                    Text(kind.label).tag(kind)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 165)

            valueEditor
                .frame(maxWidth: .infinity, alignment: .leading)

            Button("Remove rule", systemImage: "minus.circle.fill", role: .destructive, action: onRemove)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(canRemove ? .secondary : .quaternary)
                .disabled(!canRemove)
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder private var valueEditor: some View {
        switch rule {
        case .status(let status):
            Picker("Status", selection: Binding(
                get: { status },
                set: { rule = .status($0) }
            )) {
                Text("Unread").tag(ReadingStatus.unread)
                Text("Reading").tag(ReadingStatus.reading)
                Text("Finished").tag(ReadingStatus.finished)
            }
            .labelsHidden()

        case .tag(let text):
            TextField("Tag name", text: Binding(
                get: { text },
                set: { rule = .tag($0) }
            ))
            .textFieldStyle(.roundedBorder)

        case .notTag(let text):
            TextField("Tag name", text: Binding(
                get: { text },
                set: { rule = .notTag($0) }
            ))
            .textFieldStyle(.roundedBorder)

        case .author(let text):
            TextField("Author substring", text: Binding(
                get: { text },
                set: { rule = .author($0) }
            ))
            .textFieldStyle(.roundedBorder)

        case .series(let text):
            TextField("Series substring", text: Binding(
                get: { text },
                set: { rule = .series($0) }
            ))
            .textFieldStyle(.roundedBorder)

        case .inSeries(let yes):
            Picker("Series", selection: Binding(
                get: { yes },
                set: { rule = .inSeries($0) }
            )) {
                Text("In a series").tag(true)
                Text("Standalone").tag(false)
            }
            .labelsHidden()

        case .format(let format):
            Picker("Format", selection: Binding(
                get: { format },
                set: { rule = .format($0) }
            )) {
                ForEach(BookFormat.allCases, id: \.self) { f in
                    Text(f.rawValue.uppercased()).tag(f)
                }
            }
            .labelsHidden()

        case .minRating(let stars):
            Picker("Minimum Rating", selection: Binding(
                get: { min(max(stars, 1), 5) },
                set: { rule = .minRating($0) }
            )) {
                ForEach(1...5, id: \.self) { n in
                    Text("\(n)+ ★").tag(n)
                }
            }
            .labelsHidden()

        case .hasCover(let yes):
            Picker("Cover", selection: Binding(
                get: { yes },
                set: { rule = .hasCover($0) }
            )) {
                Text("Has cover").tag(true)
                Text("No cover").tag(false)
            }
            .labelsHidden()

        case .addedWithinDays(let days):
            Stepper(
                value: Binding(
                    get: { max(1, days) },
                    set: { rule = .addedWithinDays($0) }
                ),
                in: 1...3650
            ) {
                Text("\(max(1, days)) \(days == 1 ? "day" : "days")")
                    .monospacedDigit()
            }
        }
    }
}

// MARK: - Mac Watched Drop Folder UI

extension FocusedValues {
    @Entry var chooseDropFolder: (@MainActor () -> Void)?
}

struct WatchFolderCommandGroup: View {
    let monitor: WatchFolderMonitor?
    @FocusedValue(\.chooseDropFolder) private var chooseDropFolder

    var body: some View {
        Divider()
        Button("Choose Drop Folder…") { chooseDropFolder?() }
            .disabled(chooseDropFolder == nil)
        if let monitor {
            Button("Scan Drop Folder Now") {
                Task { await monitor.scanNow() }
            }
            .disabled(!monitor.isActive || monitor.isScanning)
            Button("Stop Watching Drop Folder") {
                monitor.stop()
            }
            .disabled(!monitor.isActive)
        }
    }
}

struct WatchFolderToolbarButton: View {
    let monitor: WatchFolderMonitor
    let onChooseFolder: () -> Void
    @State private var showPopover = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            Label("Drop Folder", systemImage: "folder.badge.gearshape")
                .overlay(alignment: .topTrailing) {
                    if monitor.isActive {
                        Circle()
                            .fill(Nocturne.syncGreen)
                            .frame(width: 7, height: 7)
                            .offset(x: 2, y: -2)
                    }
                }
        }
        .help(monitor.isActive
              ? "Watching \(monitor.folderURL?.lastPathComponent ?? "folder")"
              : "Watch a folder to auto-import new books")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            WatchFolderPopover(monitor: monitor) {
                showPopover = false
                onChooseFolder()
            }
        }
    }
}

struct WatchFolderPopover: View {
    let monitor: WatchFolderMonitor
    let onChooseFolder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Watched Drop Folder", systemImage: "tray.and.arrow.down")
                    .font(.headline)
                Spacer()
                Text(monitor.isActive ? "Active" : "Off")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(monitor.isActive ? Nocturne.syncGreen : .secondary)
            }

            if let url = monitor.folderURL, monitor.isActive {
                VStack(alignment: .leading, spacing: 3) {
                    Text(url.lastPathComponent)
                        .font(.subheadline.weight(.medium))
                    Text(url.path(percentEncoded: false))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 8, style: .continuous))

                if monitor.isScanning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Scanning for new books…").font(.caption).foregroundStyle(.secondary)
                    }
                } else if let lastScan = monitor.lastScanDate {
                    Text("Last scan \(lastScan.formatted(.relative(presentation: .named))) · \(monitor.lastImportedCount) imported")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Automatically imports EPUB, PDF, MOBI, AZW3, and CBZ files added to a folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = monitor.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                Button("Choose Drop Folder…", action: onChooseFolder)
                    .buttonStyle(.borderedProminent)
                Spacer()
                if monitor.isActive {
                    Button("Scan Now") {
                        Task { await monitor.scanNow() }
                    }
                    .disabled(monitor.isScanning)
                    Button("Stop Watching", role: .destructive) {
                        monitor.stop()
                    }
                }
            }
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 340)
    }
}
