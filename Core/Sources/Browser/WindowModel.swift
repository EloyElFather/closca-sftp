// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// A window: this Mac on the left, the server on the right, and the connection between them.
///
/// Each pane runs on a worker of its own, so a slow server never holds up the local pane.
@MainActor
@Observable
public final class WindowModel {
    /// The pane of this Mac.
    public let local: PaneModel

    /// The pane of the server.
    public let remote: PaneModel

    /// The connection of the remote pane.
    public let connection: ConnectionModel

    /// What changes the files of this Mac.
    public let localOperations: PaneOperations

    /// What changes the files of the server; its lines go to the log of the connection.
    public let remoteOperations: PaneOperations

    /// The copies between the two panes.
    public let transfers: TransferQueue

    /// The files of the server open for editing from this window.
    public let openFiles: OpenFiles

    /// The servers of the whole app, which this window picks from.
    public let catalog: ServerCatalog

    /// What the list of servers of this window shows and which row it chose.
    public let picker: ServerPicker

    /// Tells whether either pane is in the middle of an operation, or a copy waits, runs or is paused, which closing would leave halfway.
    public var hasRunningOperation: Bool {
        localOperations.isBusy || remoteOperations.isBusy || transfers.isBusy
    }

    /// Tells whether closing the window would stop something: an operation, a copy that waits, runs or is paused, or a
    /// save of a file open for editing on its way: being written, not looked at yet, or uploading.
    public var interruptsOnClosing: Bool {
        hasRunningOperation || openFiles.hasSaveUnderway
    }

    @ObservationIgnored let localWorker: Worker
    @ObservationIgnored let remoteWorker: Worker
    @ObservationIgnored private let localSource: Confined<any DirectorySource>
    @ObservationIgnored private let localDirectory: any DirectorySource & Sendable
    /// The entry whose connection moves the local pane to the folder of its site once made: only the first time it is made.
    @ObservationIgnored private var movesLocalPane: ServerEntry?

    /// The files `ssh` looks up the keys of servers in, by a name the views can use without importing `Core`.
    public typealias KnownHosts = KnownHostsFiles

    /// Creates a window with no connection.
    ///
    /// - Parameters:
    ///   - askpassURL: The askpass helper, which `ssh` runs each time it has a question.
    ///   - sshURL: The `ssh` to read the configuration with and to launch.
    ///   - knownHosts: The files `ssh` looks up the keys of servers in.
    ///   - catalog: The servers of the whole app, and the folder of the copies of files being edited.
    ///   - opener: Opens a copy of a file of the server as asked, and tells whether it could.
    public convenience init(
        askpassURL: URL,
        sshURL: URL = SSHCommand.executableURL,
        knownHosts: KnownHostsFiles,
        catalog: ServerCatalog,
        opener: @escaping @MainActor (Opening) async -> Bool = { _ in false }
    ) {
        // A Mac app starts with 256 open files, and one large copy can keep about that many open: once, before any copy.
        OpenFileLimit.raise()
        self.init(
            askpassURL: askpassURL, sshURL: sshURL, knownHosts: knownHosts, localDirectory: LocalDirectory(), catalog: catalog,
            opener: opener
        )
    }

    /// Creates a window whose local pane lists this source, for the tests to give it one that does not answer, and whose
    /// connections send a saved secret without asking as `canSendUnasked` says, if it says anything.
    init(
        askpassURL: URL,
        sshURL: URL,
        knownHosts: KnownHostsFiles,
        localDirectory: any DirectorySource & Sendable,
        catalog: ServerCatalog,
        canSendUnasked: Bool? = nil,
        opener: @escaping @MainActor (Opening) async -> Bool = { _ in false }
    ) {
        self.localDirectory = localDirectory
        self.catalog = catalog
        picker = ServerPicker(catalog: catalog)
        localWorker = Worker(name: "local pane")
        remoteWorker = Worker(name: "remote pane")
        localSource = Confined(on: localWorker)
        local = PaneModel(worker: localWorker)
        remote = PaneModel(worker: remoteWorker)
        // The store of the catalog: one for the whole app.
        connection = ConnectionModel(
            askpassURL: askpassURL,
            sshURL: sshURL,
            knownHosts: knownHosts,
            secrets: catalog.secrets,
            canSendUnasked: canSendUnasked,
            pane: remote,
            logInterval: 0.1
        )
        localOperations = PaneOperations(pane: local, side: .local)
        remoteOperations = PaneOperations(pane: remote, side: .remote)
        remoteOperations.onLog = { [connection] line in
            connection.appendEvent(line)
        }
        transfers = TransferQueue(local: local, remote: remote, log: { [connection] line in
            connection.appendEvent(line)
        })
        openFiles = OpenFiles(
            store: catalog.editing,
            open: opener,
            log: { [connection] line in
                connection.appendEvent(line)
            },
            download: { [transfers, local, remote, connection] names, folder in
                Self.downloadToMac(names, from: folder, transfers: transfers, local: local, remote: remote, log: connection.appendEvent)
            }
        )
        openFiles.onCopiesChanged = { [catalog] in
            catalog.editsChanged()
        }
        connection.onConnected = { [transfers, openFiles] session, server in
            transfers.connected(session, server: TransferQueue.Server(account: server.account, jump: server.jump))
            openFiles.connected(session, server: server)
        }
        connection.onConnectionEnded = { [transfers, openFiles] in
            transfers.connectionLost()
            openFiles.connectionLost()
        }
        connection.onEstablished = { [weak self] entry, account in
            self?.established(entry, account: account)
        }
    }

    /// Connects to an entry in this window, or tells that it takes a new one: this one has a connection, being made, made or lost.
    ///
    /// The entry whose connection this window is making already, asked for again (a second Return), takes nothing more.
    /// Once made, the connection is noted among the recents, and the local pane goes to the folder of the site, if it has one.
    public func open(_ entry: ServerEntry) async -> Bool {
        // Refused before anything is touched: the entry whose connection is being made keeps its folder.
        guard connection.acceptsConnection else {
            switch connection.state {
            case .resolving, .connecting, .asking:
                return connection.entry == entry
            case .disconnected, .connected, .failed, .lost:
                return false
            }
        }
        movesLocalPane = entry
        return await connection.connect(to: entry)
    }

    /// What «Forget Password…» of the Connection menu forgets now, or `nil` for nothing: with a connection, the saved
    /// secrets it used or saved; without one, the saved password of the row chosen in the list.
    public var forgetRequest: ForgetRequest? {
        guard connection.acceptsConnection else {
            return connection.forgettable
        }
        return picker.selected.flatMap(catalog.forgetRequest(for:))
    }

    /// Forgets the saved secrets the person confirmed, on the worker of the keychain, and tells whether all of them went.
    public func forget(_ request: ForgetRequest) async -> Bool {
        let forgotten = await catalog.forget(request)
        if forgotten {
            connection.forgot(request)
        }
        return forgotten
    }

    private func established(_ entry: ServerEntry, account: ServerAccount) {
        let catalog = catalog
        Task { await catalog.noteConnected(entry, account: account) }
        // A connection made again leaves the local pane where the person took it.
        guard movesLocalPane == entry else {
            return
        }
        movesLocalPane = nil
        if let folder = entry.localFolder {
            let local = local
            Task { await local.go(toTyped: folder) }
        }
    }

    /// Lists a folder of this Mac in the local pane: the one given or, if there is none or it cannot be opened, the home directory.
    public func start(at path: FilePath? = nil) async {
        let source = localSource
        let directory = localDirectory
        _ = try? await localWorker.run { source.value = directory }
        await local.attach(source, at: path)
        if path != nil, local.path == nil {
            await local.attach(source, at: nil)
        }
    }

    // MARK: Copying

    /// Copies the rows with these names from the folder one pane shows into the folder the other shows, or into a folder row of it,
    /// when both panes are still where they were when the rows were chosen.
    ///
    /// Names that are no longer rows are left out; with none left, nothing is added and nothing is said.
    /// - Returns: Why nothing was added: a pane moved to another folder or connection, or the folder row is gone or is not a folder.
    @discardableResult
    public func copy(
        _ direction: TransferQueue.Direction,
        _ names: Set<FileName>,
        from source: PaneOperations.Place,
        to destination: PaneOperations.Place,
        into folder: FileName? = nil
    ) -> OperationFailure? {
        let upload = direction == .upload
        guard (upload ? localOperations : remoteOperations).place == source,
              (upload ? remoteOperations : localOperations).place == destination
        else {
            return .placeChanged
        }
        let target: FilePath
        switch Self.target(folder, of: upload ? remote : local, at: destination) {
        case .success(let path):
            target = path
        case .failure(let failure):
            return failure
        }
        let rows = (upload ? local : remote).items.filter { names.contains($0.name) }
        return add(direction, rows, from: source.directory, to: target)
    }

    /// Downloads the rows with these names of the remote pane into a folder of this Mac it was given, such as one the Finder chose,
    /// when the remote pane is still where it was when the rows were chosen.
    ///
    /// - Returns: Why nothing was added: the remote pane moved to another folder or connection.
    @discardableResult
    public func download(_ names: Set<FileName>, from source: PaneOperations.Place, toFolder folder: FilePath) -> OperationFailure? {
        guard remoteOperations.place == source else {
            return .placeChanged
        }
        return add(.download, remote.items.filter { names.contains($0.name) }, from: source.directory, to: folder)
    }

    /// Uploads files and folders of this Mac, given by their full paths, into the folder the remote pane shows or a folder row of it,
    /// when the remote pane is still where it was given; each folder they are in makes one item of the queue.
    ///
    /// What each path is decides whether a link given directly is followed, so it is looked at first, on the worker of the local pane.
    /// One that cannot be looked at goes as it is, and the copy tells why it failed.
    /// - Returns: Why nothing was added: the remote pane moved to another folder or connection, or the folder row is gone or is not a folder.
    @discardableResult
    public func upload(_ paths: [FilePath], to destination: PaneOperations.Place, into folder: FileName? = nil) async -> OperationFailure? {
        var grouped: [(folder: FilePath, names: [FileName])] = []
        for path in paths {
            guard let name = path.lastComponent else {
                continue
            }
            if let index = grouped.firstIndex(where: { $0.folder == path.parent }) {
                grouped[index].names.append(name)
            } else {
                grouped.append((path.parent, [name]))
            }
        }
        guard !grouped.isEmpty else {
            return nil
        }
        let groups = grouped
        let directory = localDirectory
        let rows = try? await localWorker.run {
            groups.map { group in
                group.names.map { name in
                    FileItem(name: name, attributes: (try? directory.linkAttributes(of: group.folder.appending(name))) ?? FileAttributes())
                }
            }
        }
        // Looking takes a while: the pane may have moved, or the connection gone, meanwhile.
        guard let rows, remoteOperations.place == destination else {
            return .placeChanged
        }
        let target: FilePath
        switch Self.target(folder, of: remote, at: destination) {
        case .success(let path):
            target = path
        case .failure(let failure):
            return failure
        }
        for (group, rows) in zip(groups, rows) {
            if let failure = add(.upload, rows, from: group.folder, to: target) {
                return failure
            }
        }
        return nil
    }

    // The folder a copy goes to: the one a pane shows, or a row of it that opens as a folder.
    private static func target(_ folder: FileName?, of pane: PaneModel, at place: PaneOperations.Place) -> Result<FilePath, OperationFailure> {
        guard let folder else {
            return .success(place.directory)
        }
        guard let row = pane.items.first(where: { $0.name == folder }) else {
            return .failure(.browse(.notFound))
        }
        guard row.opensAsDirectory else {
            return .failure(.browse(.notADirectory))
        }
        return .success(place.directory.appending(folder))
    }

    // Downloads files of a folder of the server that do not open into the folder the local pane shows, as a copy of the
    // queue; each goes as its row of the remote pane, if that pane still shows the folder, or else as LSTAT finds it.
    private static func downloadToMac(
        _ names: Set<FileName>, from folder: FilePath, transfers: TransferQueue, local: PaneModel, remote: PaneModel,
        log: @MainActor (String) -> Void
    ) {
        guard let target = local.path else {
            log("Downloaded nothing: the pane of this Mac shows no folder")
            return
        }
        let listed = remote.path == folder ? remote.items.filter { names.contains($0.name) } : []
        let unlisted = names.subtracting(listed.map(\.name)).sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        let rows = listed + unlisted.map { FileItem(name: $0, attributes: FileAttributes()) }
        if transfers.download(rows, from: folder, to: target) == nil {
            log("Downloaded nothing: not connected")
        }
    }

    private func add(_ direction: TransferQueue.Direction, _ rows: [FileItem], from source: FilePath, to target: FilePath) -> OperationFailure? {
        guard !rows.isEmpty else {
            return nil
        }
        let added = direction == .upload
            ? transfers.upload(rows, from: source, to: target)
            : transfers.download(rows, from: source, to: target)
        // Second barrier: the remote pane is where it was, so the connection it came from is there too.
        return added == nil ? .placeChanged : nil
    }

    /// Gives the connection up and ends both workers; it returns once `ssh` no longer exists.
    ///
    /// It does not wait for the local pane: a listing stuck on a disk that no longer answers
    /// would otherwise keep the window, and the app that is quitting, from ever closing.
    public func close() async {
        // The files open for editing stop what they do, waiting a few seconds at most for a server that does not answer;
        // then the copies of the queue end, as a lost connection ends them: their partial files stay, to go on from later.
        _ = await openFiles.stop(atMost: openFiles.closingTime)
        await transfers.close()
        await connection.disconnect()
        // With no connection, what the files open for editing still had running has ended: they let go of their copies, which stay.
        await openFiles.finishClosing()
        local.detach(keepingItems: false)
        remoteWorker.shutDown()
        let source = localSource
        let worker = localWorker
        Task {
            // The source is let go of on its own thread, whenever that thread is free again.
            _ = try? await worker.run { source.value = nil }
            worker.shutDown()
        }
    }
}
