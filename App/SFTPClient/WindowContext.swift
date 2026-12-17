// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The side of a window a pane is on.
enum PaneSide: String {
    case local, remote

    var other: PaneSide {
        self == .local ? .remote : .local
    }
}

/// What a window knows beyond its model: which pane has the focus, and what the menus can ask it to do.
///
/// It holds no logic of its own: each action is a call to the model.
@MainActor
@Observable
final class WindowContext {
    let model: WindowModel

    /// Whether the askpass helper is inside the app; without it nothing can connect.
    let hasHelper: Bool

    /// Opens files of this Mac with their apps.
    let opener: any AppOpening

    /// The text editor scripts and files of the server open with.
    let editors: EditorChoice

    /// Why files of the server cannot be opened in this app, if they cannot.
    let editingProblem: String?

    /// What the status bar says about a file that could not be opened, for a few seconds.
    var openNotice: String?

    /// The row of the files of the server open for editing that is selected, if any.
    var selectedOpenFile: OpenFiles.Row.ID?

    /// Whether the list of the files of the server open for editing has the keys.
    var openFilesFocused = false

    // Whether the open files were shown once: the area under the panes opens by itself the first time one is.
    @ObservationIgnored private var hasShownOpenFiles = false
    // Set while the question before discarding the copies of a server shows.
    @ObservationIgnored private var asksToDiscard = false
    // The alert of the question of the open files on screen, and the question it asks.
    @ObservationIgnored private var questionAlert: (alert: OpenFileAlert, question: OpenFiles.Question)?
    // The alert of what the window shows, on screen or waiting behind another sheet.
    @ObservationIgnored private var windowAlert: WindowAlert?
    // Whether the window was known once: an alert never shows on its own after the window closed.
    @ObservationIgnored private var hadWindow = false
    // What waits for the window to have no other sheet on it before it shows its alert.
    @ObservationIgnored private var waitingForWindow: Set<String> = []
    // The folder of the last operation of each pane that can end with a report: its failures are named inside it.
    @ObservationIgnored private var reportFolders: [PaneSide: FilePath] = [:]

    @ObservationIgnored private var openNotices = 0
    // Set while the question before opening many files shows.
    @ObservationIgnored private var asksToOpen = false
    // Set once the person cancels the choice of an editor: the files of the server still being opened then do not ask
    // again, until the person opens files of the server again.
    @ObservationIgnored private var declinedEditor = false

    /// The pane the menus act on: the one that had the focus last.
    var active: PaneSide = .local

    /// What shows under the panes, if anything: the copies or the log.
    var bottomPanel: BottomPanel?

    /// Whether the log shows under the panes.
    var showsLog: Bool {
        get { bottomPanel == .log }
        set { bottomPanel = newValue ? .log : (bottomPanel == .log ? nil : bottomPanel) }
    }

    /// Whether the copies show under the panes.
    var showsTransfers: Bool {
        get { bottomPanel == .transfers }
        set { bottomPanel = newValue ? .transfers : (bottomPanel == .transfers ? nil : bottomPanel) }
    }

    // Whether the copies were shown once: they open by themselves only the first time something is copied.
    @ObservationIgnored private var hasShownTransfers = false

    /// The item of the queue whose failures the window shows in a sheet, if any.
    var shownTransferReport: TransferQueue.ID?

    /// Marks what a drag of rows of the server carries, so that a drop knows it comes from this window.
    let dragToken = UUID().uuidString

    /// The rows of the server being dragged, and where they were chosen.
    @ObservationIgnored var remoteDrag: (names: Set<FileItem.ID>, place: PaneOperations.Place)?

    // Downloads the Finder asked for, by the folder it gave, waiting a moment to go as one item each.
    @ObservationIgnored private var promised: [(folder: FilePath, place: PaneOperations.Place, names: Set<FileItem.ID>)] = []

    /// The failure the window tells about in a sheet, if any.
    var shownFailure: FailureNotice?

    @ObservationIgnored private var failures = 0
    // Set while the question before disconnecting shows.
    @ObservationIgnored private var asksToDisconnect = false

    /// The sheet of an operation the window shows, if any.
    var shownOperation: OperationSheetRequest?

    @ObservationIgnored private var operationSheets = 0

    /// Whether the list of servers floats over the window, as Command-K shows it while the window has a connection.
    var showsFloatingServers = false

    /// The sheet of a site the window shows, if any.
    var shownSiteSheet: SiteSheetRequest?

    @ObservationIgnored private var siteSheets = 0

    /// The row of a saved site the window asks about deleting, if any.
    var siteToDelete: ServerEntry?

    /// The saved secrets the person is asked about before they are forgotten, until they answer.
    var forgetToConfirm: ForgetRequest?

    /// Opens windows and tabs; the window gives it once it is on screen.
    @ObservationIgnored var openWindow: OpenWindowAction?

    /// Opens the settings of the app; the window gives it once it is on screen.
    @ObservationIgnored var openSettings: OpenSettingsAction?

    /// Grows each time something asks for the focus in the field of the list of servers.
    private(set) var serverFieldRequests = 0

    /// Grows each time something asks for the focus in the path field of the active pane.
    private(set) var pathFieldRequests = 0

    @ObservationIgnored private var tables: [PaneSide: WeakTable] = [:]
    @ObservationIgnored private var keyMonitor: Any?

    init(
        model: WindowModel, hasHelper: Bool, editors: EditorChoice, editingProblem: String? = nil,
        opener: any AppOpening = WorkspaceOpener()
    ) {
        self.model = model
        self.hasHelper = hasHelper
        self.editors = editors
        self.editingProblem = editingProblem
        self.opener = opener
    }

    func pane(_ side: PaneSide) -> PaneModel {
        side == .local ? model.local : model.remote
    }

    var activePane: PaneModel {
        pane(active)
    }

    /// The window the panes are in, once they are in one.
    var window: NSWindow? {
        tables.values.lazy.compactMap { $0.table?.window }.first
    }

    /// Whether the menus act on this window: not while an alert or a sheet is on it, or waits to be.
    var acceptsMenus: Bool {
        !CoveredWindows.shared.covers(window) && shownSheet == nil
    }

    /// Whether the menus that act on the row chosen in the list of servers act on this window: as the others, and also
    /// while that list floats over it.
    var acceptsListMenus: Bool {
        guard !CoveredWindows.shared.covers(window) else {
            return false
        }
        switch shownSheet {
        case nil, .servers?:
            return true
        default:
            return false
        }
    }

    // MARK: Focus

    /// Remembers the table of a pane, so that Tab and the menus can give it the focus.
    func register(_ table: NSTableView, for side: PaneSide) {
        tables[side] = WeakTable(table: table)
    }

    /// Gives the focus to the table of a pane, or to the field of the list of servers when the pane of the server shows the list.
    func focusTable(_ side: PaneSide) {
        guard let table = tables[side]?.table, table.window != nil else {
            if side == .remote, showsServerList {
                focusServerField()
            }
            return
        }
        table.window?.makeFirstResponder(table)
    }

    // MARK: Keys and clicks

    /// Starts answering the keys that a menu cannot match on every keyboard.
    func watchKeys() {
        guard keyMonitor == nil else {
            return
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return handled ? nil : event
        }
    }

    /// Stops answering keys; called when the window goes.
    func stopWatchingKeys() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    // Show Hidden Files goes by the key and not by the character it types: on a Spanish
    // keyboard Shift and the full stop give a colon, so a menu waiting for "." never sees it.
    private func handle(_ event: NSEvent) -> Bool {
        guard let window = event.window, tables.values.contains(where: { $0.table?.window === window }), acceptsMenus else {
            return false
        }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == [.command, .shift] else {
            return false
        }
        if event.keyCode == 47 {
            toggleHidden()
            return true
        }
        // Shift-Command-C copies to the other pane, as F5 does in the menu: one key for each, as a menu entry has.
        if event.charactersIgnoringModifiers?.lowercased() == "c" {
            copySelection()
            return true
        }
        return false
    }

    // MARK: Fields

    func focusServerField() {
        serverFieldRequests += 1
    }

    func focusPathField() {
        pathFieldRequests += 1
    }

    // MARK: What the menus ask

    /// Tells whether entering a row may open a folder: it is one, or a link that may lead to one.
    static func mayOpen(_ item: FileItem) -> Bool {
        item.opensAsDirectory || (item.kind == .link && item.linkTarget == .unresolved)
    }

    var canGoUp: Bool {
        let pane = activePane
        return pane.isAttached && pane.path.map { !$0.isRoot } == true
    }

    var isConnecting: Bool {
        switch model.connection.state {
        case .resolving, .connecting, .asking:
            true
        default:
            false
        }
    }

    /// Whether Stop has something to stop: a connection being made, or a listing or an operation of the active pane.
    var canStop: Bool {
        isConnecting || activePane.activity != .idle || activeOperations.isBusy
    }

    var canDisconnect: Bool {
        model.connection.state != .disconnected
    }

    /// Whether the last connection can be made again: only once it was lost or failed.
    var canReconnect: Bool {
        switch model.connection.state {
        case .lost, .failed:
            model.connection.canReconnect
        default:
            false
        }
    }

    func goUp() {
        let pane = activePane
        Task { await pane.goUp() }
    }

    func back() {
        let pane = activePane
        Task { await pane.back() }
    }

    func forward() {
        let pane = activePane
        Task { await pane.forward() }
    }

    func refresh() {
        let pane = activePane
        Task { await pane.refresh() }
    }

    /// Cancels a connection being made; otherwise stops the listing of the active pane.
    func stop() {
        stop(side: isConnecting ? .remote : active)
    }

    /// Stops a pane, its listing and its operation: for the remote one, a connection being made is cancelled.
    func stop(side: PaneSide) {
        if side == .remote, isConnecting {
            disconnect()
        } else {
            operations(side).stop()
            pane(side).stop()
        }
    }

    func toggleHidden() {
        activePane.showsHidden.toggle()
    }

    func toggleLog() {
        showsLog.toggle()
    }

    func toggleTransfers() {
        showsTransfers.toggle()
    }

    /// Shows the copies under the panes.
    func showTransfers() {
        showsTransfers = true
    }

    /// Tells about a connection that could not be made; it is called each time one fails.
    ///
    /// What `ssh -G` wrote goes to the log first: the alert sends there for what `ssh` said, and the connection does not
    /// write it there itself.
    func showFailure(of target: String, _ failure: ConnectionFailure) {
        if case .configurationRejected(.sshFailed)? = failure.reason {
            for line in failure.details {
                model.connection.appendEvent("ssh -G wrote " + Browser.LogText.quoted(line))
            }
        }
        failures += 1
        shownFailure = FailureNotice(
            id: failures,
            target: target,
            failure: failure,
            isLost: false,
            keyRemovalCommand: model.connection.keyRemovalCommand,
            jumpServer: failure.origin == .jump ? model.connection.jumpServer : nil
        )
    }

    /// Tells how the connection was lost, if it was.
    func showLostConnection() {
        guard case .lost(let target, let failure) = model.connection.state else {
            return
        }
        failures += 1
        shownFailure = FailureNotice(id: failures, target: target, failure: failure, isLost: true)
    }

    /// Disconnects, or gives up the connection being made; with a copy waiting or running, or with a connection and a
    /// save of a file open for editing on its way, which disconnecting interrupts, it asks first, as closing the window
    /// does, with Cancel as the default.
    func disconnect() {
        // Without a connection no upload runs, and giving up one being made cuts no save.
        let cutsSave = serverName != nil && model.openFiles.hasSaveUnderway
        guard model.transfers.hasCopyUnderway || cutsSave else {
            endConnection()
            return
        }
        // Asked once: the shortcut pressed again while the question shows does not stack another.
        guard !asksToDisconnect else {
            return
        }
        asksToDisconnect = true
        let alert = NSAlert()
        alert.messageText = String(localized: "An operation or a copy is running in this window.")
        alert.informativeText = String(localized: "If you disconnect, it stops where it is: what is done stays done and the rest is not done. A copy left halfway can go on once you connect to the same server again.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Disconnect Anyway"))
        alert.makeFirstButtonDefault()
        showOnWindow(alert) { [weak self] response in
            self?.answerDisconnecting(response)
        }
    }

    private func answerDisconnecting(_ response: NSApplication.ModalResponse) {
        asksToDisconnect = false
        if response == .alertSecondButtonReturn {
            endConnection()
        }
    }

    private func endConnection() {
        let connection = model.connection
        Task { await connection.disconnect() }
    }

    func reconnect() {
        let connection = model.connection
        Task { await connection.reconnect() }
    }

    // MARK: Servers

    /// Whether the pane of the server shows the list of servers: there is no connection, or the last one failed.
    var showsServerList: Bool {
        model.connection.acceptsConnection
    }

    /// The row of the list of servers the menus act on: the one chosen, while the list shows.
    var selectedServer: ServerEntry? {
        guard showsServerList || showsFloatingServers else {
            return nil
        }
        return model.picker.selected
    }

    /// Shows the list of servers: in the pane of the server when it shows it, or else floating over the window.
    func showServers() {
        if showsServerList {
            focusServerField()
        } else {
            model.picker.query = ""
            showsFloatingServers = true
        }
    }

    /// Closes the list that floats over the window, keeping nothing of what was typed in it.
    func closeFloatingServers() {
        showsFloatingServers = false
        model.picker.query = ""
    }

    /// Connects to an entry in this window or, when the window has a connection, in a new tab: the model never ends one for another.
    func connect(_ entry: ServerEntry) {
        guard hasHelper else {
            return
        }
        let model = model
        Task {
            guard await model.open(entry) else {
                openTab(connectingTo: entry)
                return
            }
            if case .connected = model.connection.state {
                // What was typed to get here is not kept.
                model.picker.query = ""
                focusTable(.remote)
            }
        }
    }

    /// Opens a new tab that connects to an entry as it appears.
    func connectInNewTab(_ entry: ServerEntry) {
        guard hasHelper else {
            return
        }
        openTab(connectingTo: entry)
    }

    /// Opens a new tab with the list of servers, as Command-T does.
    func openNewTab() {
        openTab(connectingTo: nil)
    }

    private func openTab(connectingTo entry: ServerEntry?) {
        guard let openWindow else {
            return
        }
        TabRequest.open(besides: window, with: openWindow, connectingTo: entry)
    }

    /// Tells whether a row is of a saved site.
    static func isSite(_ entry: ServerEntry) -> Bool {
        if case .site = entry.kind {
            return true
        }
        return false
    }

    /// Tells whether a row can be saved as a site: it is not one yet, and the file of sites can be written.
    func canSaveAsSite(_ entry: ServerEntry) -> Bool {
        model.catalog.canAddSites && !Self.isSite(entry)
    }

    /// Asks for the fields of a new site.
    func newSite() {
        guard model.catalog.canAddSites else {
            return
        }
        showSiteSheet(.new)
    }

    /// Asks for the fields of a saved site, to change them.
    func editSite(_ entry: ServerEntry) {
        guard Self.isSite(entry) else {
            return
        }
        showSiteSheet(.edit(entry))
    }

    /// Asks for the fields of a new site made from a saved one.
    func duplicateSite(_ entry: ServerEntry) {
        guard Self.isSite(entry), model.catalog.canAddSites else {
            return
        }
        showSiteSheet(.duplicate(entry))
    }

    /// Asks for the fields of a new site made from a recent row, a name of `~/.ssh/config` or what is typed.
    func saveAsSite(_ entry: ServerEntry) {
        guard canSaveAsSite(entry) else {
            return
        }
        showSiteSheet(.saveAs(entry))
    }

    private func showSiteSheet(_ purpose: SiteSheetRequest.Purpose) {
        siteSheets += 1
        shownSiteSheet = SiteSheetRequest(id: siteSheets, purpose: purpose)
    }

    /// Asks before deleting a saved site.
    func askToDeleteSite(_ entry: ServerEntry) {
        guard Self.isSite(entry) else {
            return
        }
        siteToDelete = entry
    }

    /// Deletes the saved site the person confirmed, and the password it would leave behind if they chose to forget it too.
    func deleteSite(_ entry: ServerEntry, forgetting password: ForgetRequest? = nil) {
        siteToDelete = nil
        guard case .site(let site) = entry.kind else {
            return
        }
        let model = model
        let id = site.id
        Task {
            _ = await model.catalog.remove(id)
            if let password, await !model.forget(password) {
                showForgetFailure()
            }
        }
    }

    // MARK: Saved passwords

    /// What «Forget Password…» of the Connection menu forgets now: with a connection, what it used or saved;
    /// without one, the saved password of the row chosen.
    var forgetRequest: ForgetRequest? {
        model.forgetRequest
    }

    /// Asks before forgetting saved secrets: exactly the ones named.
    func askToForget(_ request: ForgetRequest?) {
        forgetToConfirm = request
    }

    /// Forgets the saved secrets the person confirmed, off the main thread, and says so if the keychain kept any.
    func forget(_ request: ForgetRequest) {
        forgetToConfirm = nil
        let model = model
        Task {
            if await !model.forget(request) {
                showForgetFailure()
            }
        }
    }

    private func showForgetFailure() {
        show(.failure(
            title: String(localized: "Could not forget the saved password"),
            message: String(localized: "The keychain kept it. Try again, or remove it in Keychain Access.")
        ))
    }

    /// Takes a row of the recents out of them.
    func removeRecent(_ entry: ServerEntry) {
        guard entry.section == .recents else {
            return
        }
        let catalog = model.catalog
        let choice = entry.choice
        Task { await catalog.removeRecent(choice) }
    }

    func clearRecents() {
        let catalog = model.catalog
        Task { await catalog.clearRecents() }
    }

    // MARK: Operations

    func operations(_ side: PaneSide) -> PaneOperations {
        side == .local ? model.localOperations : model.remoteOperations
    }

    var activeOperations: PaneOperations {
        operations(active)
    }

    /// The server the window is connected to, as the connection names it.
    var serverName: String? {
        if case .connected(let target) = model.connection.state {
            return target
        }
        return nil
    }

    /// Tells whether a pane can start an operation: it shows a folder and runs no other one.
    func canOperate(_ side: PaneSide) -> Bool {
        let pane = pane(side)
        return pane.isAttached && pane.path != nil && !operations(side).isBusy
    }

    var canMakeItem: Bool {
        canOperate(active)
    }

    var canRename: Bool {
        canOperate(active) && activePane.selection.count == 1
    }

    var canDelete: Bool {
        canOperate(active) && !activePane.selection.isEmpty
    }

    /// Showing what is known of a row changes nothing, so it does not wait for an operation to end.
    var canGetInfo: Bool {
        activePane.isAttached && !activePane.selection.isEmpty
    }

    /// The rows of a pane that have these names, in the order the pane shows them.
    func rows(_ names: Set<FileItem.ID>, of side: PaneSide) -> [FileItem] {
        pane(side).items.filter { names.contains($0.id) }
    }

    /// Asks the name of a new folder or file, in a pane or else in the active one.
    func makeItem(_ kind: NewItemKind, side: PaneSide? = nil) {
        let side = side ?? active
        guard canOperate(side), let place = operations(side).place else {
            return
        }
        show(.newItem(kind, side, place))
    }

    /// Starts renaming the one selected row of the active pane.
    func renameSelection() {
        guard canRename, let name = activePane.selection.first else {
            return
        }
        rename(name, side: active)
    }

    /// Starts renaming a row: in the row itself, or in a sheet for a name that does not show as what it is.
    ///
    /// - Parameter place: Where the row was chosen, as a menu took it when it opened; `nil` for now.
    func rename(_ name: FileItem.ID, side: PaneSide, place: PaneOperations.Place? = nil) {
        guard canOperate(side), let current = operations(side).place else {
            return
        }
        guard place == nil || place == current else {
            showPlaceChanged()
            return
        }
        guard let row = rows([name], of: side).first else {
            return
        }
        if row.warnings.contains(.suspiciousCharacters) {
            show(.rename(side, row, current))
        } else {
            (tables[side]?.table as? PaneTableView)?.beginRename?(name)
        }
    }

    /// Renames a row to what was typed in it, where it was typed, and tells in a sheet why it could not.
    func commitRename(_ name: FileItem.ID, to text: String, side: PaneSide, place: PaneOperations.Place) {
        let operations = operations(side)
        let shown = Formatting.isolated(rows([name], of: side).first?.displayName ?? "")
        Task {
            if let failure = await operations.rename(name, to: text, at: place) {
                show(.failure(
                    title: String(localized: "“\(shown)” could not be renamed."),
                    message: Texts.operationFailure(failure)
                ))
            }
        }
    }

    /// Ends any rename being typed in a row, without renaming.
    func cancelRenames() {
        for side in [PaneSide.local, .remote] {
            (tables[side]?.table as? PaneTableView)?.cancelRename?()
        }
    }

    /// Deletes the selected rows of the active pane.
    func deleteSelection() {
        delete(activePane.selection, side: active)
    }

    /// Moves rows of this Mac to the Trash, and asks before deleting for good what is on the server
    /// or on a disk of this Mac that has no Trash.
    ///
    /// - Parameter place: Where the rows were chosen, as a menu took it when it opened; `nil` for now.
    func delete(_ names: Set<FileItem.ID>, side: PaneSide, place: PaneOperations.Place? = nil) {
        guard canOperate(side), !names.isEmpty, let place = place ?? operations(side).place else {
            return
        }
        switch side {
        case .local:
            let operations = operations(side)
            reportFolders[side] = place.directory
            Task {
                switch await operations.moveToTrash(names, at: place) {
                case .failure(let failure):
                    showOperationFailure(failure)
                case .success(let left) where !left.isEmpty:
                    // What the sheet names is looked up where the rows were, never in a folder the pane moved to.
                    guard operations.place == place else {
                        showPlaceChanged()
                        return
                    }
                    show(.delete(.local, rows(left, of: .local), noTrash: true, place))
                case .success:
                    break
                }
            }
        case .remote:
            guard operations(side).place == place else {
                showPlaceChanged()
                return
            }
            show(.delete(.remote, rows(names, of: .remote), noTrash: false, place))
        }
    }

    /// Deletes for good the rows the person confirmed, in the place they were shown.
    func confirmDelete(_ names: Set<FileItem.ID>, side: PaneSide, place: PaneOperations.Place) {
        let operations = operations(side)
        reportFolders[side] = place.directory
        Task {
            if let failure = await operations.delete(names, at: place) {
                showOperationFailure(failure)
            }
        }
    }

    func showInfoOfSelection() {
        showInfo(activePane.selection, side: active)
    }

    /// - Parameter place: Where the rows were chosen, as a menu took it when it opened; `nil` for now.
    func showInfo(_ names: Set<FileItem.ID>, side: PaneSide, place: PaneOperations.Place? = nil) {
        guard pane(side).isAttached, let current = operations(side).place else {
            return
        }
        guard place == nil || place == current else {
            showPlaceChanged()
            return
        }
        let rows = rows(names, of: side)
        guard !rows.isEmpty else {
            return
        }
        show(.info(side, rows, current))
    }

    /// Changes the permissions of rows as the person set them, in the place they were shown.
    func applyPermissions(_ change: PermissionChange, to names: Set<FileItem.ID>, side: PaneSide, place: PaneOperations.Place) {
        guard change.touched != 0 else {
            return
        }
        let operations = operations(side)
        reportFolders[side] = place.directory
        Task {
            if let failure = await operations.setPermissions(change, of: names, at: place) {
                showOperationFailure(failure)
            }
        }
    }

    // MARK: Opening

    /// Tells whether a row may be a file of this Mac: it is one, or a link that leads to something that is not a folder.
    static func mayBeFile(_ item: FileItem) -> Bool {
        item.kind == .file || (item.kind == .link && item.linkTarget == .notDirectory)
    }

    /// Tells whether a row may be a file of the server: one, a link that leads to something that is not a folder, or a
    /// row whose kind the server did not say, which opening decides by what STAT says.
    static func mayBeServerFile(_ item: FileItem) -> Bool {
        item.kind == .file || item.kind == .unknown || (item.kind == .link && item.linkTarget == .notDirectory)
    }

    /// Tells whether rows of a pane have something to open: one row that may lead to a folder or to a file; of
    /// several, a file.
    func canOpen(_ names: Set<FileItem.ID>, side: PaneSide) -> Bool {
        guard pane(side).isAttached else {
            return false
        }
        let isFile = side == .local ? Self.mayBeFile : Self.mayBeServerFile
        let rows = rows(names, of: side)
        if rows.count == 1, let row = rows.first {
            return Self.mayOpen(row) || isFile(row)
        }
        return rows.contains(where: isFile)
    }

    /// Whether Open has something to open in the active pane.
    var canOpenSelection: Bool {
        canOpen(activePane.selection, side: active)
    }

    /// Opens the selected rows of the active pane, as Return does.
    func openSelection(with app: URL? = nil) {
        open(activePane.selection, side: active, with: app)
    }

    /// Opens rows as a double click does: one row is entered, or opened if it is a file; of several rows, only the
    /// files open, never a folder. A file of the server opens in a private copy, as the list of open files says.
    ///
    /// - Parameters:
    ///   - app: The app «Open With» chose, which opens only the files; `nil` for the app macOS has for each file of
    ///     this Mac, and for the editor or the viewer of each file of the server.
    ///   - place: Where the rows were chosen, as a menu took it when it opened; `nil` for now.
    func open(_ names: Set<FileItem.ID>, side: PaneSide, with app: URL? = nil, place: PaneOperations.Place? = nil) {
        guard place == nil || place == operations(side).place else {
            showPlaceChanged()
            return
        }
        if side == .remote {
            declinedEditor = false
            openOnServer(names, with: app)
            return
        }
        let pane = pane(side)
        let rows = rows(names, of: side)
        if app == nil, rows.count == 1, let row = rows.first {
            guard canOpen([row.id], side: side) else {
                return
            }
            Task {
                if case .file(let path) = await pane.activate(row.name), side == .local {
                    await openFiles([path], with: nil)
                }
            }
            return
        }
        let files = rows.filter(Self.mayBeFile).map(\.name)
        guard side == .local, !files.isEmpty, let started = operations(side).place else {
            return
        }
        Task {
            var paths: [FilePath] = []
            for name in files {
                // A pane that moved meanwhile could have a file of the same name somewhere else.
                guard operations(side).place == started else {
                    return
                }
                if case .file(let path) = await pane.activate(name) {
                    paths.append(path)
                }
            }
            await openFiles(paths, with: app)
        }
    }

    /// Lets the person choose an app in a panel, and opens with it the files among rows of a pane.
    ///
    /// For the server it must be an app that could be the editor: one that runs scripts, a browser, TextEdit or an app
    /// of another account is refused, an alert says why, and nothing is downloaded.
    func openWithOther(_ names: Set<FileItem.ID>, side: PaneSide, place: PaneOperations.Place? = nil) {
        Task {
            let chosen = side == .remote ? await editors.chooseOther() : await opener.chooseApplication()
            guard let app = chosen else {
                return
            }
            open(names, side: side, with: app, place: place)
        }
    }

    // Opens files of the server, each in a private copy: one row that may lead to a folder is entered, or opened once
    // it turns out to lead to a file; of several, the files. A link and a row whose kind is not known show no size of
    // their own: opening asks first, and each is downloaded up to what was accepted.
    private func openOnServer(_ names: Set<FileItem.ID>, with app: URL?) {
        let pane = model.remote
        guard pane.isAttached, let folder = pane.path else {
            return
        }
        let openFiles = model.openFiles
        let rows = rows(names, of: .remote)
        if app == nil, rows.count == 1, let row = rows.first, Self.mayOpen(row) {
            Task {
                if case .file = await pane.activate(row.name) {
                    await openFiles.open([row.name], in: folder, sizes: [row.name: nil], with: nil)
                }
            }
            return
        }
        let files = rows.filter(Self.mayBeServerFile)
        guard !files.isEmpty else {
            return
        }
        var sizes: [FileItem.ID: UInt64?] = [:]
        for row in files {
            sizes[row.name] = row.kind == .file ? row.size : nil
        }
        let shown = sizes
        Task {
            await openFiles.open(Set(files.map(\.name)), in: folder, sizes: shown, with: app)
        }
    }

    /// What «Open With» offers for files of the server: the known editors, or the viewer of the system for a file of its table.
    enum ServerApps {
        case editors([URL])
        case viewer(URL)
    }

    /// What «Open With» offers for rows of the server, decided by the first file among them; `nil` when none is a file
    /// or its name already says it does not open.
    func serverApps(for names: Set<FileItem.ID>) -> ServerApps? {
        guard pane(.remote).isAttached, let first = rows(names, of: .remote).first(where: Self.mayBeServerFile) else {
            return nil
        }
        switch OpenRule.decide(name: first.name, isRegularFile: true) {
        case .view(let viewer):
            return .viewer(URL(filePath: viewer.appPath, directoryHint: .isDirectory))
        case .edit:
            return .editors(editors.candidates())
        case .refuse:
            return nil
        }
    }

    /// Opens the settings of the app, where the text editor is chosen.
    func showSettings() {
        openSettings?()
    }

    /// The extensions `LSRiskCategoryUnsafeExecutable` of `CoreTypes.bundle` lists, and `jnlp` (`com.sun.java-web-start`).
    static let unsafeExecutableExtensions: Set<String> = [
        "cin", "command", "gcx", "help", "ibplugin", "icp", "inputplugin", "menu", "nib", "service", "term", "terminal",
        "tool", "wflow", "x11app", "ipg", "jnlp",
    ]

    /// Opens a copy of a file of the server as the list of open files asks: in the editor chosen (asking for one the
    /// first time), in a viewer of the system, or in the app chosen by hand, which must still be one that could be the
    /// editor. Tells whether macOS took it, and says in a sheet when it did not. The copy is left out of the recent
    /// items of macOS.
    ///
    /// Cancelling the choice of an editor holds for every file being opened then: one sheet, however many files.
    ///
    /// A file macOS treats as a program is not handed to it at all, and a sheet says how to open it from the editor: its
    /// quarantine stays, and macOS stops such a file with a warning of Gatekeeper whatever app is named. Its row stays,
    /// and what is saved in its copy uploads as always.
    func openCopy(_ opening: Opening) async -> Bool {
        let path: [UInt8]
        let app: URL
        switch opening {
        case .editor(let copy):
            if declinedEditor, editors.chosen == nil {
                return false
            }
            guard let editor = await editors.editor(asking: window) else {
                declinedEditor = true
                return false
            }
            (path, app) = (copy, editor)
        case .viewer(let viewer, let copy):
            (path, app) = (copy, URL(filePath: viewer.appPath, directoryHint: .isDirectory))
        case .app(let chosen, let copy):
            if let refusal = editors.refusal(of: chosen) {
                let alert = NSAlert()
                alert.messageText = String(localized: "The file was not opened.")
                alert.informativeText = refusal.message(for: chosen)
                alert.addButton(withTitle: String(localized: "OK"))
                alert.makeFirstButtonDefault()
                showOnWindow(alert) { _ in }
                return false
            }
            (path, app) = (copy, chosen)
        }
        let file = Self.fileURL(path)
        let name = Formatting.isolated(DisplayName.text(for: Array(path.split(separator: 0x2F).last ?? [])).text)
        if Self.unsafeExecutableExtensions.contains(file.pathExtension.lowercased()) {
            tellCopyNotOpened(
                file,
                message: String(localized: "macOS does not let another app open “\(name)”."),
                information: String(localized: "It treats it as a program. Open it from the editor with File > Open.")
            )
            return false
        }
        guard await opener.openCopy(file, with: app) else {
            tellCopyNotOpened(
                file,
                message: String(localized: "Could not open “\(name)” with \(Formatting.isolated(EditorChoice.name(of: app)))."),
                information: String(localized: "Its copy is still on this Mac.")
            )
            return false
        }
        return true
    }

    // Says in a sheet of the window that the copy of a file of the server was not opened, with OK as the button of
    // Return and Escape, and a button that shows the copy in the Finder.
    private func tellCopyNotOpened(_ file: URL, message: String, information: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Show in Finder"))
        alert.makeFirstButtonDefault()
        showOnWindow(alert) { [weak self] response in
            if response == .alertSecondButtonReturn {
                self?.opener.reveal([file])
            }
        }
    }

    /// Shows an alert as a sheet of the window, or on its own without one, and tells how it ended.
    ///
    /// It begins once no other sheet is on the window, not even one going away, and has the keys while it shows.
    func showOnWindow(_ alert: NSAlert, then answer: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        guard let window else {
            answer(alert.runModal())
            return
        }
        guard window.attachedSheet == nil else {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.sheetWait) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else {
                        answer(.abort)
                        return
                    }
                    self.showOnWindow(alert, then: answer)
                }
            }
            return
        }
        let watch = window.watchSheet(alert.window)
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                watch.end()
                answer(response)
            }
        }
    }

    /// How long an alert waits before it looks again whether the window still has another sheet on it.
    static let sheetWait: TimeInterval = 0.1

    // MARK: Questions about open files

    /// Shows the question of the open files in an alert of the window, or takes away the alert of one that went; called
    /// each time the question changes.
    func showOpenFileQuestion() {
        let current = model.openFiles.question
        if let shown = questionAlert {
            guard shown.question != current else {
                return
            }
            // Its question went or another took its place: the alert goes, answering nothing, and its end shows the next.
            questionAlert = nil
            if let sheet = shown.alert.alert.window.sheetParent {
                sheet.endSheet(shown.alert.alert.window, returnCode: .abort)
            }
            return
        }
        guard let current, let window else {
            return
        }
        // Not while another sheet is on the window, not even one going away: begun then, it would show without the keys.
        guard window.attachedSheet == nil else {
            retrySoon("question") { [weak self] in
                self?.showOpenFileQuestion()
            }
            return
        }
        let made = OpenFileAlert(current, editingProblem: editingProblem, place: placeOfQuestion(current))
        questionAlert = (made, current)
        let watch = window.watchSheet(made.alert.window)
        made.alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                watch.end()
                self?.answered(response, of: made, asking: current)
            }
        }
    }

    // Says where on the server the file a question is about is: its folder, followed by the real one when REALPATH
    // gave another, and its account when the window holds files of more than one; `nil` for a question about no one
    // file open.
    private func placeOfQuestion(_ question: OpenFiles.Question) -> String? {
        if case .otherKey = question {
            return nil
        }
        guard let row = model.openFiles.questionRow else {
            return nil
        }
        var folder = Formatting.isolated(row.folder.displayText)
        if let real = row.realFolder {
            folder += " → " + Formatting.isolated(real.displayText)
        }
        guard Set(model.openFiles.rows.map(\.account)).count > 1 else {
            return String(localized: "In “\(folder)”, on the server.")
        }
        return String(localized: "In “\(folder)”, on \(Formatting.isolated(row.account.text)).")
    }

    // Answers the question an alert asked, only if it is still the one on screen: an answer never goes to another.
    private func answered(_ response: NSApplication.ModalResponse, of made: OpenFileAlert, asking question: OpenFiles.Question) {
        if questionAlert?.alert.alert === made.alert {
            questionAlert = nil
        }
        if let answer = made.answer(for: response), model.openFiles.question == question {
            model.openFiles.answer(answer)
        }
        // The next question, which may be the same as the one answered, shows once this alert has gone.
        DispatchQueue.main.async { [weak self] in
            self?.showOpenFileQuestion()
        }
    }

    // MARK: What the window shows

    /// What the window shows over its panes, one at a time: a question of ssh goes first, then a failure, the sheet of an
    /// operation, a file of a copy that already exists, the report of an operation, the failures of a copy, the sheet of
    /// a site, the question before deleting one, the one before forgetting saved passwords and the list of servers
    /// floating over the window, until the person closes or answers them, in that order.
    var shownSheet: WindowSheet? {
        if case .asking(let target, let question) = model.connection.state {
            return .question(target: target, question: question)
        }
        if let notice = shownFailure {
            return .failure(notice)
        }
        if let request = shownOperation {
            return .operation(request)
        }
        if let item = model.transfers.current, case .deciding(let conflict) = item.state {
            return .conflict(item: item, conflict: conflict)
        }
        if let pending = pendingReport {
            return .report(side: pending.side, report: pending.report)
        }
        if let id = shownTransferReport, let item = model.transfers.items.first(where: { $0.id == id }) {
            switch item.state {
            case .finished(let report), .stopped(let report):
                return .transferReport(item: item, report: report)
            default:
                break
            }
        }
        if let request = shownSiteSheet {
            return .site(request)
        }
        if let entry = siteToDelete {
            return .deleteSite(entry)
        }
        if let request = forgetToConfirm {
            return .forget(request)
        }
        if showsFloatingServers {
            return .servers
        }
        return nil
    }

    /// Shows what the window shows in an alert of the window when it is not a sheet of SwiftUI, or takes away the alert of
    /// what it no longer shows; called each time that changes.
    ///
    /// One alert at a time: the next one shows once the last has gone, on the next turn of the main thread. An answer
    /// counts only if what the alert asked is still what the window shows; an alert of what is no longer shown goes
    /// without an answer, as soon as it is on screen if it was waiting behind another sheet.
    func showWindowAlert() {
        let current = shownSheet
        if let shown = windowAlert {
            guard shown.identity != current?.alertIdentity else {
                return
            }
            // What it asks is no longer shown: it goes, answering nothing, as soon as it is on the window.
            if let parent = shown.alert.window.sheetParent {
                parent.endSheet(shown.alert.window, returnCode: .abort)
            } else {
                retrySoon("alert") { [weak self] in
                    self?.showWindowAlert()
                }
            }
            return
        }
        guard let current, current.alertIdentity != nil else {
            return
        }
        guard let window else {
            // Without a window it shows on its own (it should not happen), but never once the window closed.
            guard !hadWindow, let made = WindowAlert.make(current, context: self) else {
                return
            }
            windowAlert = made
            made.shown()
            alertEnded(made, made.alert.runModal())
            return
        }
        hadWindow = true
        // Not while another sheet is on the window, not even one going away: a sheet begun then waits in the queue of
        // AppKit and, once it shows, the keys stay with the window behind it. What shows is decided again then.
        guard window.attachedSheet == nil else {
            retrySoon("alert") { [weak self] in
                self?.showWindowAlert()
            }
            return
        }
        guard let made = WindowAlert.make(current, context: self) else {
            return
        }
        windowAlert = made
        let watch = window.watchSheet(made.alert.window)
        made.alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                watch.end()
                self?.alertEnded(made, response)
            }
        }
        made.shown()
    }

    // Calls again, once, in a tenth of a second, what waits for the window to have no other sheet on it.
    private func retrySoon(_ key: String, _ action: @escaping @MainActor () -> Void) {
        guard waitingForWindow.insert(key).inserted else {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sheetWait) { [weak self] in
            MainActor.assumeIsolated {
                self?.waitingForWindow.remove(key)
                action()
            }
        }
    }

    // Answers what an alert asked, only if it is still what the window shows, and shows the next once it has gone.
    private func alertEnded(_ made: WindowAlert, _ response: NSApplication.ModalResponse) {
        if windowAlert === made {
            windowAlert = nil
        }
        made.finish()
        guard made.isButton(response) else {
            // Ended with no button, as when it was no longer shown: what shows now goes on once the window is free.
            retrySoon("alert") { [weak self] in
                self?.showWindowAlert()
            }
            return
        }
        if made.identity == shownSheet?.alertIdentity {
            made.answer(response)
        }
        DispatchQueue.main.async { [weak self] in
            self?.showWindowAlert()
        }
    }

    /// The file URL of a path of this Mac, as its bytes.
    static func fileURL(_ path: [UInt8]) -> URL {
        URL(fileURLWithFileSystemRepresentation: path.map { CChar(bitPattern: $0) } + [0], isDirectory: false, relativeTo: nil)
    }

    /// The apps «Open With» offers for rows of a pane: those macOS gives for the first file among them, the one it
    /// prefers apart and the others by name; `nil` when the rows hold no file of this Mac.
    func openWithApplications(for names: Set<FileItem.ID>, side: PaneSide) -> (preferred: URL?, others: [URL])? {
        guard side == .local, pane(side).isAttached, let folder = pane(side).path,
              let first = rows(names, of: side).first(where: Self.mayBeFile)
        else {
            return nil
        }
        let apps = opener.applications(toOpen: FileTable.Coordinator.url(of: folder.appending(first.name), isDirectory: false))
        var seen = Set(apps.preferred.map { [$0.standardizedFileURL.path] } ?? [])
        let others = apps.all.filter { seen.insert($0.standardizedFileURL.path).inserted }
        return (apps.preferred, others.sorted { EditorChoice.name(of: $0).localizedStandardCompare(EditorChoice.name(of: $1)) == .orderedAscending })
    }

    // Opens files of this Mac: with the app given or, without one, a script or a program, or a file whose app runs
    // scripts, with the text editor, so that it never runs; a text file macOS has no app for, with the text editor
    // too; and anything else with the app macOS has for it. More than `OpenRule.askAboveCount` files ask first.
    private func openFiles(_ paths: [FilePath], with app: URL?) async {
        guard !paths.isEmpty else {
            return
        }
        if paths.count > OpenRule.askAboveCount, await !confirmOpening(paths.count) {
            return
        }
        let files = paths.map { (path: $0, url: FileTable.Coordinator.url(of: $0, isDirectory: false)) }
        if let app {
            if await !opener.open(files.map(\.url), with: app), let first = files.first {
                cannotOpen(first.path, hasApp: true)
            }
            return
        }
        // Each file is looked at once: what it is when looked at decides how it opens. A file macOS would give to a
        // terminal goes to the editor too, whatever its type says.
        let forEditor = files.map { file in
            let preferred = opener.applications(toOpen: file.url).preferred
            return isRunnable(file.url) || preferred.map { EditorChoice.runsScripts($0) } == true
                || (preferred == nil && Self.startsAsText(file.url))
        }
        let scripts = zip(files, forEditor).filter { $0.1 }.map(\.0)
        let others = zip(files, forEditor).filter { !$0.1 }.map(\.0)
        if !scripts.isEmpty, let editor = await editors.editor(asking: window),
           await !opener.open(scripts.map(\.url), with: editor), let first = scripts.first {
            cannotOpen(first.path, hasApp: true)
        }
        var failed: (path: FilePath, hasApp: Bool)?
        for file in others {
            if await !opener.open([file.url]), failed == nil {
                failed = (file.path, opener.applications(toOpen: file.url).preferred != nil)
            }
        }
        if let failed {
            cannotOpen(failed.path, hasApp: failed.hasApp)
        }
    }

    // Tells whether a file of this Mac starts as text, by its first bytes: a file that cannot be read does not.
    private static func startsAsText(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return false
        }
        defer { try? handle.close() }
        guard let start = try? handle.read(upToCount: OpenRule.sniffLength) else {
            return false
        }
        return OpenRule.isText(Array(start))
    }

    // Asks before opening many files at once, in one sheet, with Cancel as the default button.
    private func confirmOpening(_ count: Int) async -> Bool {
        guard !asksToOpen else {
            return false
        }
        asksToOpen = true
        defer { asksToOpen = false }
        let alert = NSAlert()
        alert.messageText = String(localized: "Open \(count) files?")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Open"))
        alert.makeFirstButtonDefault()
        let response = await withCheckedContinuation { continuation in
            showOnWindow(alert) { response in
                continuation.resume(returning: response)
            }
        }
        return response == .alertSecondButtonReturn
    }

    // Says in the status bar, for a few seconds, and in the log that a file did not open.
    private func cannotOpen(_ path: FilePath, hasApp: Bool) {
        let name = path.lastComponent.map { DisplayName.text(for: $0.bytes).text } ?? path.displayText
        let shown = Formatting.isolated(name)
        openNotice = hasApp
            ? String(localized: "“\(shown)” could not be opened.")
            : String(localized: "There is no app to open “\(shown)”. Use Open With.")
        model.connection.appendEvent("Could not open " + Browser.LogText.quoted(path.displayText) + (hasApp ? "" : ": no app opens it"))
        openNotices += 1
        let notice = openNotices
        Task {
            try? await Task.sleep(for: .seconds(8))
            if openNotices == notice {
                openNotice = nil
            }
        }
    }

    // MARK: Files of the server open for editing

    /// Shows the area under the panes the first time files of the server are open in the window: opened, or found
    /// left from before when connecting.
    func openFilesAppeared() {
        guard !hasShownOpenFiles else {
            return
        }
        hasShownOpenFiles = true
        showOpenFiles()
    }

    /// Shows the files of the server open for editing: the area under the panes, with the tab it had, or the copies if
    /// it was hidden.
    func showOpenFiles() {
        if bottomPanel == nil {
            bottomPanel = .transfers
        }
    }

    /// The selected row of the open files, while their list has the keys.
    private var focusedOpenFile: OpenFiles.Row? {
        guard openFilesFocused, let id = selectedOpenFile else {
            return nil
        }
        return model.openFiles.rows.first { $0.id == id }
    }

    /// Whether Upload Now has a row to upload: the one selected in the list of open files, while it has the keys.
    var canUploadSelectedOpenFile: Bool {
        focusedOpenFile.map(Self.canUploadNow) ?? false
    }

    /// Uploads now the row selected in the list of open files, as Command-U does; not while a sheet of the window shows.
    func uploadSelectedOpenFile() {
        guard window?.attachedSheet == nil, let row = focusedOpenFile, Self.canUploadNow(row) else {
            return
        }
        model.openFiles.uploadNow(row.id)
    }

    /// Tells whether a row holds changes and nothing of it runs, so that Upload Now has something to do.
    static func canUploadNow(_ row: OpenFiles.Row) -> Bool {
        switch row.state {
        case .downloading, .uploading, .missing:
            false
        case .open, .saving, .unsent:
            row.hasChanges
        }
    }

    /// Opens the copy of an open file again in its app, as Return and a double click in their list do.
    func reopenOpenFile(_ id: OpenFiles.Row.ID) {
        declinedEditor = false
        model.openFiles.reopen(id)
    }

    /// Shows the copy of an open file in the Finder: the way to take what it holds by hand.
    func showCopyInFinder(_ id: OpenFiles.Row.ID) {
        guard let path = model.openFiles.path(of: id) else {
            return
        }
        opener.reveal([Self.fileURL(path)])
    }

    /// Shows the folder of the copies of files being edited in the Finder.
    func showEditingFolder() {
        guard let folder = model.catalog.editing?.path else {
            return
        }
        opener.showFolder(URL(fileURLWithFileSystemRepresentation: folder.map { CChar(bitPattern: $0) } + [0], isDirectory: true, relativeTo: nil))
    }

    /// Asks before discarding the copies of an account and its jump that no window holds, with Cancel as the button of
    /// Return and Escape, and discards them off the main thread once the person confirms; it says so if some stayed,
    /// or if an upload of some had been cut.
    func askToDiscardUnsent(of copies: ServerCatalog.EditsSummary.Server, count: Int) {
        guard !asksToDiscard else {
            return
        }
        asksToDiscard = true
        let server = Formatting.isolated(copies.account.text)
        let alert = NSAlert()
        alert.messageText = if let jump = copies.jump {
            String(localized: "Discard the changes of \(count) files of \(server) via \(Formatting.isolated(jump.text))?")
        } else {
            String(localized: "Discard the changes of \(count) files of \(server)?")
        }
        alert.informativeText = String(localized: "Copies open in a window stay. This cannot be undone.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Discard Changes"))
        alert.buttons.last?.hasDestructiveAction = true
        alert.makeFirstButtonDefault()
        showOnWindow(alert) { [weak self] response in
            self?.asksToDiscard = false
            if response == .alertSecondButtonReturn {
                self?.discardUnsent(of: copies)
            }
        }
    }

    private func discardUnsent(of copies: ServerCatalog.EditsSummary.Server) {
        let catalog = model.catalog
        Task {
            guard let report = await catalog.discardUnsentEdits(of: copies) else {
                return
            }
            var kept: [String] = []
            if report.held > 0 {
                kept.append(String(localized: "\(report.held) files are open in a window, so their copies stay."))
            }
            if report.failed > 0 {
                kept.append(String(localized: "\(report.failed) copies could not be deleted whole."))
            }
            if report.overLimit {
                kept.append(String(localized: "The folder of the copies has more entries than the app looks at, so some were not looked at."))
            }
            // Without a connection the temporary file of an upload that was cut stays on the server.
            let left = report.uploading > 0
                ? [String(localized: "The uploads of \(report.uploading) files had been cut: their temporary files, hidden and ending in “.part”, may be left next to them on the server.")]
                : []
            if !kept.isEmpty || !left.isEmpty {
                let alert = NSAlert()
                alert.messageText = kept.isEmpty
                    ? String(localized: "The changes were discarded.")
                    : String(localized: "Not every copy was discarded.")
                alert.informativeText = (kept + left).joined(separator: " ")
                alert.addButton(withTitle: String(localized: "OK"))
                alert.makeFirstButtonDefault()
                showOnWindow(alert) { _ in }
            }
        }
    }

    // MARK: Closing

    /// What closing the window asks first, in order: whether to stop what runs, then whether to leave changes not uploaded.
    var closeQuestions: [CloseQuestion] {
        var questions: [CloseQuestion] = []
        if model.interruptsOnClosing {
            questions.append(.runningInWindow)
        }
        let unsent = model.openFiles.rows.filter(\.hasChanges)
        if !unsent.isEmpty {
            questions.append(.unsent(count: unsent.count, accounts: Set(unsent.map(\.account)).map(\.text), quitting: false))
        }
        return questions
    }

    // MARK: Copies

    /// The direction a copy from a pane goes.
    static func direction(from side: PaneSide) -> TransferQueue.Direction {
        side == .local ? .upload : .download
    }

    /// Tells whether rows of a pane can be copied to the other: connected, with both panes showing a folder.
    func canCopy(from side: PaneSide) -> Bool {
        serverName != nil && operations(side).place != nil && operations(side.other).place != nil
    }

    /// Whether the active pane can copy its selection into the folder the other pane shows.
    var canCopySelection: Bool {
        canCopy(from: active) && !activePane.selection.isEmpty
    }

    /// The name of the folder a copy from a pane goes to, as it is shown, or `nil` when the other pane shows none.
    func destinationName(from side: PaneSide) -> String? {
        guard let path = pane(side.other).path else {
            return nil
        }
        guard let name = path.lastComponent else {
            return path.displayText
        }
        return DisplayName.text(for: name.bytes).text
    }

    /// Copies the selected rows of the active pane into the folder the other pane shows.
    func copySelection() {
        guard canCopySelection else {
            return
        }
        copy(activePane.selection, from: active)
    }

    /// Copies rows of a pane into the folder the other pane shows, or into a folder row of it.
    ///
    /// - Parameters:
    ///   - places: Where the rows were chosen and where they go, as a menu or a drag took them when it began; `nil` for now.
    ///   - folder: A row of the other pane that is a folder, to copy into.
    func copy(
        _ names: Set<FileItem.ID>,
        from side: PaneSide,
        places: (source: PaneOperations.Place, destination: PaneOperations.Place)? = nil,
        into folder: FileItem.ID? = nil
    ) {
        guard let source = places?.source ?? operations(side).place,
              let destination = places?.destination ?? operations(side.other).place
        else {
            return
        }
        started(model.copy(Self.direction(from: side), names, from: source, to: destination, into: folder))
    }

    /// Uploads files and folders of this Mac, as the Finder or the local pane gives them, into the folder the remote pane shows or a folder row of it.
    func upload(_ urls: [URL], into folder: FileItem.ID? = nil) {
        guard let destination = model.remoteOperations.place else {
            return
        }
        let paths = urls.compactMap(Self.path(of:))
        let model = model
        Task {
            started(await model.upload(paths, to: destination, into: folder))
        }
    }

    /// Downloads the rows of the server being dragged into the folder the local pane shows, or a folder row of it.
    func downloadDragged(into folder: FileItem.ID? = nil) {
        guard let drag = remoteDrag, let destination = model.localOperations.place else {
            return
        }
        started(model.copy(.download, drag.names, from: drag.place, to: destination, into: folder))
    }

    /// Downloads a row of the server into a folder of this Mac the Finder gave; the rows asked for at once go as one item.
    func downloadPromised(_ name: FileItem.ID, from place: PaneOperations.Place, toFolder url: URL) {
        guard let folder = Self.path(of: url) else {
            return
        }
        if let index = promised.firstIndex(where: { $0.folder == folder && $0.place == place }) {
            promised[index].names.insert(name)
            return
        }
        promised.append((folder, place, [name]))
        if promised.count == 1 {
            Task {
                // The Finder asks for each row in turn; a moment later it has asked for all of them.
                try? await Task.sleep(for: .milliseconds(200))
                let batches = promised
                promised = []
                for batch in batches {
                    started(model.download(batch.names, from: batch.place, toFolder: batch.folder))
                }
            }
        }
    }

    // Opens the copies the first time something is copied, or tells why nothing was.
    private func started(_ failure: OperationFailure?) {
        if let failure {
            show(.failure(title: String(localized: "Nothing was copied."), message: Texts.operationFailure(failure)))
            return
        }
        if !hasShownTransfers, !model.transfers.items.isEmpty {
            hasShownTransfers = true
            showTransfers()
        }
    }

    /// The path of a file URL, as its bytes.
    static func path(of url: URL) -> FilePath? {
        guard url.isFileURL else {
            return nil
        }
        return url.withUnsafeFileSystemRepresentation { pointer in
            pointer.flatMap { FilePath(absolute: Array(UnsafeRawBufferPointer(start: $0, count: strlen($0)))) }
        }
    }

    /// Puts back in their turn the copies the lost connection interrupted, now that the window is connected to their server again.
    func resumeInterrupted() {
        model.transfers.resumeInterrupted()
        showTransfers()
    }

    /// Shows the failures of an item of the queue.
    func showFailures(of item: TransferQueue.ID) {
        shownTransferReport = item
    }

    /// Tells that an operation was not done: the pane left the folder its rows were chosen in.
    func showPlaceChanged() {
        showOperationFailure(.placeChanged)
    }

    private func showOperationFailure(_ failure: OperationFailure) {
        show(.failure(title: String(localized: "Nothing was done."), message: Texts.operationFailure(failure)))
    }

    /// The report of an operation on several rows that has something to tell, if one has.
    var pendingReport: (side: PaneSide, report: PaneOperations.Report)? {
        if let report = model.localOperations.report {
            return (.local, report)
        }
        if let report = model.remoteOperations.report {
            return (.remote, report)
        }
        return nil
    }

    func dismissReport(of side: PaneSide) {
        operations(side).dismissReport()
    }

    /// The folder of the last operation of a pane that can end with a report, as it was when the operation began.
    func reportFolder(of side: PaneSide) -> FilePath? {
        reportFolders[side]
    }

    func show(_ sheet: OperationSheet) {
        operationSheets += 1
        shownOperation = OperationSheetRequest(id: operationSheets, sheet: sheet)
    }

    func dismissOperationSheet() {
        shownOperation = nil
    }
}

/// What shows under the panes.
enum BottomPanel: String {
    case transfers, log
}

/// What an operation of a pane shows: the information of rows in a sheet, and the rest in an alert.
///
/// Each one keeps the place its rows were chosen in, and the operation it starts acts only there.
enum OperationSheet {
    case newItem(NewItemKind, PaneSide, PaneOperations.Place)
    /// A name with characters that do not show as what they are, renamed in an alert and not in its row.
    case rename(PaneSide, FileItem, PaneOperations.Place)
    /// Deleting for good: always on the server, and on this Mac what is on a disk with no Trash.
    case delete(PaneSide, [FileItem], noTrash: Bool, PaneOperations.Place)
    case info(PaneSide, [FileItem], PaneOperations.Place)
    /// An operation on one row that failed.
    case failure(title: String, message: String)
}

/// One showing of what an operation shows: the same thing asked for twice is shown twice.
struct OperationSheetRequest: Identifiable {
    let id: Int
    let sheet: OperationSheet

    /// Whether it is the information of rows, which is a sheet and not an alert.
    var isInfo: Bool {
        if case .info = sheet {
            return true
        }
        return false
    }
}

/// One showing of the sheet of a site, and what it is for.
struct SiteSheetRequest: Identifiable {
    /// What the sheet makes or changes.
    enum Purpose {
        /// A new site from empty fields.
        case new
        /// The saved site of this row, changed in its place.
        case edit(ServerEntry)
        /// A new site with the fields of the saved site of this row.
        case duplicate(ServerEntry)
        /// A new site with what this row connects to: a recent one, a name of `~/.ssh/config` or what is typed.
        case saveAs(ServerEntry)
    }

    let id: Int
    let purpose: Purpose
}

private struct WeakTable {
    weak var table: NSTableView?
}

/// Gives the menus the window that has the focus.
struct WindowContextKey: FocusedValueKey {
    typealias Value = WindowContext
}

/// Gives the menus the active pane of the window that has the focus, so that they change with it.
struct ActivePaneKey: FocusedValueKey {
    typealias Value = PaneSide
}

extension FocusedValues {
    var windowContext: WindowContext? {
        get { self[WindowContextKey.self] }
        set { self[WindowContextKey.self] = newValue }
    }

    var activePane: PaneSide? {
        get { self[ActivePaneKey.self] }
        set { self[ActivePaneKey.self] = newValue }
    }
}
