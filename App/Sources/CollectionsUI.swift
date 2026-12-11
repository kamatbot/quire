// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI

/// Sidebar state for creating, renaming and deleting collections.
@MainActor @Observable final class SidebarCollectionActions {
    var creating = false
    var renaming: BookGroup?
    var deleting: BookGroup?
    var name = ""

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    func beginCreate() {
        name = ""
        creating = true
    }

    func beginRename(_ collection: BookGroup) {
        name = collection.name
        renaming = collection
    }

    func commitCreate(in library: Library) {
        let trimmed = trimmedName
        creating = false
        name = ""
        guard !trimmed.isEmpty else { return }
        Task { _ = try? await library.createCollection(named: trimmed) }
    }

    func commitRename(in library: Library) {
        let target = renaming
        let trimmed = trimmedName
        renaming = nil
        name = ""
        guard let target, !trimmed.isEmpty else { return }
        Task { try? await library.renameCollection(target.id, to: trimmed) }
    }

    func commitDelete(in library: Library, selection: Binding<SidebarItem?>) {
        guard let target = deleting else { return }
        deleting = nil
        if case .collection(let id, _) = selection.wrappedValue, id == target.id {
            selection.wrappedValue = .all
        }
        Task { try? await library.deleteCollection(target.id) }
    }
}

struct NewCollectionSidebarButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("New Collection…", systemImage: "plus")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct SidebarCollectionDialogs: ViewModifier {
    let library: Library
    @Bindable var actions: SidebarCollectionActions
    @Binding var selection: SidebarItem?

    func body(content: Content) -> some View {
        content
            .alert("New Collection", isPresented: $actions.creating) {
                TextField("Collection name", text: $actions.name)
                Button("Cancel", role: .cancel) { actions.name = "" }
                Button("Create") { actions.commitCreate(in: library) }
                    .disabled(actions.trimmedName.isEmpty)
            }
            .alert("Rename Collection", isPresented: Binding(
                get: { actions.renaming != nil },
                set: { if !$0 { actions.renaming = nil; actions.name = "" } }
            )) {
                TextField("Collection name", text: $actions.name)
                Button("Cancel", role: .cancel) { actions.renaming = nil; actions.name = "" }
                Button("Rename") { actions.commitRename(in: library) }
                    .disabled(actions.trimmedName.isEmpty)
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
                Text("The books in this collection stay in your library.")
            }
    }
}

/// Book context-menu items for managing collection membership.
struct BookCollectionMenu: View {
    let library: Library
    let bookId: String
    let scope: Scope
    let state: CollectionMenuState
    let onNewCollection: (String) -> Void

    var body: some View {
        Menu("Add to Collection", systemImage: "rectangle.stack.badge.plus") {
            ForEach(state.items) { c in
                let member = state.contains(bookId, in: c.id)
                Toggle(c.name, isOn: Binding(
                    get: { member },
                    set: { add in
                        let library = library, bookId = bookId, collectionId = c.id
                        Task {
                            if add { try? await library.addBook(bookId, toCollection: collectionId) }
                            else { try? await library.removeBook(bookId, fromCollection: collectionId) }
                        }
                    }
                ))
            }
            if !state.items.isEmpty { Divider() }
            Button("New Collection…", systemImage: "plus") { onNewCollection(bookId) }
        }
        if case .collection(let collectionId) = scope.filter {
            Button("Remove from Collection", systemImage: "rectangle.stack.badge.minus") {
                let library = library, bookId = bookId
                Task { try? await library.removeBook(bookId, fromCollection: collectionId) }
            }
        }
    }
}

struct NewCollectionForBookAlert: ViewModifier {
    let library: Library
    @Binding var bookId: String?
    @State private var name = ""

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    func body(content: Content) -> some View {
        content
            .alert("New Collection", isPresented: Binding(
                get: { bookId != nil },
                set: { if !$0 { bookId = nil; name = "" } }
            )) {
                TextField("Collection name", text: $name)
                Button("Cancel", role: .cancel) { bookId = nil; name = "" }
                Button("Create") {
                    let target = bookId, trimmed = trimmedName
                    bookId = nil
                    name = ""
                    guard let target, !trimmed.isEmpty else { return }
                    Task {
                        if let id = try? await library.createCollection(named: trimmed) {
                            try? await library.addBook(target, toCollection: id)
                        }
                    }
                }
                .disabled(trimmedName.isEmpty)
            }
    }
}
