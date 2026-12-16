// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import WebKit
import AppKit

/// The user's text selection in the open chapter. `start`/`end` are reader.js anchors (`<child path>:<offset>`);
/// `end`'s offset may equal its text node's length.
struct ReaderSelection: Decodable, Equatable {
    var text: String
    var start: String
    var end: String
    /// The enclosing block's text around the selection (reader.js `selection()`); only used to find its sentence.
    var context: String?
    var spineIndex = 0

    private enum CodingKeys: String, CodingKey { case text, start, end, context }
}

/// An item the reader adds to the system's selection menu (iPad edit menu, Mac context menu).
struct SelectionAction {
    let title: String
    let systemImage: String
    let perform: @MainActor (ReaderSelection) -> Void
}

/// WKWebView that puts the reader's own items in front of the system's selection menu
/// (Look Up, Translate, Speak and Copy stay as the system provides them).
final class ReaderWebView: WKWebView {
    var selectionActions: [SelectionAction] = []
    var fetchSelection: (@MainActor () async -> ReaderSelection?)?
    /// iPad: the reader shows its own selection sheet, so the system edit menu is removed (see `buildMenu`).
    var usesSelectionSheet = false

    private func run(_ action: SelectionAction) {
        Task { @MainActor in
            if let s = await fetchSelection?() { action.perform(s) }
        }
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        // Only when text is selected: WebKit offers Copy then.
        guard !selectionActions.isEmpty,
              menu.items.contains(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierCopy" }) else { return }
        menu.insertItem(.separator(), at: 0)
        for (i, a) in selectionActions.enumerated().reversed() {
            let item = NSMenuItem(title: a.title, action: #selector(menuAction(_:)), keyEquivalent: "")
            item.tag = i
            item.target = self
            item.image = NSImage(systemSymbolName: a.systemImage, accessibilityDescription: nil)
            menu.insertItem(item, at: 0)
        }
    }

    @objc private func menuAction(_ item: NSMenuItem) {
        if selectionActions.indices.contains(item.tag) { run(selectionActions[item.tag]) }
    }
}
