// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import os

/// What the app is asked to open, and with what.
public enum Opening: Equatable, Sendable {
    /// The copy, in the editor the person chose.
    case editor(path: [UInt8])
    /// The copy, in a viewer of the system.
    case viewer(OpenRule.Viewer, path: [UInt8])
    /// The copy, in the app the person chose by hand with «Open With».
    case app(URL, path: [UInt8])
}

/// The files of the server open from one window: downloading, open, saving, uploading or holding changes.
///
/// Each row is a private copy (`EditCopy`) watched for saves (`EditWatch`). What blocks runs on a thread of its own for
/// each job, never on the main thread nor on the threads of `async` code. The jobs of one row run one after another;
/// those of different rows run at once, as many as the editing lane lets. A copy is removed only when the person takes
/// its row away and the copy is its base then, or when the person discards it; closing lets go of every copy.
@MainActor
@Observable
public final class OpenFiles {
    /// The most files open in one window.
    public static let mostOpen = 50

    /// A file open for editing.
    public struct Row: Identifiable, Equatable, Sendable {
        /// Names the row while it lives; a row being downloaded has no copy yet.
        public let id: String
        public let name: FileName
        /// Where it is on the server, as shown.
        public let folder: FilePath
        /// The account of the server it was opened from.
        public let account: ServerAccount
        public var state: State
        public var uploadsOnSave: Bool
        /// Whether the copy holds changes the server does not have, or an upload of them runs.
        public var hasChanges: Bool
        /// The folder REALPATH gave the file, which its saves upload to, when it is not `folder`; `nil` when it is.
        public var realFolder: FilePath?
    }

    /// Where a row stands.
    public enum State: Equatable, Sendable {
        /// Bytes downloaded so far, of the size the server gave, if it gave one.
        case downloading(UInt64, of: UInt64?)
        /// The copy is the file of the server, as uploaded last at this time, if ever.
        case open(uploaded: Date?)
        /// The editor has been writing for a while without a pause.
        case saving
        /// Bytes of the snapshot the server confirmed so far, of its size, once the upload knows it.
        case uploading(UInt64, of: UInt64?)
        /// The copy holds changes that are not uploaded, and why.
        case unsent(Reason)
        /// `file/<name>` is not in the copy.
        case missing
    }

    /// Why changes are not uploaded.
    public enum Reason: Equatable, Sendable {
        /// «Upload on Save» is off.
        case uploadOff
        /// There is no connection.
        case offline
        /// The connection is to another server: another account, or a key the person did not take.
        case otherServer
        /// A question about it waits, or was answered «Don't upload».
        case waitingAnswer
        /// The copy was left with changes by a window of before; it uploads only when the person says.
        case fromBefore
        /// The last upload failed.
        case failed(OperationFailure)
    }

    /// One question at a time, as the queue asks about conflicts.
    public enum Question: Equatable, Sendable {
        /// Many files, many bytes, or a size not known: open them? `nil` bytes when a size is not known.
        case confirmOpen(count: Int, bytes: UInt64?)
        /// Not opened, and why; offers «Download to Mac».
        case cannotOpen(FileName, OpenRule.Refusal)
        /// The server has more bytes than were shown: this many, if it said; offers to open it anyway and «Download to Mac».
        case tooLarge(FileName, size: UInt64?)
        /// Files of the server cannot be opened in this app now; offers «Download to Mac».
        case editingUnavailable(count: Int)
        /// This many files were not opened: the window has `mostOpen` open.
        case tooMany(notOpened: Int)
        /// The file of the server is not as it was when last downloaded or uploaded.
        case changedOnServer(FileName, mine: FileAttributes, theirs: FileAttributes)
        case goneFromServer(FileName)
        /// The file of the server is now a link or a folder: it is never uploaded over.
        case notAFile(FileName)
        /// An upload was cut, and the file of the server may be incomplete.
        case cutShort(FileName)
        /// The copy is empty and the file of the server was not.
        case emptied(FileName)
        /// The server, with the same account, presents another key than when this many files were opened; `keyKnown`
        /// is false when the connection learned no key of it.
        case otherKey(count: Int, keyKnown: Bool)
        /// Discard the changes of a file, or its upload under way.
        case discard(FileName)
        /// The file changed on the server since it was opened, and has this size now, if the server said; `unsent` says
        /// the copy holds changes, and then it is never downloaded over.
        case newerOnServer(FileName, unsent: Bool, size: UInt64?)
        /// Another window holds the copy of this file.
        case openElsewhere(FileName)
    }

    /// What the person answers.
    public enum Answer: Equatable, Sendable {
        /// Open, replace, create again, upload empty, upload again, take the key, discard, download the new one.
        case go
        /// «Don't upload», «Open my copy», cancel.
        case keep
        /// For `cannotOpen`, `tooLarge` and `editingUnavailable`.
        case downloadToMac
    }

    public private(set) var rows: [Row] = []
    public private(set) var question: Question?
    /// The row the question is about, when it is about one.
    public var questionRow: Row? { asked.first.flatMap { first in rows.first { Self.isAbout($0.id, first.context) } } }

    /// How many rows hold changes or upload them.
    public var unsentCount: Int {
        rows.count(where: \.hasChanges)
    }

    /// Whether files of the server can be opened: there is a folder for their copies.
    public var isAvailable: Bool {
        store != nil
    }

    /// Whether closing would cut a save short: an upload runs or is about to, an editor is saving, or a save was heard
    /// and its copy not looked at yet.
    public var hasSaveUnderway: Bool {
        rows.contains {
            if case .uploading = $0.state {
                return true
            }
            return $0.state == .saving
        } || entries.values.contains { !$0.ended && $0.heard > $0.looked }
    }

    /// Is told each time a copy is made, taken, changed, uploaded or let go of, so that the list of servers reads them again.
    @ObservationIgnored var onCopiesChanged: (@MainActor () -> Void)?

    /// Is told each change of a row, as it shows; for a test to count them.
    @ObservationIgnored var onRowChange: (@MainActor (Row) -> Void)?

    /// The most seconds closing waits for the jobs of the rows, with a server that does not answer; a test gives less.
    @ObservationIgnored var closingTime = TransferQueue.closingTime

    /// Makes the watch of a copy, with what it tells at the first change, once quiet and when saving goes on; a test gives one of its own.
    typealias WatchMaker = @MainActor (
        EditCopy, @escaping @Sendable () -> Void, @escaping @Sendable () -> Void, @escaping @Sendable () -> Void
    ) -> EditWatch

    @ObservationIgnored private let store: EditStore?
    @ObservationIgnored private let openInApp: @MainActor (Opening) async -> Bool
    @ObservationIgnored private let log: @MainActor (String) -> Void
    @ObservationIgnored private let downloadToMac: @MainActor (Set<FileName>, FilePath) -> Void
    @ObservationIgnored private let makeWatch: WatchMaker
    @ObservationIgnored private var entries: [String: Entry] = [:]
    @ObservationIgnored private var asked: [(question: Question, context: Context)] = []
    @ObservationIgnored private var session: SFTPSession?
    @ObservationIgnored private var server: ServerIdentity?
    // Counts connections made and lost, so that what was started for one is not taken by another.
    @ObservationIgnored private var connection = 0
    @ObservationIgnored private var lastID = 0
    /// Closing began: nothing more starts.
    @ObservationIgnored private var closed = false
    /// Closing ended: every copy was let go of.
    @ObservationIgnored private var finished = false

    /// The files open in the windows of the app, by folder of copies, server and real path, and how many rows of each
    /// window hold each: «already open» is of the whole app. Behind a lock, so that a list let go of without closing
    /// takes its own away.
    private nonisolated static let claims = OSAllocatedUnfairLock<[Claim: [ObjectIdentifier: Int]]>(initialState: [:])

    /// Creates the list of a window, with no connection and no rows.
    ///
    /// - Parameters:
    ///   - store: The folder of the copies; `nil` means editing is unavailable.
    ///   - open: The app's: opens a copy as asked, and tells whether it could.
    ///   - log: Writes a line to the log of the window.
    ///   - download: Downloads files of a folder of the server to this Mac, as a copy of the queue.
    public convenience init(
        store: EditStore?,
        open: @escaping @MainActor (Opening) async -> Bool,
        log: @escaping @MainActor (String) -> Void,
        download: @escaping @MainActor (Set<FileName>, FilePath) -> Void
    ) {
        self.init(store: store, open: open, log: log, download: download) { copy, onChange, onQuiet, onBusy in
            EditWatch(copy, onChange: onChange, onQuiet: onQuiet, onBusy: onBusy)
        }
    }

    /// Creates the list with the watches this function makes.
    init(
        store: EditStore?,
        open: @escaping @MainActor (Opening) async -> Bool,
        log: @escaping @MainActor (String) -> Void,
        download: @escaping @MainActor (Set<FileName>, FilePath) -> Void,
        makeWatch: @escaping WatchMaker
    ) {
        self.store = store
        openInApp = open
        self.log = log
        downloadToMac = download
        self.makeWatch = makeWatch
    }

    deinit {
        let holder = ObjectIdentifier(self)
        Self.claims.withLock { claims in
            for (claim, holders) in claims where holders[holder] != nil {
                claims[claim]?[holder] = nil
                if claims[claim]?.isEmpty == true {
                    claims[claim] = nil
                }
            }
        }
    }

    // MARK: - Opening

    /// Opens files of a folder of the server: each is downloaded to a copy of its own and opened, or, if it is open
    /// already, its copy is opened; it returns once each was opened, refused or asked about.
    ///
    /// - Parameters:
    ///   - sizes: The sizes the rows showed; one that is missing or `nil` counts as not known.
    ///   - app: The app chosen by hand with «Open With», or `nil` for the editor or the viewer of each file.
    public func open(_ names: Set<FileName>, in folder: FilePath, sizes: [FileName: UInt64?], with app: URL?) async {
        guard !closed, !names.isEmpty else {
            return
        }
        let sorted = names.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        guard store != nil else {
            log("Did not open \(Self.files(sorted.count)): editing files of the server is unavailable")
            ask(.editingUnavailable(count: sorted.count), .downloadToMac(Set(sorted), folder: folder))
            return
        }
        var fresh: [FileName] = []
        var again: [Entry] = []
        for name in sorted {
            if let entry = entries.values.first(where: { isRow($0, of: name, in: folder) }) {
                again.append(entry)
            } else {
                fresh.append(name)
            }
        }
        for entry in again {
            await openAgain(entry, with: app)
        }
        guard !fresh.isEmpty else {
            return
        }
        guard session != nil, server != nil else {
            log("Did not open \(Self.files(fresh.count)): not connected")
            return
        }
        let room = max(0, Self.mostOpen - entries.count)
        if fresh.count > room {
            sayTooMany(fresh.count - room)
            fresh = Array(fresh.prefix(room))
        }
        guard !fresh.isEmpty else {
            return
        }
        let shownSizes = fresh.map { sizes[$0] ?? nil }
        if OpenRule.mustAsk(sizes: shownSizes) {
            ask(.confirmOpen(count: fresh.count, bytes: Self.total(shownSizes)), .open(fresh, folder: folder, sizes: sizes, app: app))
            return
        }
        await start(fresh, in: folder, sizes: sizes, with: app)
    }

    // Tells whether a row is the file of this name in this folder, as shown, of the account of the connection there is.
    private func isRow(_ entry: Entry, of name: FileName, in folder: FilePath) -> Bool {
        guard !entry.ended, entry.name == name, entry.folder == folder else {
            return false
        }
        return server.map(entry.server.sameAccount(as:)) ?? true
    }

    // Downloads each file to a new copy, all at once, and opens those that were downloaded, one after another.
    private func start(_ names: [FileName], in folder: FilePath, sizes: [FileName: UInt64?], with app: URL?) async {
        guard !closed, let server, session != nil else {
            return
        }
        var started: [(entry: Entry, task: Task<After?, Never>)] = []
        var refused = 0
        for name in names {
            guard entries.count < Self.mostOpen else {
                refused += 1
                continue
            }
            let size = sizes[name] ?? nil
            let entry = Entry(id: newID(), name: name, folder: folder, server: server, phase: .downloading(0, of: size))
            add(entry)
            // What the row showed, or what was accepted for a size not known.
            let limit = size ?? OpenRule.askAboveBytes
            started.append((entry, queue(entry) { await self.download(entry, limit: limit) }))
        }
        if refused > 0 {
            sayTooMany(refused)
        }
        for (entry, task) in started {
            await after(task.value, entry, with: app)
        }
    }

    private func sayTooMany(_ count: Int) {
        log("Did not open \(Self.files(count)): \(Self.mostOpen) files are open in this window")
        ask(.tooMany(notOpened: count), .none)
    }

    // What follows a download.
    private enum After: Sendable {
        /// Opens the row in its app.
        case present
        /// Opens another row of the same file.
        case openAgain(String)
        case nothing
    }

    private func after(_ after: After?, _ entry: Entry, with app: URL?) async {
        switch after {
        case .present?:
            await present(entry, with: app)
        case .openAgain(let other)?:
            if let other = entries[other] {
                await openAgain(other, with: app)
            }
        case .nothing?, nil:
            break
        }
    }

    // Downloads a row's file to a new copy, and tells what follows.
    private func download(_ entry: Entry, limit: UInt64) async -> After {
        guard let session, let server, let store else {
            drop(entry)
            return .nothing
        }
        let control = CopyControl()
        entry.control = control
        let (id, name, folder) = (entry.id, entry.name, entry.folder)
        let delivery = downloadProgress(row: id)
        let opened = await Self.blocking {
            EditRun.download(
                name: name, in: folder, session: session, server: server, store: store, byteLimit: limit, control: control,
                progress: { delivery.add([$0]) }
            )
        }
        delivery.flush()
        entry.control = nil
        guard case .opened(let copy, let viewer) = opened else {
            drop(entry)
            refused(name, in: folder, opened, limit: limit)
            return .nothing
        }
        guard !entry.ended else {
            await Self.blocking { Self.discard(copy) }
            return .nothing
        }
        let claim = Claim(copy.record, in: store)
        switch claimed(claim) {
        case .elsewhere:
            await Self.blocking { Self.discard(copy) }
            drop(entry)
            log("Did not open \(Self.shown(name)): it is open in another window")
            ask(.openElsewhere(name), .none)
            return .nothing
        case .here(let other):
            // The same file by another path: its copy was downloaded first.
            await Self.blocking { Self.discard(copy) }
            drop(entry)
            return .openAgain(other)
        case .free:
            break
        }
        take(claim, for: entry)
        entry.copy = copy
        entry.viewer = viewer
        entry.server = copy.record.server
        entry.phase = .idle
        if !copy.record.uploadsOnSave {
            // What a viewer opens is born with its upload off.
            entry.uploadsOnSave = false
        } else if !entry.uploadsOnSave {
            setUploads(false, entry)
        }
        watch(entry)
        let real = FilePath(absolute: copy.record.remotePath) ?? folder.appending(name)
        log("Downloaded \(LogText.quoted(real.displayText)) to a private copy (\(Self.bytes(copy.record.remote.size)))")
        if real != folder.appending(name) {
            log("REALPATH took \(LogText.quoted(folder.appending(name).displayText)) to \(LogText.quoted(real.displayText))")
        }
        show(entry)
        changed()
        return .present
    }

    // Says why a download opened nothing, and asks what to do where something can be done.
    private func refused(_ name: FileName, in folder: FilePath, _ opened: EditRun.Opened, limit: UInt64) {
        switch opened {
        case .opened:
            break
        case .refused(let refusal):
            log("Did not open \(Self.shown(name)): \(Self.text(of: refusal))")
            ask(.cannotOpen(name, refusal), .downloadToMac([name], folder: folder))
        case .tooLarge(let size):
            log("Did not open \(Self.shown(name)): the server has more than the \(Self.bytes(limit)) shown")
            ask(.tooLarge(name, size: size), .larger(name, folder: folder, size: size))
        case .notQuarantined:
            log("Did not open \(Self.shown(name)): its copy could not be marked with the quarantine of macOS")
        case .stopped:
            log("Stopped downloading \(Self.shown(name))")
        case .failed(let failure):
            log("Could not download \(Self.shown(name)): \(PaneOperations.logText(failure))")
        }
    }

    private func downloaded(_ bytes: UInt64, row id: String) {
        guard let entry = entries[id], case .downloading(_, let size) = entry.phase else {
            return
        }
        entry.phase = .downloading(bytes, of: size)
        show(entry)
    }

    // Hands the bytes a download has so far to the main thread, a batch at most every tenth of a second, of which only
    // the last counts: a server that answers each read with a byte does not flood the window.
    private func downloadProgress(row id: String) -> BatchDelivery<UInt64> {
        BatchDelivery { [weak self] batch in
            if let bytes = batch.last {
                self?.downloaded(bytes, row: id)
            }
        }
    }

    // Opens a row's copy in its app, or in the one chosen by hand, and says so.
    private func present(_ entry: Entry, with app: URL?) async {
        guard let copy = entry.copy, !entry.ended else {
            return
        }
        let path = copy.filePath
        let opening: Opening
        let how: String
        if let app {
            opening = .app(app, path: path)
            how = "with " + LogText.quoted(String(displaying: Array(app.path.utf8)))
        } else if let viewer = entry.viewer {
            opening = .viewer(viewer, path: path)
            how = viewer == .preview ? "with Preview" : "with QuickTime Player"
        } else {
            opening = .editor(path: path)
            how = "in the editor"
        }
        if await openInApp(opening) {
            log("Opened \(Self.shown(entry.name)) \(how)")
        } else {
            log("Could not open \(Self.shown(entry.name)) \(how)")
        }
    }

    // Opens the copy of a row asked for again from the pane; asks first when the file changed on the server since.
    private func openAgain(_ entry: Entry, with app: URL?) async {
        // One still downloading opens once downloaded.
        guard let copy = entry.copy, !entry.ended else {
            return
        }
        guard let session, let server, entry.server.sameAccount(as: server) else {
            await present(entry, with: app)
            return
        }
        let (path, recorded) = (copy.record.remotePath, copy.record.remote)
        let found = await Self.blocking { try? session.attributes(of: path, priority: .editing) }
        guard !entry.ended else {
            return
        }
        if let found, !Self.same(found, recorded) {
            log("\(Self.shown(entry.name)) changed on the server since it was opened; asking")
            ask(.newerOnServer(entry.name, unsent: entry.holdsChanges, size: found.size), .newer(row: entry.id, size: found.size, app: app))
            return
        }
        await present(entry, with: app)
    }

    // Downloads the file of a row again, as the person asked, in place of a copy with no changes; one saved meanwhile stays.
    private func downloadAgain(_ entry: Entry, limit: UInt64) async -> After {
        guard let session, let server, let store, let old = entry.copy else {
            return .present
        }
        guard !entry.holdsChanges, entry.phase != .uploading, await Self.blocking({ Self.isBase(old) }) else {
            log("Kept the copy of \(Self.shown(entry.name)): it holds changes")
            return .present
        }
        let control = CopyControl()
        entry.control = control
        entry.phase = .downloading(0, of: limit)
        show(entry)
        let (id, name, folder) = (entry.id, entry.name, entry.folder)
        let delivery = downloadProgress(row: id)
        let opened = await Self.blocking {
            EditRun.download(
                name: name, in: folder, session: session, server: server, store: store, byteLimit: limit, control: control,
                progress: { delivery.add([$0]) }
            )
        }
        delivery.flush()
        entry.control = nil
        guard !entry.ended else {
            if case .opened(let copy, _) = opened {
                await Self.blocking { Self.discard(copy) }
            }
            return .nothing
        }
        entry.phase = .idle
        guard case .opened(let copy, let viewer) = opened else {
            show(entry)
            refused(name, in: folder, opened, limit: limit)
            return .nothing
        }
        // The old copy goes only if it is still its base, with its watch cancelled first; otherwise the new one goes.
        entry.watch?.cancel()
        entry.watch = nil
        let swapped = await Self.blocking { () -> Bool in
            guard Self.isBase(old), (try? old.remove()) != nil else {
                Self.discard(copy)
                return false
            }
            return true
        }
        if swapped {
            release(claimOf: entry)
            take(Claim(copy.record, in: store), for: entry)
            entry.copy = copy
            entry.viewer = viewer
            entry.server = copy.record.server
            entry.hasChanges = false
            entry.failure = nil
            // What the old copy's watch heard is gone with it; the new copy keeps the switch of the row.
            entry.looked = entry.heard
            if copy.record.uploadsOnSave != entry.uploadsOnSave {
                setUploads(entry.uploadsOnSave, entry)
            }
            log("Downloaded \(LogText.quoted(FilePath(absolute: copy.record.remotePath)?.displayText ?? "")) again (\(Self.bytes(copy.record.remote.size)))")
        } else {
            log("Kept the copy of \(Self.shown(name)): it was saved meanwhile")
        }
        watch(entry)
        if !swapped {
            requestLook(entry)
        }
        show(entry)
        changed()
        return .present
    }

    // MARK: - Saving and uploading

    // Watches a row's copy; what it tells goes to the main thread without waiting for it.
    private func watch(_ entry: Entry) {
        guard let copy = entry.copy, entry.watch == nil, !entry.ended else {
            return
        }
        let id = entry.id
        // None of these waits for the main thread: cancelling waits for a call under way, and the main thread cancels.
        entry.watch = makeWatch(copy, { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.mayHaveChanged(row: id)
                }
            }
        }, { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.heard(row: id)
                }
            }
        }, { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.stillSaving(row: id)
                }
            }
        })
    }

    // The first change of a save: until the look after it, the row may hold what the server does not have.
    private func mayHaveChanged(row id: String) {
        guard let entry = entries[id], !entry.ended else {
            return
        }
        entry.heard += 1
    }

    private func heard(row id: String) {
        guard let entry = entries[id], !entry.ended else {
            return
        }
        requestLook(entry)
    }

    private func stillSaving(row id: String) {
        guard let entry = entries[id], !entry.ended, entry.phase == .idle else {
            return
        }
        entry.phase = .saving
        show(entry)
    }

    // Has the copy looked at after what runs now; looks asked for meanwhile make one, so the last save always gets looked at.
    private func requestLook(_ entry: Entry) {
        guard !entry.lookQueued, !entry.ended else {
            return
        }
        entry.lookQueued = true
        _ = queue(entry) {
            entry.lookQueued = false
            await self.look(entry)
        }
    }

    // Takes a snapshot of the copy, tells whether it holds changes, and uploads them if they may go.
    private func look(_ entry: Entry) async {
        guard let copy = entry.copy else {
            return
        }
        let heard = entry.heard
        let watchedSince = entry.watchedSince
        let (looked, touched) = await Self.blocking { (Self.look(at: copy), watchedSince == nil ? nil : try? copy.lastTouched()) }
        guard !entry.ended else {
            return
        }
        if entry.phase == .saving || entry.phase == .missing {
            entry.phase = .idle
        }
        let had = entry.hasChanges
        var settled = true
        switch looked {
        case .changes:
            entry.hasChanges = true
            // A look that works leaves behind what an earlier one, or an upload, could not do: the row says why it waits now.
            entry.failure = nil
            if let watchedSince, touched.map({ $0 < watchedSince }) ?? true {
                // Saved after the copy was compared and before it was watched: by an editor of before, so the person decides.
                entry.fromBefore = true
            }
        case .same:
            entry.hasChanges = false
            entry.failure = nil
        case .missing:
            entry.phase = .missing
        case .unsettled:
            // It changed while it was copied: the watch tells again once it is quiet.
            settled = false
        case .uploadPending:
            // The snapshot of an upload that began goes first; the file is looked at once it is uploaded.
            entry.hasChanges = true
            entry.lookAfterUpload = true
        case .failed(let failure):
            // A save that could not be looked at may hold anything: it counts as changes, and nothing goes until a look works.
            entry.hasChanges = true
            entry.failure = failure
            log("Could not look at the copy of \(Self.shown(entry.name)): \(PaneOperations.logText(failure))")
        }
        if settled {
            entry.looked = max(entry.looked, heard)
            entry.watchedSince = nil
        }
        if had != entry.hasChanges {
            changed()
        }
        if entry.phase == .missing {
            show(entry)
            return
        }
        if case .failed = looked {
            entry.forceUpload = false
            show(entry)
            return
        }
        await uploadIfAllowed(entry)
    }

    // What a look at a copy found.
    private enum Looked: Sendable {
        case changes, same, missing, unsettled, uploadPending
        case failed(OperationFailure)
    }

    private nonisolated static func look(at copy: EditCopy) -> Looked {
        do {
            switch try copy.snapshot() {
            case .taken:
                guard try copy.outgoingDiffers() else {
                    try copy.removeOutgoing()
                    return .same
                }
                return .changes
            case .missing, .notRegularFile:
                return .missing
            case .changedWhileCopying:
                return .unsettled
            case .uploadPending:
                return .uploadPending
            }
        } catch {
            return .failed(OperationFailure(error))
        }
    }

    // Uploads what the copy holds when it may go: by itself, or because the person asked; otherwise it says why it waits.
    private func uploadIfAllowed(_ entry: Entry) async {
        let forced = entry.forceUpload
        guard entry.holdsChanges, entry.copy != nil, let server, session != nil,
              forced || (!entry.fromBefore && !entry.awaitingAnswer && entry.uploadsOnSave && !isAskedToDiscard(entry.id)),
              entry.server.sameAccount(as: server)
        else {
            entry.forceUpload = false
            show(entry)
            return
        }
        guard entry.server.sameServer(as: server) || entry.keyTaken else {
            // The same account with another key, or none known: nothing goes without asking.
            if forced || !entry.keyDeclined {
                askAboutKey(entry)
            }
            show(entry)
            return
        }
        await upload(entry, how: .asRecorded, allowEmpty: false, connection: connection)
    }

    // Tells whether the connection is still the one `made` counts, and its server the row's: the same account and jump,
    // and the same key or one the person took in this connection.
    private func isServer(of entry: Entry, connection made: Int) -> Bool {
        guard made == connection, session != nil, let server else {
            return false
        }
        return entry.server.sameAccount(as: server) && (entry.server.sameServer(as: server) || entry.keyTaken)
    }

    // Uploads the snapshot of a row, if the connection is still the one `made` counts and goes to the row's server, and
    // says what came of it.
    private func upload(_ entry: Entry, how: EditRun.How, allowEmpty: Bool, connection made: Int) async {
        guard let copy = entry.copy, let session, !entry.ended else {
            show(entry)
            return
        }
        guard isServer(of: entry, connection: made) else {
            log("Did not upload \(Self.shown(entry.name)): the connection is not the one it was asked for")
            entry.forceUpload = false
            show(entry)
            return
        }
        entry.forceUpload = false
        entry.failure = nil
        entry.phase = .uploading
        entry.sent = (0, nil)
        show(entry)
        let control = CopyControl()
        entry.control = control
        let id = entry.id
        let delivery = BatchDelivery<(UInt64, UInt64?)> { [weak self] batch in
            if let last = batch.last {
                self?.sent(last.0, of: last.1, row: id)
            }
        }
        let uploaded = await Self.blocking {
            EditRun.upload(copy, session: session, how: how, allowEmpty: allowEmpty, control: control) { done, size in
                delivery.add([(done, size)])
            }
        }
        delivery.flush()
        entry.control = nil
        guard !entry.ended else {
            return
        }
        entry.phase = .idle
        let name = entry.name
        switch uploaded {
        case .uploaded(let attributes, let placed):
            uploadEnded(entry)
            let path = FilePath(absolute: copy.record.remotePath)?.displayText ?? ""
            log("Uploaded \(Self.shown(name)) to \(LogText.quoted(path)) (\(Self.bytes(attributes.size)), \(Self.text(of: placed)))")
        case .nothingToUpload:
            uploadEnded(entry)
        case .changedOnServer(let found):
            askAboutUpload(entry, "it changed on the server since it was downloaded or uploaded",
                           .changedOnServer(name, mine: copy.record.remote, theirs: found), Retry(how: .replaceAnyway(found)), made)
        case .goneFromServer:
            askAboutUpload(entry, "it is not on the server any more", .goneFromServer(name), Retry(how: .createAgain), made)
        case .notAFile:
            askAboutUpload(entry, "it is a link or a folder on the server now", .notAFile(name), nil, made)
        case .emptied:
            askAboutUpload(entry, "the copy is empty and the file of the server was not", .emptied(name),
                           Retry(how: .asRecorded, allowEmpty: true), made)
        case .cutShort(let found):
            askAboutUpload(entry, "an upload of it was cut, and the file of the server may be incomplete", .cutShort(name),
                           Retry(how: found.map { .replaceAnyway($0) } ?? .createAgain), made)
        case .stopped:
            break
        case .failed(let failure):
            entry.failure = failure
            log("Could not upload \(Self.shown(name)): \(PaneOperations.logText(failure))")
        }
        show(entry)
        changed()
    }

    private func sent(_ bytes: UInt64, of size: UInt64?, row id: String) {
        guard let entry = entries[id], entry.phase == .uploading else {
            return
        }
        entry.sent = (bytes, size)
        show(entry)
    }

    private func uploadEnded(_ entry: Entry) {
        entry.hasChanges = false
        entry.fromBefore = false
        entry.awaitingAnswer = false
        if entry.lookAfterUpload {
            entry.lookAfterUpload = false
            requestLook(entry)
        }
    }

    // Asks about an upload that did not go, for the connection `made` counts; once that connection has ended, the next
    // one uploads again, and asks again if it has to.
    private func askAboutUpload(_ entry: Entry, _ why: String, _ question: Question, _ retry: Retry?, _ made: Int) {
        guard made == connection else {
            return
        }
        entry.awaitingAnswer = true
        log("Did not upload \(Self.shown(entry.name)): \(why); asking")
        ask(question, .upload(row: entry.id, go: retry, connection: made))
    }

    // Asks whether the server, with the same account and another key, is the one the copies were opened from.
    private func askAboutKey(_ entry: Entry) {
        guard !entry.awaitingKey else {
            return
        }
        entry.awaitingKey = true
        let index = asked.firstIndex {
            if case .otherKey(_, let made) = $0.context, made == connection {
                return true
            }
            return false
        }
        let keyKnown = server?.hostKey != nil
        if let index, case .otherKey(let rows, let made) = asked[index].context {
            asked[index] = (.otherKey(count: rows.count + 1, keyKnown: keyKnown), .otherKey(rows: rows + [entry.id], connection: made))
            question = asked.first?.question
            return
        }
        log(keyKnown
            ? "The server presents another key than when \(Self.shown(entry.name)) was opened; asking before uploading"
            : "The connection learned no key of the server of \(Self.shown(entry.name)); asking before uploading")
        ask(.otherKey(count: 1, keyKnown: keyKnown), .otherKey(rows: [entry.id], connection: connection))
    }

    // Puts the key of the connection in the record of a row whose server the person took for the same.
    private func takeKey(of server: ServerIdentity, for entry: Entry) async {
        guard let copy = entry.copy else {
            return
        }
        // A key not known never takes the place of one that is.
        guard server.hostKey != nil else {
            return
        }
        var changed = copy.record
        changed.server = server
        let record = changed
        let saved = await Self.blocking { (try? copy.save(record)) != nil }
        guard saved else {
            log("Could not write the record of \(Self.shown(entry.name))")
            return
        }
        entry.server = server
    }

    // MARK: - What the person does

    /// Answers the question on screen; it does nothing if there is none.
    public func answer(_ answer: Answer) {
        guard !asked.isEmpty else {
            return
        }
        let context = asked.removeFirst().context
        question = asked.first?.question
        switch context {
        case .none:
            break
        case .open(let names, let folder, let sizes, let app):
            if answer == .go {
                Task {
                    await self.start(names, in: folder, sizes: sizes, with: app)
                }
            }
        case .downloadToMac(let names, let folder):
            if answer == .downloadToMac {
                downloadToMac(names, folder)
            }
        case .larger(let name, let folder, let size):
            switch answer {
            case .go:
                // Only to the size the server gave; one it did not give is not offered.
                if let size {
                    Task {
                        await self.start([name], in: folder, sizes: [name: size], with: nil)
                    }
                }
            case .downloadToMac:
                downloadToMac([name], folder)
            case .keep:
                break
            }
        case .upload(let id, let retry, let made):
            guard let entry = entries[id], !entry.ended else {
                return
            }
            if answer == .go, let retry {
                entry.awaitingAnswer = false
                guard made == connection else {
                    log("Did not upload \(Self.shown(entry.name)): the connection it was asked about has ended")
                    show(entry)
                    return
                }
                // Checked again when it runs: the connection may change before then.
                _ = queue(entry) { await self.upload(entry, how: retry.how, allowEmpty: retry.allowEmpty, connection: made) }
            } else {
                // «Don't upload»: no question waits any more; its upload goes off, and it waits for the person.
                log("Did not upload \(Self.shown(entry.name)), as answered")
                entry.awaitingAnswer = false
                setUploads(false, entry)
            }
        case .otherKey(let ids, let made):
            for id in ids {
                guard let entry = entries[id], !entry.ended else {
                    continue
                }
                entry.awaitingKey = false
                if answer == .go, made == connection, let server {
                    log("Took the key the server presents now for \(Self.shown(entry.name))")
                    // Also when it knows none: the person said this is the server, for this connection.
                    entry.keyTaken = true
                    _ = queue(entry) {
                        guard made == self.connection else {
                            return
                        }
                        await self.takeKey(of: server, for: entry)
                        entry.forceUpload = true
                        await self.uploadIfAllowed(entry)
                    }
                } else {
                    entry.keyDeclined = true
                    entry.forceUpload = false
                    show(entry)
                }
            }
        case .discard(let id):
            guard let entry = entries[id], !entry.ended else {
                return
            }
            if answer == .go {
                discard(entry)
            } else {
                // Kept: what it holds goes as any save would.
                _ = queue(entry) { await self.uploadIfAllowed(entry) }
            }
        case .newer(let id, let size, let app):
            guard let entry = entries[id], !entry.ended else {
                return
            }
            // Never over changes: `downloadAgain` looks at the copy then, and keeps one that holds changes.
            if answer == .go {
                // A size the person did not see in a question is never the limit of what is downloaded.
                if !entry.holdsChanges, OpenRule.mustAsk(sizes: [size]) {
                    log("Did not download \(Self.shown(entry.name)) again: the server has \(Self.bytes(size)); asking")
                    ask(.tooLarge(entry.name, size: size), .newerTooLarge(row: id, size: size, app: app))
                    return
                }
                downloadAgain(entry, limit: size ?? OpenRule.askAboveBytes, with: app)
            } else {
                Task {
                    await self.present(entry, with: app)
                }
            }
        case .newerTooLarge(let id, let size, let app):
            guard let entry = entries[id], !entry.ended else {
                return
            }
            switch answer {
            case .go:
                // Only to the size the question showed; one the server did not give is not offered.
                if let size {
                    downloadAgain(entry, limit: size, with: app)
                }
            case .downloadToMac:
                downloadToMac([entry.name], entry.folder)
            case .keep:
                break
            }
        }
    }

    // Downloads the file of a row again behind its other jobs, and opens what comes of it.
    private func downloadAgain(_ entry: Entry, limit: UInt64, with app: URL?) {
        let task = queue(entry) { await self.downloadAgain(entry, limit: limit) }
        Task {
            await self.after(task.value, entry, with: app)
        }
    }

    /// Turns «Upload on Save» of a row on or off; it is kept in the record of its copy. Turning it on uploads what it holds.
    public func setUploadsOnSave(_ on: Bool, row id: Row.ID) {
        guard let entry = entries[id], !entry.ended else {
            return
        }
        setUploads(on, entry)
        if on, !hasQuestion(about: id) {
            entry.awaitingAnswer = false
            _ = queue(entry) { await self.uploadIfAllowed(entry) }
        }
    }

    private func setUploads(_ on: Bool, _ entry: Entry) {
        entry.uploadsOnSave = on
        show(entry)
        _ = queue(entry) {
            guard let copy = entry.copy, copy.record.uploadsOnSave != on else {
                return
            }
            var changed = copy.record
            changed.uploadsOnSave = on
            let record = changed
            let saved = await Self.blocking { (try? copy.save(record)) != nil }
            if !saved {
                self.log("Could not write the record of \(Self.shown(entry.name))")
            }
        }
    }

    /// Looks at a row's copy and uploads what it holds, with the checks of every upload, whatever «Upload on Save» says.
    public func uploadNow(_ id: Row.ID) {
        guard let entry = entries[id], !entry.ended, entry.copy != nil, !hasQuestion(about: id) else {
            return
        }
        entry.forceUpload = true
        entry.awaitingAnswer = false
        requestLook(entry)
    }

    /// Opens a row's copy again in its app.
    public func reopen(_ id: Row.ID) {
        guard let entry = entries[id], entry.copy != nil else {
            return
        }
        Task {
            await self.present(entry, with: nil)
        }
    }

    /// The path of a row's copy, for «Show in Finder»; `nil` while it downloads.
    public func path(of id: Row.ID) -> [UInt8]? {
        entries[id]?.copy?.filePath
    }

    /// Takes a row away: stops what runs, stops watching and removes its copy. With changes, or an upload under way, it asks first.
    public func remove(_ id: Row.ID) {
        guard let entry = entries[id], !entry.ended else {
            return
        }
        guard let copy = entry.copy else {
            // Still downloading: it ends as stopped, and its copy goes.
            entry.control?.stop()
            drop(entry)
            return
        }
        guard !entry.holdsChanges, entry.phase != .uploading else {
            if !hasQuestion(about: id) {
                ask(.discard(entry.name), .discard(row: id))
            }
            return
        }
        entry.control?.stop()
        // No change known: it goes if the copy is its base when looked at, with its watch cancelled first.
        entry.watch?.cancel()
        entry.watch = nil
        _ = queue(entry) {
            let removed = await Self.blocking { () -> Removal in
                guard Self.isBase(copy) else {
                    return .changed
                }
                return (try? copy.remove()) != nil ? .removed : .failed
            }
            switch removed {
            case .removed:
                self.drop(entry)
                self.changed()
            case .changed:
                // Saved and not looked at yet: it is looked at as any save, and the person decides.
                self.watch(entry)
                self.requestLook(entry)
                self.ask(.discard(entry.name), .discard(row: entry.id))
            case .failed:
                // Removing lets go of the copy also when it fails, so the row has nothing to watch or upload from: it
                // goes, and the copy stays in the folder of copies, for the sweep or, with a save made meanwhile, to
                // come back as one from before.
                self.log("Could not remove the copy of \(Self.shown(entry.name)): it stays in the folder of copies")
                self.drop(entry)
                self.changed()
            }
        }
    }

    private enum Removal: Sendable {
        case removed, changed, failed
    }

    // Removes a row and its copy, changes and all: what runs stops and ends first, then the watch, then the temporary
    // file of an upload that was cut, then the copy.
    private func discard(_ entry: Entry) {
        let running = entry.tail
        entry.control?.stop()
        drop(entry)
        let (watch, copy) = (entry.watch, entry.copy)
        entry.watch = nil
        log("Discarded the copy of \(Self.shown(entry.name))")
        Task {
            await running?.value
            watch?.cancel()
            if let copy {
                await self.removeTemporary(of: copy, for: entry)
                await Self.blocking { Self.discard(copy) }
            }
            self.changed()
        }
    }

    // Removes the temporary file an upload that was cut may have left on the server, while its copy can still name it:
    // only through a connection to the server of the row, and waiting no longer than closing does. Otherwise, or if it
    // fails, the log names it.
    private func removeTemporary(of copy: EditCopy, for entry: Entry) async {
        guard case .uploading = copy.record.state, let temporary = await Self.blocking({ EditRun.temporary(of: copy) }) else {
            return
        }
        let path = temporary.folder.appending(temporary.name)
        if let session, isServer(of: entry, connection: connection),
           await Self.blocking(atMost: closingTime, { EditRun.removeTemporary(path, session: session) }) == true {
            return
        }
        log("The temporary file \(Self.shown(temporary.name)) of an upload of \(Self.shown(entry.name)) that was cut may be left in "
            + "\(LogText.quoted(temporary.folder.displayText)) on the server")
    }

    // MARK: - The connection

    /// Takes the session of a connection made: what may go uploads, the same account with another key asks first, and
    /// the copies the windows of before left loose for this account come back as rows.
    func connected(_ session: SFTPSession, server: ServerIdentity) {
        guard !closed else {
            return
        }
        self.session = session
        self.server = server
        connection += 1
        for entry in entries.values where !entry.ended {
            entry.keyDeclined = false
            entry.keyTaken = false
            entry.failure = nil
            if entry.copy != nil {
                _ = queue(entry) { await self.uploadIfAllowed(entry) }
            }
        }
        gatherLoose(of: server)
    }

    /// Takes the end of the connection: what runs stops, questions about the server go, and rows with changes wait for one.
    ///
    /// Copies are still watched, and none is removed.
    func connectionLost() {
        guard !closed else {
            return
        }
        session = nil
        connection += 1
        for (_, context) in asked {
            switch context {
            case .upload(let id, _, _):
                entries[id]?.awaitingAnswer = false
            case .otherKey(let ids, _):
                ids.forEach { entries[$0]?.awaitingKey = false }
            default:
                break
            }
        }
        asked.removeAll {
            if case .discard = $0.context {
                return false
            }
            return true
        }
        question = asked.first?.question
        for entry in entries.values {
            entry.control?.stop()
            show(entry)
        }
    }

    // Takes the copies nobody holds for the account of the connection: those at their base open and are watched, the
    // others wait as from before. They are looked at on a thread of their own.
    private func gatherLoose(of server: ServerIdentity) {
        guard let store else {
            return
        }
        let made = connection
        Task {
            let loose = await Self.blocking {
                store.takeLoose(of: server).map { (copy: $0, atBase: Self.isBase($0)) }
            }
            guard !self.closed, made == self.connection else {
                await Self.blocking { loose.forEach { $0.copy.release() } }
                return
            }
            var aside: [EditCopy] = []
            for (copy, atBase) in loose {
                guard self.entries.count < Self.mostOpen else {
                    aside.append(copy)
                    continue
                }
                self.adopt(copy, atBase: atBase)
            }
            let left = aside
            if !left.isEmpty {
                self.log("Left \(Self.files(left.count)) from before aside: \(Self.mostOpen) files are open in this window")
                await Self.blocking { left.forEach { $0.release() } }
            }
            if !loose.isEmpty {
                self.changed()
            }
        }
    }

    private func adopt(_ copy: EditCopy, atBase: Bool) {
        let record = copy.record
        let real = FilePath(absolute: record.remotePath)
        let entry = Entry(id: newID(), name: record.name, folder: real?.parent ?? .root, server: record.server, phase: .idle)
        entry.copy = copy
        entry.viewer = Self.viewer(for: record.name)
        entry.uploadsOnSave = record.uploadsOnSave
        entry.hasChanges = !atBase
        entry.fromBefore = !atBase
        add(entry)
        if let store {
            take(Claim(record, in: store), for: entry)
        }
        // Looked at once watched: a save between the comparison and the watch is not lost, and counts as from before.
        watch(entry)
        entry.watchedSince = Date()
        requestLook(entry)
        show(entry)
        log("Found the copy of \(LogText.quoted(real?.displayText ?? "")) left from before" + (atBase ? "" : ", with changes not uploaded"))
    }

    /// Lets go of every copy at closing: those equal to their base stay for the sweep; none is removed.
    ///
    /// What runs stops and ends first, waiting `closingTime` at most, then each watch is cancelled, then each copy let go of.
    func close() async {
        _ = await stop(atMost: closingTime)
        await finishClosing()
    }

    /// The first half of closing: nothing more starts, what runs is told to stop, and this waits for it to end, as long
    /// as `seconds` at most; returns whether everything ended.
    ///
    /// A job still running then, waiting for a server that does not answer, ends once the connection does; no copy is
    /// let go of here, and `finishClosing()` lets go of them once their jobs have ended.
    func stop(atMost seconds: TimeInterval) async -> Bool {
        guard !closed else {
            return true
        }
        closed = true
        asked.removeAll()
        question = nil
        let all = Array(entries.values)
        for entry in all {
            entry.ended = true
            entry.control?.stop()
        }
        return await Self.wait(for: all.compactMap(\.tail), atMost: seconds)
    }

    /// The second half of closing: waits for what still runs, which ends once the connection is gone, then cancels each
    /// watch and lets go of each copy; none is removed.
    func finishClosing() async {
        _ = await stop(atMost: 0)
        guard !finished else {
            return
        }
        finished = true
        let all = Array(entries.values)
        for entry in all {
            await entry.tail?.value
        }
        for entry in all {
            entry.watch?.cancel()
            entry.watch = nil
            release(claimOf: entry)
        }
        let copies = all.compactMap(\.copy)
        await Self.blocking { copies.forEach { $0.release() } }
        entries.removeAll()
        rows.removeAll()
        session = nil
        server = nil
        changed()
    }

    // MARK: - Rows

    private func newID() -> String {
        lastID += 1
        return "\(lastID)"
    }

    private func add(_ entry: Entry) {
        entries[entry.id] = entry
        rows.append(Row(
            id: entry.id, name: entry.name, folder: entry.folder, account: entry.server.account, state: .open(uploaded: nil),
            uploadsOnSave: entry.uploadsOnSave, hasChanges: false, realFolder: nil
        ))
        show(entry)
    }

    // Takes a row away from the list; its copy is dealt with by whoever calls.
    private func drop(_ entry: Entry) {
        entry.ended = true
        entries[entry.id] = nil
        rows.removeAll { $0.id == entry.id }
        release(claimOf: entry)
        asked.removeAll { Self.isAbout(entry.id, $0.context) }
        question = asked.first?.question
    }

    private func show(_ entry: Entry) {
        guard let index = rows.firstIndex(where: { $0.id == entry.id }) else {
            return
        }
        var row = rows[index]
        row.state = state(of: entry)
        row.uploadsOnSave = entry.uploadsOnSave
        row.hasChanges = entry.holdsChanges
        row.realFolder = entry.copy.flatMap { FilePath(absolute: $0.record.remotePath)?.parent }.flatMap { $0 == entry.folder ? nil : $0 }
        if rows[index] != row {
            rows[index] = row
            onRowChange?(row)
        }
    }

    private func state(of entry: Entry) -> State {
        switch entry.phase {
        case .downloading(let done, let size):
            return .downloading(done, of: size)
        case .uploading:
            return .uploading(entry.sent.bytes, of: entry.sent.size)
        case .missing:
            return .missing
        case .saving:
            return .saving
        case .idle:
            break
        }
        guard entry.holdsChanges else {
            return .open(uploaded: entry.copy?.record.uploaded)
        }
        // Nothing holds it back: it is about to upload.
        return reason(of: entry).map(State.unsent) ?? .uploading(0, of: nil)
    }

    private func reason(of entry: Entry) -> Reason? {
        if entry.fromBefore {
            return .fromBefore
        }
        if entry.awaitingAnswer || entry.awaitingKey {
            return .waitingAnswer
        }
        guard let server, session != nil else {
            return .offline
        }
        guard entry.server.sameAccount(as: server) else {
            return .otherServer
        }
        if let failure = entry.failure {
            return .failed(failure)
        }
        if !entry.uploadsOnSave {
            return .uploadOff
        }
        // The same account with another key the person did not take.
        return entry.server.sameServer(as: server) || entry.keyTaken ? nil : .otherServer
    }

    private func changed() {
        onCopiesChanged?()
    }

    // MARK: - Questions

    private enum Context {
        case none
        case open([FileName], folder: FilePath, sizes: [FileName: UInt64?], app: URL?)
        case downloadToMac(Set<FileName>, folder: FilePath)
        case larger(FileName, folder: FilePath, size: UInt64?)
        case upload(row: String, go: Retry?, connection: Int)
        case otherKey(rows: [String], connection: Int)
        case discard(row: String)
        case newer(row: String, size: UInt64?, app: URL?)
        case newerTooLarge(row: String, size: UInt64?, app: URL?)
    }

    // How an upload goes once the person says «go».
    private struct Retry: Sendable {
        let how: EditRun.How
        var allowEmpty = false
    }

    private func ask(_ question: Question, _ context: Context) {
        asked.append((question, context))
        self.question = asked.first?.question
    }

    private func hasQuestion(about id: String) -> Bool {
        asked.contains { Self.isAbout(id, $0.context) }
    }

    // Tells whether the person is asked whether to discard a row: nothing of it uploads by itself meanwhile.
    private func isAskedToDiscard(_ id: String) -> Bool {
        asked.contains {
            if case .discard(let row) = $0.context {
                return row == id
            }
            return false
        }
    }

    private static func isAbout(_ id: String, _ context: Context) -> Bool {
        switch context {
        case .upload(let row, _, _), .discard(let row), .newer(let row, _, _), .newerTooLarge(let row, _, _):
            row == id
        case .otherKey(let rows, _):
            rows.contains(id)
        case .none, .open, .downloadToMac, .larger:
            false
        }
    }

    // MARK: - Which window holds a file

    // A file of a server, among the copies of one folder: the accounts and the real path.
    fileprivate struct Claim: Hashable, Sendable {
        let store: [UInt8]
        let account: ServerAccount
        let jump: ServerAccount?
        let path: [UInt8]

        init(_ record: EditRecord, in store: EditStore) {
            self.store = store.path
            account = record.server.account
            jump = record.server.jump
            path = record.remotePath
        }
    }

    private enum Claimed {
        case free
        case here(String)
        case elsewhere
    }

    private func claimed(_ claim: Claim) -> Claimed {
        let holders = Self.claims.withLock { $0[claim] ?? [:] }
        if holders.keys.contains(where: { $0 != ObjectIdentifier(self) }) {
            return .elsewhere
        }
        if let other = entries.values.first(where: { $0.claim == claim && !$0.ended }) {
            return .here(other.id)
        }
        return .free
    }

    private func take(_ claim: Claim, for entry: Entry) {
        entry.claim = claim
        let holder = ObjectIdentifier(self)
        Self.claims.withLock { $0[claim, default: [:]][holder, default: 0] += 1 }
    }

    private func release(claimOf entry: Entry) {
        guard let claim = entry.claim else {
            return
        }
        entry.claim = nil
        let holder = ObjectIdentifier(self)
        Self.claims.withLock { claims in
            let left = (claims[claim]?[holder] ?? 1) - 1
            claims[claim]?[holder] = left > 0 ? left : nil
            if claims[claim]?.isEmpty == true {
                claims[claim] = nil
            }
        }
    }

    // MARK: - Jobs

    // Runs a job of a row after the ones before it; one queued for a row that was taken away or closed does not run.
    private func queue<Result: Sendable>(_ entry: Entry, _ job: @escaping @MainActor () async -> Result) -> Task<Result?, Never> {
        let previous = entry.tail
        let task = Task { () -> Result? in
            await previous?.value
            guard !entry.ended else {
                return nil
            }
            return await job()
        }
        entry.tail = Task {
            _ = await task.value
        }
        return task
    }

    // Runs what blocks on a thread of its own: never on the main thread nor on the threads of `async` code.
    private nonisolated static func blocking<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                continuation.resume(returning: work())
            }
            thread.name = "open files"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    // Runs what blocks on a thread of its own, and waits for it `seconds` at most: `nil` once they pass, while it goes on.
    private nonisolated static func blocking<Value: Sendable>(
        atMost seconds: TimeInterval, _ work: @escaping @Sendable () -> Value
    ) async -> Value? {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            let resume: @Sendable (Value?) -> Void = { value in
                if resumed.withLock({ done in defer { done = true }; return !done }) {
                    continuation.resume(returning: value)
                }
            }
            let thread = Thread {
                resume(work())
            }
            thread.name = "open files"
            thread.qualityOfService = .userInitiated
            thread.start()
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                resume(nil)
            }
        }
    }

    // Waits for jobs to end, `seconds` at most; tells whether they all did.
    private nonisolated static func wait(for jobs: [Task<Void, Never>], atMost seconds: TimeInterval) async -> Bool {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let resume: @Sendable (Bool) -> Void = { ended in
                if resumed.withLock({ done in defer { done = true }; return !done }) {
                    continuation.resume(returning: ended)
                }
            }
            Task {
                for job in jobs {
                    await job.value
                }
                resume(true)
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                resume(false)
            }
        }
    }

    // MARK: - Helpers

    // Tells whether a copy is its base now and no upload of it began: then it may go.
    private nonisolated static func isBase(_ copy: EditCopy) -> Bool {
        if case .uploading = copy.record.state {
            return false
        }
        return (try? copy.fileMatchesBase()) == true
    }

    private nonisolated static func discard(_ copy: EditCopy) {
        try? copy.remove()
        copy.release()
    }

    // Tells whether a file is as recorded: the same size and the same date of change.
    private static func same(_ found: FileAttributes, _ recorded: FileAttributes) -> Bool {
        found.size == recorded.size && found.times?.modified == recorded.times?.modified
    }

    private static func viewer(for name: FileName) -> OpenRule.Viewer? {
        if case .view(let viewer) = OpenRule.decide(name: name, isRegularFile: true) {
            return viewer
        }
        return nil
    }

    private static func total(_ sizes: [UInt64?]) -> UInt64? {
        var total: UInt64 = 0
        for size in sizes {
            guard let size else {
                return nil
            }
            let (sum, overflowed) = total.addingReportingOverflow(size)
            total = overflowed ? .max : sum
        }
        return total
    }

    // A name of the server, safe to show and between quotes.
    private static func shown(_ name: FileName) -> String {
        LogText.quoted(DisplayName.text(for: name.bytes).text)
    }

    private static func files(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count) files"
    }

    private static func bytes(_ size: UInt64?) -> String {
        size.map { $0 == 1 ? "1 byte" : "\($0) bytes" } ?? "size not known"
    }

    // How an upload put the file, for the log: written over in place is the one a cut leaves halfway.
    private static func text(of placed: EditRun.Placed?) -> String {
        switch placed {
        case .replaced?:
            "replaced"
        case .replacedInTwoSteps?:
            "replaced in two steps: the server has no posix-rename"
        case .wroteInPlace?:
            "written over in place: the temporary file could not be used"
        case nil:
            "put in place by an upload that was cut"
        }
    }

    private static func text(of refusal: OpenRule.Refusal) -> String {
        switch refusal {
        case .notRegularFile:
            "not a regular file"
        case .name:
            "a name this Mac does not take"
        case .notText:
            "not text"
        }
    }
}

/// One row of the list, as only the list sees it.
@MainActor
private final class Entry {
    enum Phase: Equatable {
        case downloading(UInt64, of: UInt64?)
        case idle
        case saving
        case uploading
        case missing
    }

    let id: String
    let name: FileName
    let folder: FilePath
    /// The server of its copy, or of the connection it is being downloaded from.
    var server: ServerIdentity
    var copy: EditCopy?
    var viewer: OpenRule.Viewer?
    var watch: EditWatch?
    /// Stops the download or upload that runs, if one does.
    var control: CopyControl?
    /// The last job queued for it.
    var tail: Task<Void, Never>?
    var phase: Phase
    /// How far the upload that runs has gone: bytes the server confirmed, of the size of the snapshot.
    var sent: (bytes: UInt64, size: UInt64?) = (0, nil)
    var uploadsOnSave = true
    /// Its last look found the copy differs from its base.
    var hasChanges = false
    /// A window of before left it with changes: they go only when the person says.
    var fromBefore = false
    /// A question about uploading it waits, or was answered «Don't upload».
    var awaitingAnswer = false
    /// The question about the key of the server waits.
    var awaitingKey = false
    /// The person did not take the key the server presents in this connection.
    var keyDeclined = false
    /// The person took the server of this connection for the one of the copy, whatever key it presents or none.
    var keyTaken = false
    /// The person asked to upload it now.
    var forceUpload = false
    var lookQueued = false
    /// The look after the upload of a snapshot that began before.
    var lookAfterUpload = false
    /// How many saves its watch began to hear, and of those how many a look saw through: while fewer, it may hold changes.
    var heard = 0
    var looked = 0
    /// Taken from before and not yet looked at once watched: when its watch began. Changes its first look finds that
    /// are older are from before.
    var watchedSince: Date?
    var failure: OperationFailure?
    /// Taken away, or the list closed: its queued jobs do nothing.
    var ended = false
    /// The file of the server it holds, among those open in the windows.
    var claim: OpenFiles.Claim?

    init(id: String, name: FileName, folder: FilePath, server: ServerIdentity, phase: Phase) {
        self.id = id
        self.name = name
        self.folder = folder
        self.server = server
        self.phase = phase
    }

    /// Whether the copy holds changes: its last look said so, or an upload of it began.
    var holdsChanges: Bool {
        if let copy, case .uploading = copy.record.state {
            return true
        }
        return hasChanges
    }
}
