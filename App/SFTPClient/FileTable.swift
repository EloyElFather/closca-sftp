// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI
import UniformTypeIdentifiers

/// The rows of a pane in an `NSTableView`, so that a hundred thousand of them scroll as well as ten.
///
/// It only draws what the pane gives it and passes on what the person does; the pane decides.
struct FileTable: NSViewRepresentable {
    let pane: PaneModel
    let side: PaneSide
    let context: WindowContext
    let items: [FileItem]
    let selection: Set<FileItem.ID>
    let sort: FileOrder
    let path: FilePath?
    let isStale: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = PaneTableView()
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = true
        table.allowsTypeSelect = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for column in Column.allCases {
            table.addTableColumn(column.makeTableColumn())
        }
        table.autosaveName = "pane.\(side.rawValue)"
        table.autosaveTableColumns = true
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.menu = coordinator.rowMenu
        table.headerView?.menu = coordinator.columnMenu
        table.onReturn = { [weak coordinator] in coordinator?.enterSelection() }
        table.onTab = { [weak coordinator] in coordinator?.switchPane() }
        table.onCancel = { [weak coordinator] in coordinator?.stop() }
        table.onFocus = { [weak coordinator] in coordinator?.tookFocus() }
        table.onShowPane = { [weak coordinator] side in coordinator?.showPane(side) }
        table.onRename = { [weak coordinator] in coordinator?.renameSelected() }
        table.onDelete = { [weak coordinator] in coordinator?.deleteSelected() }
        table.onSlowClick = { [weak coordinator] row in coordinator?.slowClicked(row) }
        table.beginRename = { [weak coordinator] name in coordinator?.beginRename(name) }
        table.cancelRename = { [weak coordinator] in coordinator?.cancelRename() }
        table.setAccessibilityLabel(side == .local ? String(localized: "This Mac") : String(localized: "Server"))
        // Rows go out as copies: the Finder never moves a file of this Mac taken from here. Those of this
        // Mac may also go to the Trash of the Dock, which takes only a drag that can be deleted.
        table.setDraggingSourceOperationMask(side == .local ? [.copy, .delete] : .copy, forLocal: false)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.registerForDraggedTypes(side == .local ? [RemoteRows.pasteboardType] : [.fileURL])
        table.draggingDestinationFeedbackStyle = .regular
        coordinator.table = table
        self.context.register(table, for: side)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        // The widths saved in a wider window are given back before the table has its own: each time the pane changes
        // width, the name gives up room first.
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            coordinator, selector: #selector(Coordinator.paneResized(_:)), name: NSView.frameDidChangeNotification,
            object: scroll.contentView
        )
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(from: self)
        scroll.alphaValue = isStale ? 0.5 : 1
    }

    /// The columns a table can show, named as `FileOrder` names them.
    @MainActor
    enum Column: String, CaseIterable {
        case name, size, modified, permissions

        var identifier: NSUserInterfaceItemIdentifier {
            NSUserInterfaceItemIdentifier(rawValue)
        }

        var title: String {
            switch self {
            case .name: String(localized: "Name")
            case .size: String(localized: "Size")
            case .modified: String(localized: "Date Modified")
            case .permissions: String(localized: "Permissions")
            }
        }

        func makeTableColumn() -> NSTableColumn {
            let column = NSTableColumn(identifier: identifier)
            column.title = title
            column.sortDescriptorPrototype = NSSortDescriptor(key: rawValue, ascending: true)
            switch self {
            case .name:
                column.width = 200
                column.minWidth = 120
                column.resizingMask = [.autoresizingMask, .userResizingMask]
            case .size:
                column.width = 70
                column.minWidth = 50
                column.headerCell.alignment = .right
            case .modified:
                column.width = 130
                column.minWidth = 80
            case .permissions:
                column.width = 90
                column.minWidth = 80
            }
            return column
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate,
        NSFilePromiseProviderDelegate {
        private var parent: FileTable
        private var items: [FileItem] = []
        private var menuNames: Set<FileItem.ID> = []
        private var shownSelection: Set<FileItem.ID> = []
        private var shownPath: FilePath?
        // The row whose name is being typed over, the field it is typed in, and the place it is in.
        private var renaming: (name: FileItem.ID, field: NSTextField, place: PaneOperations.Place)?
        // Where the rows of an open menu are: what it does acts only there.
        private var menuPlace: PaneOperations.Place?
        // Where the other pane was when the menu opened: a copy from the menu goes there and nowhere else.
        private var menuDestination: PaneOperations.Place?
        // The rows of this Mac being dragged, and where they were: dropped on the Trash, they go there from that place only.
        private var localDrag: (names: Set<FileItem.ID>, place: PaneOperations.Place)?
        // Set while the table is changed from the pane, so that what the table reports back is not taken for the person.
        private var isUpdating = false
        weak var table: PaneTableView?
        let rowMenu = NSMenu()
        let columnMenu = NSMenu()

        init(_ parent: FileTable) {
            self.parent = parent
            super.init()
            rowMenu.delegate = self
            columnMenu.delegate = self
        }

        // MARK: From the pane to the table

        func update(from parent: FileTable) {
            self.parent = parent
            guard let table else {
                return
            }
            isUpdating = true
            defer { isUpdating = false }
            let changes = RowChanges(from: items, to: parent.items)
            if changes != .none {
                // Rows that move under a name being typed would take the text to another row: the rename ends unsaved.
                cancelRename()
            }
            items = parent.items
            switch changes {
            case .none:
                break
            case .all:
                table.reloadData()
            case .rows(let removed, let inserted, let changed):
                table.beginUpdates()
                table.removeRows(at: removed, withAnimation: [])
                table.insertRows(at: inserted, withAnimation: [])
                table.endUpdates()
                if !changed.isEmpty {
                    table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
                }
            }
            if changes != .none || parent.selection != shownSelection {
                let isNewSelection = parent.selection != shownSelection
                showSelection(parent.selection, in: table)
                // A selection the pane made, such as a row just renamed or made, is brought into sight.
                if isNewSelection, let first = table.selectedRowIndexes.first {
                    table.scrollRowToVisible(first)
                }
            }
            if parent.path != shownPath {
                shownPath = parent.path
                if let first = table.selectedRowIndexes.first {
                    table.scrollRowToVisible(first)
                } else if !items.isEmpty {
                    table.scrollRowToVisible(0)
                }
            }
            let descriptor = NSSortDescriptor(key: parent.sort.column.rawValue, ascending: parent.sort.ascending)
            if table.sortDescriptors.first.map({ $0.key != descriptor.key || $0.ascending != descriptor.ascending }) ?? true {
                table.sortDescriptors = [descriptor]
            }
        }

        private func showSelection(_ selection: Set<FileItem.ID>, in table: NSTableView) {
            shownSelection = selection
            let rows = selection.isEmpty ? IndexSet() : IndexSet(items.indices.filter { selection.contains(items[$0].id) })
            if rows != table.selectedRowIndexes {
                table.selectRowIndexes(rows, byExtendingSelection: false)
            }
        }

        // MARK: Data source and delegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            items.count
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue), items.indices.contains(row) else {
                return nil
            }
            let item = items[row]
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView
                ?? Self.makeCell(for: column)
            switch column {
            case .name:
                cell.textField?.stringValue = item.displayName
                cell.imageView?.image = Formatting.icon(for: item)
                cell.toolTip = Texts.warning(for: item)
            case .size:
                cell.textField?.stringValue = Formatting.size(of: item)
            case .modified:
                cell.textField?.stringValue = Formatting.modified(of: item)
            case .permissions:
                cell.textField?.stringValue = Formatting.permissions(of: item)
            }
            // Hidden rows are only shown when asked for, and dimmed, as the Finder does.
            cell.alphaValue = item.isHidden ? 0.5 : 1
            return cell
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            guard tableColumn?.identifier == Column.name.identifier, items.indices.contains(row) else {
                return nil
            }
            return items[row].displayName
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let table else {
                return
            }
            let selection = Set(table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0].id : nil })
            shownSelection = selection
            parent.pane.selection = selection
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !isUpdating,
                  let descriptor = tableView.sortDescriptors.first,
                  let key = descriptor.key,
                  let column = FileOrder.Column(rawValue: key)
            else {
                return
            }
            parent.pane.sort = FileOrder(column: column, ascending: descriptor.ascending)
        }

        private static func makeCell(for column: Column) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = column.identifier
            let text = NSTextField(labelWithString: "")
            text.translatesAutoresizingMaskIntoConstraints = false
            // Names from a server can hold right-to-left letters, which must not turn the line around.
            text.baseWritingDirection = .leftToRight
            text.lineBreakMode = column == .name ? .byTruncatingMiddle : .byTruncatingTail
            text.alignment = column == .size ? .right : .left
            switch column {
            case .permissions:
                text.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            case .size, .modified:
                text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            case .name:
                break
            }
            cell.addSubview(text)
            cell.textField = text
            var constraints = [
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            ]
            if column == .name {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                image.imageScaling = .scaleProportionallyUpOrDown
                cell.addSubview(image)
                cell.imageView = image
                constraints += [
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 16),
                    image.heightAnchor.constraint(equalToConstant: 16),
                    text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5),
                ]
            } else {
                constraints.append(text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2))
            }
            NSLayoutConstraint.activate(constraints)
            return cell
        }

        // MARK: Dragging and dropping

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard items.indices.contains(row), let place = parent.context.operations(parent.side).place else {
                return nil
            }
            let item = items[row]
            switch parent.side {
            case .local:
                // A file of this Mac goes as its URL: the Finder copies it, and the remote pane uploads it.
                return Self.url(of: place.directory.appending(item.name), isDirectory: item.opensAsDirectory) as NSURL
            case .remote:
                // A file of the server is a promise: it is downloaded where it is dropped, once it is.
                let type = item.opensAsDirectory ? UTType.folder : UTType.data
                let provider = RemoteRows(fileType: type.identifier, delegate: self)
                provider.userInfo = PromisedRow(name: item.name, place: place)
                provider.token = parent.context.dragToken
                return provider
            }
        }

        func tableView(
            _ tableView: NSTableView,
            draggingSession session: NSDraggingSession,
            willBeginAt screenPoint: NSPoint,
            forRowIndexes rowIndexes: IndexSet
        ) {
            // A row pressed to be dragged is not one clicked to be renamed.
            (tableView as? PaneTableView)?.cancelSlowClick()
            let names = Set(rowIndexes.compactMap { items.indices.contains($0) ? items[$0].name : nil })
            let place = parent.context.operations(parent.side).place
            switch parent.side {
            case .local:
                localDrag = place.map { (names, $0) }
            case .remote:
                parent.context.remoteDrag = place.map { (names, $0) }
            }
        }

        func tableView(
            _ tableView: NSTableView,
            draggingSession session: NSDraggingSession,
            endedAt screenPoint: NSPoint,
            operation: NSDragOperation
        ) {
            let drag = localDrag
            localDrag = nil
            if parent.side == .remote {
                // The pane of this Mac took what it needed when the rows were dropped on it.
                parent.context.remoteDrag = nil
            }
            // Dropped on the Trash: moving there is for the app the rows come from, as the Finder does with its own.
            // They go as Command-Delete sends them, to where they were dragged from; what is already gone counts as moved.
            // Only the Trash answers with moving to it alone: a place that answers with everything it was offered copied.
            guard operation == .delete, let drag else {
                return
            }
            parent.context.delete(drag.names, side: .local, place: drag.place)
        }

        func tableView(
            _ tableView: NSTableView,
            validateDrop info: any NSDraggingInfo,
            proposedRow row: Int,
            proposedDropOperation operation: NSTableView.DropOperation
        ) -> NSDragOperation {
            guard accepts(info) else {
                return []
            }
            // On a folder row it goes inside; anywhere else, into the folder the pane shows.
            if operation != .on || !items.indices.contains(row) || !items[row].opensAsDirectory {
                tableView.setDropRow(-1, dropOperation: .on)
            }
            return .copy
        }

        func tableView(
            _ tableView: NSTableView,
            acceptDrop info: any NSDraggingInfo,
            row: Int,
            dropOperation: NSTableView.DropOperation
        ) -> Bool {
            guard accepts(info) else {
                return false
            }
            let folder = items.indices.contains(row) && items[row].opensAsDirectory ? items[row].name : nil
            switch parent.side {
            case .local:
                parent.context.downloadDragged(into: folder)
            case .remote:
                let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
                parent.context.upload(urls, into: folder)
            }
            return true
        }

        // The local pane takes rows dragged from the server of this same window; the remote pane takes files of this Mac.
        private func accepts(_ info: any NSDraggingInfo) -> Bool {
            let context = parent.context
            guard context.canCopy(from: parent.side.other) else {
                return false
            }
            switch parent.side {
            case .local:
                return info.draggingPasteboard.string(forType: RemoteRows.pasteboardType) == context.dragToken
                    && context.remoteDrag != nil
            case .remote:
                return info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            }
        }

        nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
            guard let row = filePromiseProvider.userInfo as? PromisedRow else {
                return "file"
            }
            // Only where it is dropped counts: the name the copy gives is that of the row, as bytes.
            return String(decoding: row.name.bytes, as: UTF8.self)
        }

        nonisolated func filePromiseProvider(
            _ filePromiseProvider: NSFilePromiseProvider,
            writePromiseTo url: URL,
            completionHandler: @escaping ((any Error)?) -> Void
        ) {
            guard let row = filePromiseProvider.userInfo as? PromisedRow else {
                completionHandler(CocoaError(.fileWriteUnknown))
                return
            }
            let folder = url.deletingLastPathComponent()
            // The queue asked for is the main one: this runs on the main thread.
            MainActor.assumeIsolated {
                parent.context.downloadPromised(row.name, from: row.place, toFolder: folder)
            }
            // The copy goes on in the queue of the window, which says how it goes and asks what it needs to.
            completionHandler(nil)
        }

        nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
            .main
        }

        /// The URL of a path of this Mac.
        static func url(of path: FilePath, isDirectory: Bool) -> URL {
            URL(fileURLWithFileSystemRepresentation: path.bytes.map { CChar(bitPattern: $0) } + [0], isDirectory: isDirectory, relativeTo: nil)
        }

        // MARK: What the person does

        @objc func doubleClicked(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard items.indices.contains(row) else {
                return
            }
            parent.context.open([items[row].id], side: parent.side)
        }

        /// Opens the selected rows, as Return and Command-Down Arrow do: one row is entered or opened; of several, the files.
        func enterSelection() {
            parent.context.open(parent.pane.selection, side: parent.side)
        }

        func switchPane() {
            parent.context.focusTable(parent.side.other)
        }

        func showPane(_ side: PaneSide) {
            parent.context.focusTable(side)
        }

        func stop() {
            parent.context.stop(side: parent.side)
        }

        func tookFocus() {
            parent.context.active = parent.side
        }

        func renameSelected() {
            guard parent.pane.selection.count == 1, let name = parent.pane.selection.first else {
                return
            }
            parent.context.rename(name, side: parent.side)
        }

        func deleteSelected() {
            parent.context.delete(parent.pane.selection, side: parent.side)
        }

        func slowClicked(_ row: Int) {
            guard let table, items.indices.contains(row), table.selectedRowIndexes == IndexSet(integer: row) else {
                return
            }
            parent.context.rename(items[row].id, side: parent.side)
        }

        // MARK: Renaming in the row

        /// Turns the name of a row into a field to type over, with the part before the extension selected in a file.
        func beginRename(_ name: FileItem.ID) {
            cancelRename()
            guard let table, let place = parent.context.operations(parent.side).place,
                  let row = items.firstIndex(where: { $0.id == name }),
                  let column = table.tableColumns.firstIndex(where: { $0.identifier == Column.name.identifier })
            else {
                return
            }
            if table.selectedRowIndexes != IndexSet(integer: row) {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            table.scrollRowToVisible(row)
            guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView,
                  let field = cell.textField
            else {
                return
            }
            let item = items[row]
            field.stringValue = item.displayName
            field.isEditable = true
            field.isSelectable = true
            field.drawsBackground = true
            field.backgroundColor = .textBackgroundColor
            field.lineBreakMode = .byClipping
            field.cell?.isScrollable = true
            field.delegate = self
            renaming = (name, field, place)
            guard table.window?.makeFirstResponder(field) == true else {
                finishRename()
                return
            }
            field.currentEditor()?.selectedRange = NSRange(location: 0, length: Self.baseNameLength(of: item))
        }

        /// Ends a rename being typed without renaming.
        func cancelRename() {
            finishRename()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let session = renaming, notification.object as? NSTextField === session.field else {
                return
            }
            let movement = notification.userInfo?["NSTextMovement"] as? Int
            let text = session.field.stringValue
            finishRename()
            // Only Return renames. Every other end of the edit (Escape, Tab, a click elsewhere, the window
            // going to the back) comes the same way, and saving then would rename to what was half typed.
            if movement == NSTextMovement.return.rawValue {
                parent.context.commitRename(session.name, to: text, side: parent.side, place: session.place)
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else {
                return false
            }
            cancelRename()
            return true
        }

        // Turns the field back into a label showing the name of its row, and gives the focus back to the table.
        private func finishRename() {
            guard let session = renaming, let table else {
                renaming = nil
                return
            }
            // First, so that the end of the edit that aborting sends is not taken for a rename.
            renaming = nil
            let field = session.field
            if field.currentEditor() != nil {
                field.abortEditing()
            }
            field.delegate = nil
            field.isEditable = false
            field.isSelectable = false
            field.drawsBackground = false
            field.cell?.isScrollable = false
            field.lineBreakMode = .byTruncatingMiddle
            if let row = items.firstIndex(where: { $0.id == session.name }) {
                field.stringValue = items[row].displayName
            }
            let responder = table.window?.firstResponder
            if responder == nil || responder === table.window || responder === field {
                table.window?.makeFirstResponder(table)
            }
        }

        // The length of the shown name before its extension, or of the whole name for a folder or a name without one.
        private static func baseNameLength(of item: FileItem) -> Int {
            let whole = (item.displayName as NSString).length
            guard !item.opensAsDirectory, let fileExtension = item.fileExtension else {
                return whole
            }
            let suffix = "." + fileExtension
            guard item.displayName.hasSuffix(suffix), item.displayName != suffix else {
                return whole
            }
            return whole - (suffix as NSString).length
        }

        // MARK: Menus

        func menuNeedsUpdate(_ menu: NSMenu) {
            if menu === columnMenu {
                fillColumnMenu(menu)
            } else {
                fillRowMenu(menu)
            }
        }

        private func fillColumnMenu(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else {
                return
            }
            for column in Column.allCases where column != .name {
                let item = NSMenuItem(title: column.title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = column.rawValue
                item.state = table.tableColumn(withIdentifier: column.identifier)?.isHidden == false ? .on : .off
                menu.addItem(item)
            }
        }

        @objc private func toggleColumn(_ sender: NSMenuItem) {
            guard let key = sender.representedObject as? String,
                  let column = table?.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(key))
            else {
                return
            }
            column.isHidden.toggle()
            fitColumns()
        }

        @objc func paneResized(_ notification: Notification) {
            // Once the table has resized its columns as its style says.
            DispatchQueue.main.async { [weak self] in
                self?.fitColumns()
            }
        }

        /// Narrows the name, down to its least width, until every column shows in the width of the pane, as the Finder does.
        ///
        /// A table resizes its first column only when its own width changes, and it is never narrower than its columns: with
        /// widths saved in a wider window, it opens wider than its pane and stays so, with Permissions out of sight.
        func fitColumns() {
            guard let table, let clip = table.enclosingScrollView?.contentView, clip.bounds.width > 0,
                  let name = table.tableColumn(withIdentifier: Column.name.identifier)
            else {
                return
            }
            let right = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }.map { table.rect(ofColumn: $0).maxX }.max()
            guard let right, right - clip.bounds.width > 0.5, name.width > name.minWidth else {
                return
            }
            name.width = max(name.minWidth, name.width - (right - clip.bounds.width))
        }

        // The rows a menu acts on: the one clicked and, if it is selected, every selected one.
        private var clickedRows: IndexSet {
            guard let table else {
                return []
            }
            let clicked = table.clickedRow
            guard items.indices.contains(clicked) else {
                return []
            }
            return table.selectedRowIndexes.contains(clicked) ? table.selectedRowIndexes : [clicked]
        }

        private func fillRowMenu(_ menu: NSMenu) {
            menu.removeAllItems()
            let rows = clickedRows
            // Kept by name: the rows can move under an open menu, and a row number would then be another file.
            menuNames = Set(rows.map { items[$0].id })
            menuPlace = parent.context.operations(parent.side).place
            menuDestination = parent.context.operations(parent.side.other).place
            let side = parent.side
            let canOperate = parent.context.canOperate(side)
            if !rows.isEmpty {
                add(String(localized: "Open"), #selector(openClicked), to: menu, enabled: parent.context.canOpen(menuNames, side: side))
                if side == .remote {
                    let item = menu.addItem(withTitle: String(localized: "Open With"), action: nil, keyEquivalent: "")
                    if let apps = parent.context.serverApps(for: menuNames) {
                        item.submenu = serverOpenWithMenu(apps)
                    }
                } else if let apps = parent.context.openWithApplications(for: menuNames, side: side) {
                    let item = menu.addItem(withTitle: String(localized: "Open With"), action: nil, keyEquivalent: "")
                    item.submenu = openWithMenu(apps)
                }
                menu.addItem(.separator())
                let destination = Formatting.isolated(parent.context.destinationName(from: side) ?? "")
                add(side == .local ? String(localized: "Upload to “\(destination)”") : String(localized: "Download to “\(destination)”"),
                    #selector(copyClicked), to: menu, enabled: parent.context.canCopy(from: side))
                menu.addItem(.separator())
                add(String(localized: "Rename"), #selector(renameClicked), to: menu, enabled: rows.count == 1 && canOperate)
                add(String(localized: "Get Info"), #selector(infoClicked), to: menu, enabled: parent.pane.isAttached)
                add(side == .local ? String(localized: "Move to Trash") : String(localized: "Delete…"),
                    #selector(deleteClicked), to: menu, enabled: canOperate)
                menu.addItem(.separator())
                add(String(localized: "Copy Path"), #selector(copyPaths), to: menu)
                add(String(localized: "Copy Name"), #selector(copyNames), to: menu)
                menu.addItem(.separator())
            }
            if parent.pane.isAttached, parent.path != nil {
                add(String(localized: "New Folder…"), #selector(newFolderClicked), to: menu, enabled: canOperate)
                add(String(localized: "New File…"), #selector(newFileClicked), to: menu, enabled: canOperate)
                add(String(localized: "Refresh"), #selector(refresh), to: menu)
                if side == .local {
                    add(String(localized: "Show in Finder"), #selector(showInFinder), to: menu)
                }
            }
        }

        // Adds an entry that acts on this coordinator; one that does not apply has no action, which shows it dimmed.
        private func add(_ title: String, _ action: Selector, to menu: NSMenu, enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: enabled ? action : nil, keyEquivalent: "")
            item.target = self
        }

        // The apps a file opens with: the one macOS prefers, marked, then the others by name, and «Other…».
        private func openWithMenu(_ apps: (preferred: URL?, others: [URL])) -> NSMenu {
            let menu = NSMenu()
            if let preferred = apps.preferred {
                addApp(preferred, title: String(localized: "\(EditorChoice.name(of: preferred)) (default)"), to: menu)
                menu.addItem(.separator())
            }
            for app in apps.others {
                addApp(app, title: EditorChoice.name(of: app), to: menu)
            }
            if !apps.others.isEmpty {
                menu.addItem(.separator())
            }
            add(String(localized: "Other…"), #selector(openWithOtherClicked), to: menu)
            return menu
        }

        // What a file of the server opens with: the known editors, or the viewer of the system for a file of its table;
        // «Other…», which refuses an app that could not be the editor; and a way to the settings, where it is chosen.
        private func serverOpenWithMenu(_ apps: WindowContext.ServerApps) -> NSMenu {
            let menu = NSMenu()
            switch apps {
            case .editors(let editors):
                for app in editors {
                    addApp(app, title: EditorChoice.label(of: app), to: menu)
                }
                if !editors.isEmpty {
                    menu.addItem(.separator())
                }
            case .viewer(let viewer):
                addApp(viewer, title: EditorChoice.name(of: viewer), to: menu)
                menu.addItem(.separator())
            }
            add(String(localized: "Other…"), #selector(openWithOtherClicked), to: menu)
            menu.addItem(.separator())
            add(String(localized: "Change Editor…"), #selector(changeEditorClicked), to: menu)
            return menu
        }

        @objc private func changeEditorClicked() {
            parent.context.showSettings()
        }

        private func addApp(_ app: URL, title: String, to menu: NSMenu) {
            let item = menu.addItem(withTitle: title, action: #selector(openWithClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = app
        }

        @objc private func copyClicked() {
            guard let menuPlace, let menuDestination else {
                return
            }
            parent.context.copy(menuNames, from: parent.side, places: (menuPlace, menuDestination))
        }

        @objc private func renameClicked() {
            guard menuNames.count == 1, let name = menuNames.first else {
                return
            }
            parent.context.rename(name, side: parent.side, place: menuPlace)
        }

        @objc private func infoClicked() {
            parent.context.showInfo(menuNames, side: parent.side, place: menuPlace)
        }

        @objc private func deleteClicked() {
            parent.context.delete(menuNames, side: parent.side, place: menuPlace)
        }

        @objc private func newFolderClicked() {
            parent.context.makeItem(.folder, side: parent.side)
        }

        @objc private func newFileClicked() {
            parent.context.makeItem(.file, side: parent.side)
        }

        @objc private func openClicked() {
            parent.context.open(menuNames, side: parent.side, place: menuPlace)
        }

        @objc private func openWithClicked(_ sender: NSMenuItem) {
            guard let app = sender.representedObject as? URL else {
                return
            }
            parent.context.open(menuNames, side: parent.side, with: app, place: menuPlace)
        }

        @objc private func openWithOtherClicked() {
            parent.context.openWithOther(menuNames, side: parent.side, place: menuPlace)
        }

        @objc private func copyPaths() {
            copy(parent.pane.copyText(of: menuNames, asPath: true))
        }

        @objc private func copyNames() {
            copy(parent.pane.copyText(of: menuNames, asPath: false))
        }

        private func copy(_ text: String) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        @objc private func refresh() {
            let pane = parent.pane
            Task { await pane.refresh() }
        }

        @objc private func showInFinder() {
            let names = menuNames
            let paths = names.isEmpty ? parent.path.map { [$0] } ?? [] : parent.pane.paths(of: names)
            let urls = paths.map { path in
                URL(fileURLWithFileSystemRepresentation: path.bytes.map { CChar(bitPattern: $0) } + [0], isDirectory: false, relativeTo: nil)
            }
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }
}

/// A table that tells its pane about Return (and Command-Down Arrow, which does the same), Tab, Escape, Command and
/// an arrow, F2, Command-Delete, a slow click on a selected name, and the focus.
final class PaneTableView: NSTableView {
    var onReturn: (() -> Void)?
    var onTab: (() -> Void)?
    var onCancel: (() -> Void)?
    var onFocus: (() -> Void)?
    var onShowPane: ((PaneSide) -> Void)?
    var onRename: (() -> Void)?
    var onDelete: (() -> Void)?
    /// Is told the row of a second, slow click on the name of the one selected row, as the Finder renames.
    var onSlowClick: ((Int) -> Void)?
    /// Starts typing over the name of a row.
    var beginRename: ((FileItem.ID) -> Void)?
    /// Ends a rename being typed, without renaming.
    var cancelRename: (() -> Void)?

    private var slowClickRow = -1
    private var resignObserver: NSObjectProtocol?

    // Command and an arrow, and Command-Delete, are answered here and not in a menu: a menu would take
    // them from the text fields too, where they move to the start or the end of the line, or delete to it.
    override func keyDown(with event: NSEvent) {
        cancelSlowClick()
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let plain = modifiers.subtracting(.shift).isEmpty
        switch (event.keyCode, plain, modifiers == .command) {
        case (36, true, _), (76, true, _), (125, _, true):
            onReturn?()
        case (48, true, _):
            onTab?()
        case (53, true, _):
            onCancel?()
        case (123, _, true):
            onShowPane?(.local)
        case (124, _, true):
            onShowPane?(.remote)
        case (120, _, _) where modifiers.isEmpty:
            onRename?()
        case (51, _, true):
            // A key held down repeats: only the press itself deletes, or holding it would go on down the rows.
            if !event.isARepeat {
                onDelete?()
            }
        default:
            super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        cancelSlowClick()
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        let column = column(at: point)
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        // A click that only brings the window or the pane forward is not the second of a slow click.
        let hadFocus = window?.isKeyWindow == true && window?.firstResponder === self
        let onSelectedName = plain && hadFocus && event.clickCount == 1 && row >= 0
            && selectedRowIndexes == IndexSet(integer: row)
            && tableColumns.indices.contains(column) && tableColumns[column].identifier.rawValue == "name"
        super.mouseDown(with: event)
        // A click on a name already selected renames, unless a second click makes it a double click first;
        // one that became a drag never does, nor a press that has not ended.
        let released = NSApp.currentEvent?.type == .leftMouseUp
        if onSelectedName, released, selectedRowIndexes == IndexSet(integer: row) {
            slowClickRow = row
            perform(#selector(slowClickTimedOut), with: nil, afterDelay: NSEvent.doubleClickInterval)
        }
    }

    @objc private func slowClickTimedOut() {
        onSlowClick?(slowClickRow)
    }

    /// Forgets the click that would rename the row in a moment.
    func cancelSlowClick() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(slowClickTimedOut), object: nil)
    }

    // A window going to the back ends a rename being typed, unsaved: a sheet that appears does it too.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
        resignObserver = nil
        guard let window else {
            return
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancelSlowClick()
                self?.cancelRename?()
            }
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            onFocus?()
        }
        return became
    }
}


/// A row of the server dragged out of its pane: a promise of its file for the Finder, and for the local pane of the same
/// window a mark that says which window it comes from.
final class RemoteRows: NSFilePromiseProvider {
    static let pasteboardType = NSPasteboard.PasteboardType("io.github.eloyelfather.sftpclient.remote-rows")

    /// The mark of the window the row comes from.
    var token = ""

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [Self.pasteboardType]
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        type == Self.pasteboardType ? [] : super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == Self.pasteboardType ? token : super.pasteboardPropertyList(forType: type)
    }
}

/// What a promise of a file of the server keeps: its name, and where it was chosen.
struct PromisedRow: Sendable {
    let name: FileItem.ID
    let place: PaneOperations.Place
}
