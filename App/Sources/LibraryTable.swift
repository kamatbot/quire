// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AppKit
import LibraryCore
import Observation
import SwiftUI

/// The Mac list view: a fixed-row-height NSTableView over `BookWindow`. SwiftUI's `Table` leaves its NSTableView on
/// automatic row heights, which measures every visible cell through autolayout on every scroll step.
struct LibraryTable: NSViewRepresentable {
    let window: BookWindow
    let library: Library
    let selected: Int?
    let select: (Int?) -> Void
    let sort: SortOption
    let reversed: Bool
    let onSort: (SortOption, Bool) -> Void
    let open: (BookSummary) -> Void
    let delete: (BookSummary) -> Void
    let menu: (BookSummary, Int) -> AnyView

    /// id, header title, sort, width (fixed when `fixed`), hidden until the person shows it.
    private struct Column {
        let id: String, title: String, sort: SortOption?, width: CGFloat
        var fixed = false, hidden = false
    }
    private static let columns = [
        Column(id: "cover", title: "", sort: nil, width: 26, fixed: true),
        Column(id: "title", title: "Title", sort: .title, width: 109),
        Column(id: "author", title: "Author", sort: .author, width: 109),
        Column(id: "series", title: "Series", sort: .series, width: 109),
        Column(id: "format", title: "Format", sort: .format, width: 60, fixed: true),
        Column(id: "progress", title: "Progress", sort: .progress, width: 70, fixed: true),
        Column(id: "added", title: "Date Added", sort: .dateAdded, width: 95),
        Column(id: "opened", title: "Last Opened", sort: .recentlyRead, width: 95),
        Column(id: "finished", title: "Date Finished", sort: .finished, width: 95),
        Column(id: "published", title: "Published", sort: .published, width: 70, hidden: true),
        Column(id: "size", title: "Size", sort: .size, width: 70, hidden: true),
    ]
    private static let hiddenKey = "listHiddenColumns"

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let c = context.coordinator
        let table = BookTableView()
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.usesAutomaticRowHeights = false
        table.rowHeight = 44
        table.intercellSpacing = NSSize(width: 17, height: 0)
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = c
        table.delegate = c
        table.target = c
        table.doubleAction = #selector(Coordinator.doubleClicked)
        table.coordinator = c
        c.table = table

        let hidden = UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? Self.columns.filter(\.hidden).map(\.id)
        for col in Self.columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(col.id))
            column.title = col.title
            column.width = col.width
            column.minWidth = col.fixed ? col.width : 10
            column.maxWidth = col.fixed ? col.width : .greatestFiniteMagnitude
            column.resizingMask = col.fixed ? [] : [.userResizingMask, .autoresizingMask]
            if let sort = col.sort {
                column.sortDescriptorPrototype = NSSortDescriptor(key: sort.rawValue, ascending: !sort.descendingFirst)
            }
            column.isHidden = hidden.contains(col.id)
            table.addTableColumn(column)
        }
        table.autosaveName = "libraryList" // widths and order; hidden columns are kept under `hiddenKey`
        table.autosaveTableColumns = true

        // Right-click on the header shows or hides columns.
        let headerMenu = NSMenu()
        headerMenu.delegate = c
        table.headerView?.menu = headerMenu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(c, selector: #selector(Coordinator.scrolled), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync()
    }

    final class BookTableView: NSTableView {
        weak var coordinator: Coordinator?

        override func menu(for event: NSEvent) -> NSMenu? {
            let row = row(at: convert(event.locationInWindow, from: nil))
            return row >= 0 ? coordinator?.menu(for: row) : super.menu(for: event)
        }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 36, 76: coordinator?.openSelected() // return, enter
            case 51, 117: coordinator?.deleteSelected() // delete, forward delete
            default: super.keyDown(with: event)
            }
        }

        @objc func delete(_ sender: Any?) { coordinator?.deleteSelected() }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: LibraryTable
        weak var table: BookTableView?
        private var applying = false
        private var token = 0
        private var watchedPages: ClosedRange<Int>?

        init(_ parent: LibraryTable) { self.parent = parent }

        // MARK: Keeping the table in step with SwiftUI state and the window's pages

        func sync() {
            guard let table else { return }
            if table.numberOfRows != parent.window.count {
                table.reloadData()
            }
            applying = true
            defer { applying = false }
            let order = NSSortDescriptor(key: parent.sort.rawValue, ascending: parent.reversed == parent.sort.descendingFirst)
            if table.sortDescriptors.first?.key != order.key || table.sortDescriptors.first?.ascending != order.ascending {
                table.sortDescriptors = [order]
            }
            let want = parent.selected ?? -1
            if table.selectedRow != want {
                if want >= 0 && want < table.numberOfRows { table.selectRowIndexes([want], byExtendingSelection: false) } else { table.deselectAll(nil) }
            }
            watch()
        }

        /// Re-renders the visible cells whenever a page they read lands, is evicted, or the query changes: the cells
        /// are AppKit views, so they don't observe `BookWindow` by themselves.
        private func watch(force: Bool = false) {
            guard let table else { return }
            let rows = table.rows(in: table.visibleRect)
            let last = min(rows.location + rows.length, parent.window.count)
            let pages = rows.location / BookWindow.pageSize...max(rows.location, last - 1) / BookWindow.pageSize
            guard force || pages != watchedPages else { return }
            watchedPages = rows.length > 0 ? pages : nil // not laid out yet: look again once it is
            token += 1
            let mine = token, window = parent.window
            withObservationTracking {
                _ = window.count
                _ = window.epoch
                for i in rows.location..<max(rows.location, last) { _ = window[i] }
            } onChange: { [weak self] in
                // Fires before the value changes: look again on the next turn.
                Task { @MainActor in
                    guard let self, self.token == mine else { return }
                    self.dataChanged()
                }
            }
        }

        private func dataChanged() {
            guard let table else { return }
            if table.numberOfRows != parent.window.count {
                table.reloadData()
                applying = true
                if let i = parent.selected, i < table.numberOfRows { table.selectRowIndexes([i], byExtendingSelection: false) }
                applying = false
            } else {
                let rows = table.rows(in: table.visibleRect)
                for row in rows.location..<rows.location + rows.length {
                    for (i, column) in table.tableColumns.enumerated() where !column.isHidden {
                        if let cell = table.view(atColumn: i, row: row, makeIfNecessary: false) as? NSTableCellView {
                            configure(cell, column: column.identifier.rawValue, row: row)
                        }
                    }
                }
            }
            watch(force: true)
        }

        @objc func scrolled() { watch() }

        // MARK: Data source and delegate

        func numberOfRows(in tableView: NSTableView) -> Int { parent.window.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let id = tableColumn?.identifier else { return nil }
            parent.window.prefetch(row)
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? makeCell(id)
            configure(cell, column: id.rawValue, row: row)
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying, let table else { return }
            parent.select(table.selectedRow >= 0 ? table.selectedRow : nil)
        }

        /// The header only reports clicks; the SQL query does the sorting.
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applying, let d = tableView.sortDescriptors.first, let key = d.key, let option = SortOption(rawValue: key) else { return }
            parent.onSort(option, d.ascending == option.descendingFirst)
            DispatchQueue.main.async { [weak self] in self?.sync() } // a scope that can't be re-sorted puts the arrow back
        }

        @objc func doubleClicked() {
            guard let table, table.clickedRow >= 0, let book = parent.window[table.clickedRow] else { return }
            parent.open(book)
        }

        func openSelected() {
            if let table, table.selectedRow >= 0, let book = parent.window[table.selectedRow] { parent.open(book) }
        }

        func deleteSelected() {
            if let table, table.selectedRow >= 0, let book = parent.window[table.selectedRow] { parent.delete(book) }
        }

        func menu(for row: Int) -> NSMenu? {
            guard let book = parent.window[row] else { return nil }
            return NSHostingMenu(rootView: parent.menu(book, row))
        }

        // MARK: Header menu (show or hide columns)

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            for column in table.tableColumns where column.identifier.rawValue != "cover" {
                let item = NSMenuItem(title: column.title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = column
                item.state = column.isHidden ? .off : .on
                menu.addItem(item)
            }
        }

        @objc private func toggleColumn(_ item: NSMenuItem) {
            guard let table, let column = item.representedObject as? NSTableColumn else { return }
            column.isHidden.toggle()
            UserDefaults.standard.set(table.tableColumns.filter(\.isHidden).map(\.identifier.rawValue), forKey: LibraryTable.hiddenKey)
        }

        // MARK: Cells

        private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell: NSTableCellView
            if id.rawValue == "cover" {
                cell = CoverTableCell(book: nil, library: parent.library)
            } else {
                cell = NSTableCellView()
                let text = NSTextField(labelWithString: "")
                text.translatesAutoresizingMaskIntoConstraints = false
                text.font = .systemFont(ofSize: NSFont.systemFontSize)
                text.lineBreakMode = .byTruncatingTail
                text.usesSingleLineMode = true
                cell.addSubview(text)
                cell.textField = text
                NSLayoutConstraint.activate([
                    text.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                    text.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                    text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            }
            cell.identifier = id
            return cell
        }

        private func configure(_ cell: NSTableCellView, column: String, row: Int) {
            let book = parent.window[row]
            if let cover = cell as? CoverTableCell {
                cover.show(book, library: parent.library)
                return
            }
            cell.textField?.stringValue = book.map { Self.text($0, column) } ?? " "
        }

        private static func day(_ t: Double?) -> String {
            t.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .omitted) } ?? ""
        }

        private static func text(_ b: BookSummary, _ column: String) -> String {
            switch column {
            case "title": b.title
            case "author": b.authors
            case "series": b.series.map { s in b.seriesIndex.map { "\(s) #\($0.formatted())" } ?? s } ?? ""
            case "format": b.format.rawValue.uppercased()
            case "progress": b.progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? ""
            case "added": day(b.addedAt)
            case "opened": day(b.lastOpenedAt)
            case "finished": day(b.finishedAt)
            case "published": String((b.publishedDate ?? "").prefix(4))
            default: b.fileSize.formatted(.byteCount(style: .file))
            }
        }
    }
}

/// The grid's `CoverImage` (same corner radius, shadow and typographic placeholder) in one reused hosting view per cell,
/// decoding a 72 px thumbnail instead of the 400 px grid file.
private final class CoverTableCell: NSTableCellView {
    private struct Cover: View {
        let book: BookSummary?
        let library: Library
        var body: some View { CoverImage(book: book, library: library, maxPixel: 72).frame(height: 36) }
    }

    private let host: NSHostingView<Cover>

    init(book: BookSummary?, library: Library) {
        host = NSHostingView(rootView: Cover(book: book, library: library))
        host.sizingOptions = [] // the row height is fixed: no autolayout measuring
        super.init(frame: .zero)
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ book: BookSummary?, library: Library) { host.rootView = Cover(book: book, library: library) }
}
