// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Downloads a file of the server into a copy, and uploads a copy back, by the editing lane. Blocks: runs on a worker.
///
/// Each download and each upload has a `CopyRunner` of its own, of one file, with every request in the editing lane,
/// and keeps at most one file open on the server at a time. However many run at once, no more than
/// `SFTPLimits.editingOpenFiles` do on one session; the rest wait for room. Each stops with its own `CopyControl`.
enum EditRun {
    /// What opening a file of the server for editing gave.
    enum Opened: Equatable, Sendable {
        /// A new copy, open, and the viewer it is shown with; `nil`: the editor.
        case opened(EditCopy, viewer: OpenRule.Viewer?)
        case refused(OpenRule.Refusal)
        /// More than the limit given, with the size the server said if it said one.
        case tooLarge(UInt64?)
        /// The copy could not be marked with the quarantine; it was removed.
        case notQuarantined
        /// The control stopped it; no copy is kept.
        case stopped
        case failed(OperationFailure)

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.opened(one, viewer), .opened(other, otherViewer)):
                one === other && viewer == otherViewer
            case let (.refused(one), .refused(other)):
                one == other
            case let (.tooLarge(one), .tooLarge(other)):
                one == other
            case (.notQuarantined, .notQuarantined), (.stopped, .stopped):
                true
            case let (.failed(one), .failed(other)):
                one == other
            default:
                false
            }
        }
    }

    /// How an upload treats the file of the server.
    enum How: Equatable, Sendable {
        /// As the record says: it must be as recorded, or the upload that was cut is followed up.
        case asRecorded
        /// Over the file the person saw in the question, with these attributes, and nothing else: they chose to replace it.
        case replaceAnyway(FileAttributes)
        /// As a new file, with the permissions recorded: the person chose to make it again.
        case createAgain
    }

    /// How an upload put the snapshot on the server.
    enum Placed: Equatable, Sendable {
        /// A temporary file renamed over the file, at once.
        case replaced
        /// The file removed and a temporary file renamed in its place: the server has no `posix-rename@openssh.com`.
        case replacedInTwoSteps
        /// Written over the file, because the temporary file could not be used: a cut leaves the file halfway.
        case wroteInPlace

        init(_ outcome: CopyOutcome) {
            if outcome.wroteInPlace {
                self = .wroteInPlace
            } else {
                self = outcome.withoutAtomicReplace ? .replacedInTwoSteps : .replaced
            }
        }
    }

    /// What an upload did.
    enum Uploaded: Equatable, Sendable {
        /// The file of the server is the snapshot now, with these attributes, put there as told; `nil` when an upload
        /// that was cut had put it there already.
        case uploaded(FileAttributes, placed: Placed?)
        /// There is no snapshot, or it is the base.
        case nothingToUpload
        /// The file of the server is not as recorded; it is left alone.
        case changedOnServer(found: FileAttributes)
        /// The file of the server is not there.
        case goneFromServer
        /// Now a link or a folder: never uploaded over.
        case notAFile
        /// The snapshot is empty and the file of the server was not.
        case emptied
        /// The record said «uploading» and the server is neither before nor after: what it has now, or `nil` for nothing.
        case cutShort(found: FileAttributes?)
        /// The control stopped it; the record and the snapshot of an upload that began are kept.
        case stopped
        case failed(OperationFailure)
    }

    /// How the file of the server is recorded before an upload that makes it again: not there.
    static let absent = FileAttributes()

    // MARK: Downloading

    /// REALPATH, STAT, `OpenRule.decide`, the first 8 KiB for a candidate to edit, the download into a new copy
    /// (`privateCopy`, `byteLimit`, lane `.editing`), `isText` again on the copy, the quarantine, `makeBase` and the record.
    ///
    /// A copy is kept only if all of it went well; otherwise it is removed.
    static func download(
        name: FileName, in folder: FilePath, session: SFTPSession, server: ServerIdentity, store: EditStore,
        byteLimit: UInt64, control: CopyControl, progress: @escaping @Sendable (UInt64) -> Void
    ) -> Opened {
        download(
            name: name, in: folder, session: session, server: server, store: store, byteLimit: byteLimit,
            control: control, progress: progress
        ) {
            $0.quarantined
        }
    }

    // Takes how a download tells whether the quarantine was set, so that a test can say it was not.
    static func download(
        name: FileName, in folder: FilePath, session: SFTPSession, server: ServerIdentity, store: EditStore,
        byteLimit: UInt64, control: CopyControl, progress: @escaping @Sendable (UInt64) -> Void, quarantined: (CopyOutcome) -> Bool
    ) -> Opened {
        let opened = EditingSlots.shared.holding(session, for: .download, control: control) {
            downloading(
                name: name, in: folder, session: session, server: server, store: store, byteLimit: byteLimit,
                control: control, progress: progress, quarantined: quarantined
            )
        }
        return opened ?? .stopped
    }

    private static func downloading(
        name: FileName, in folder: FilePath, session: SFTPSession, server: ServerIdentity, store: EditStore,
        byteLimit: UInt64, control: CopyControl, progress: @escaping @Sendable (UInt64) -> Void, quarantined: (CopyOutcome) -> Bool
    ) -> Opened {
        let path: FilePath
        let place: Place
        let attributes: FileAttributes
        do {
            let real = try session.realPath(folder.appending(name).bytes)
            // The file is uploaded to this path: its last part has to be the name of a file of that folder.
            guard let checked = FilePath(absolute: real), let found = Place(checked) else {
                return .failed(.browse(.invalidPath))
            }
            path = checked
            place = found
            attributes = try session.attributes(of: path.bytes, priority: .editing)
        } catch {
            return .failed(OperationFailure(error))
        }
        let viewer: OpenRule.Viewer?
        switch OpenRule.decide(name: name, isRegularFile: isRegularFile(attributes)) {
        case .refuse(let refusal):
            return .refused(refusal)
        case .view(let shown):
            viewer = shown
        case .edit:
            viewer = nil
            do {
                // Spares downloading what is not text; the look at the copy is the one that counts.
                guard OpenRule.isText(try session.readStart(of: path.bytes, length: OpenRule.sniffLength, priority: .editing)) else {
                    return .refused(.notText)
                }
            } catch {
                return .failed(OperationFailure(error))
            }
        }
        guard !control.isStopped else {
            return .stopped
        }
        let copy: EditCopy
        do {
            // A viewer may save by itself, as Preview does: what it opens uploads only once the person turns it on.
            copy = try store.create(EditRecord(
                server: server, remotePath: path.bytes, name: name, state: .downloading, remote: attributes,
                uploadsOnSave: viewer == nil, opened: Date()
            ))
        } catch {
            return .failed(OperationFailure(error))
        }
        var request = CopyRequest(direction: .download, remoteFolder: place.folder, remoteName: place.name, localFolder: copy.fileFolder, localName: name)
        request.privateCopy = true
        request.byteLimit = byteLimit
        var said: UInt64?
        let outcome: CopyOutcome
        switch copyOne(request, session: session, control: control, events: { event in
            switch event {
            case .started(_, let size):
                said = size
            case .progress(_, let confirmed):
                progress(confirmed)
            default:
                break
            }
        }) {
        case .success(let done):
            outcome = done
        case .failure(let error):
            discard(copy)
            switch error {
            case .stopped:
                return .stopped
            case .tooLarge:
                return .tooLarge(said)
            case .notRegularFile:
                return .refused(.notRegularFile)
            default:
                return .failed(failure(error))
            }
        }
        do {
            // The server may have changed the file since its start was read: what was downloaded decides.
            if viewer == nil, !OpenRule.isText(try copy.fileStart(OpenRule.sniffLength)) {
                discard(copy)
                return .refused(.notText)
            }
            guard quarantined(outcome) else {
                discard(copy)
                return .notQuarantined
            }
            try copy.makeBase()
            var record = copy.record
            record.state = .open
            record.remote = outcome.remote ?? attributes
            try copy.save(record)
        } catch {
            discard(copy)
            return .failed(OperationFailure(error))
        }
        return .opened(copy, viewer: viewer)
    }

    // MARK: Uploading

    /// Uploads the snapshot in `outgoing` to a temporary file of the server and puts it in the place of the file, as `how` says.
    ///
    /// The record says «uploading», with how the file of the server was before and how it will be after, until the
    /// upload ends; one that fails keeps it, and the snapshot, unless nothing of the server was written. Our temporary
    /// file of an upload that was cut is removed first; nothing else of the server is ever removed. `progress` is told
    /// the bytes the server confirmed and the size of the snapshot, once the upload knows it.
    static func upload(
        _ copy: EditCopy, session: SFTPSession, how: How, allowEmpty: Bool, control: CopyControl,
        progress: @escaping @Sendable (UInt64, UInt64?) -> Void = { _, _ in }
    ) -> Uploaded {
        let uploaded = EditingSlots.shared.holding(session, for: .upload, control: control) {
            uploading(copy, session: session, how: how, allowEmpty: allowEmpty, control: control, progress: progress)
        }
        return uploaded ?? .stopped
    }

    private static func uploading(
        _ copy: EditCopy, session: SFTPSession, how: How, allowEmpty: Bool, control: CopyControl,
        progress: @escaping @Sendable (UInt64, UInt64?) -> Void
    ) -> Uploaded {
        let record = copy.record
        guard let path = FilePath(absolute: record.remotePath), let place = Place(path) else {
            return .failed(.browse(.invalidPath))
        }
        let folder: LocalFolder
        let snapshot: SnapshotIdentity
        do {
            folder = try copy.snapshotFolder()
            guard let found = try copy.snapshotIdentity() else {
                return .nothingToUpload
            }
            snapshot = found
            if how == .asRecorded, record.state == .open, try !copy.outgoingDiffers() {
                try copy.removeOutgoing()
                return .nothingToUpload
            }
        } catch {
            return .failed(OperationFailure(error))
        }
        // A server that does not say the size of its file is asked about too.
        guard snapshot.size > 0 || allowEmpty || record.remote.size == 0 else {
            return .emptied
        }
        // What the upload leaves: the size of the snapshot, and its date of change, which the upload gives the file.
        let after = FileAttributes(size: snapshot.size, times: snapshot.modified.map { .init(accessed: $0, modified: $0) })
        var request = CopyRequest(
            direction: .upload, remoteFolder: place.folder, remoteName: place.name, localFolder: folder,
            localName: EditCopy.snapshotName, replacing: .remote
        )
        request.newFilePermissions = (record.remote.permissions ?? 0o644) & 0o777
        if case .uploading = record.state {
            // Only an upload that was cut leaves its temporary file, under the name the same snapshot gives.
            request.removePartial(on: session)
        }

        let before: FileAttributes
        switch how {
        case .asRecorded:
            guard case .uploading(let was, let wouldBe) = record.state else {
                before = record.remote
                request.expectedDestination = record.remote
                break
            }
            switch look(at: path.bytes, session) {
            case .failed(let failure):
                return .failed(failure)
            case .other:
                return .notAFile
            case .absent:
                guard was == absent else {
                    return .cutShort(found: nil)
                }
                before = absent
                request.replacing = nil
            case .file(let found):
                // As before goes first: uploading again is right also when before and after cannot be told apart.
                if same(found, was) {
                    before = was
                    request.expectedDestination = was
                } else if same(found, wouldBe) {
                    // The upload ended and only its record was missing, if the snapshot is still the one it sent.
                    guard same(after, wouldBe) else {
                        before = found
                        request.expectedDestination = found
                        break
                    }
                    return finish(copy, record, remote: found, sent: snapshot, placed: nil)
                } else {
                    return .cutShort(found: found)
                }
            }
        case .replaceAnyway(let seen):
            before = seen
            request.expectedDestination = seen
        case .createAgain:
            before = absent
            request.replacing = nil
        }

        guard !control.isStopped else {
            return .stopped
        }
        var uploading = record
        uploading.state = .uploading(before: before, after: after)
        do {
            try copy.save(uploading)
        } catch {
            return .failed(OperationFailure(error))
        }
        var size: UInt64?
        var untouched = false
        switch copyOne(request, session: session, control: control, events: { event in
            switch event {
            case .started(_, let known):
                size = known
                progress(0, known)
            case .progress(_, let confirmed):
                progress(confirmed, size)
            case .serverUntouched:
                untouched = true
            default:
                break
            }
        }) {
        case .success(let outcome):
            return finish(copy, uploading, remote: outcome.remote ?? after, sent: snapshot, placed: Placed(outcome))
        case .failure(let error) where [.destinationChanged, .destinationExists, .destinationIsFolder, .destinationIsLink].contains(error):
            // The file of the server was not written: the record goes back to what it said.
            try? copy.save(record)
            switch look(at: path.bytes, session) {
            case .failed(let failure):
                return .failed(failure)
            case .other:
                return .notAFile
            case .absent:
                return .goneFromServer
            case .file(let found):
                return .changedOnServer(found: found)
            }
        case .failure(.stopped):
            return .stopped
        case .failure(let error):
            // Only a failure known to have left the server as it was puts the record back; any other may have cut the
            // file of the server, so the next upload follows it up as cut.
            if untouched {
                try? copy.save(record)
            }
            return .failed(failure(error))
        }
    }

    // Records an upload that ended, with how the file of the server is, and makes the snapshot it sent the base.
    private static func finish(
        _ copy: EditCopy, _ record: EditRecord, remote: FileAttributes, sent: SnapshotIdentity, placed: Placed?
    ) -> Uploaded {
        var done = record
        done.state = .open
        done.remote = remote
        done.uploaded = Date()
        do {
            try copy.save(done)
        } catch {
            return .failed(OperationFailure(error))
        }
        // A snapshot taken since stays in outgoing and differs from the base, so the next look uploads it; a base left
        // behind for any other reason only makes it upload the same bytes again.
        _ = try? copy.promoteOutgoing(ifStill: sent)
        return .uploaded(remote, placed: placed)
    }

    // MARK: Helpers

    // A path of the server split into its folder and the name of its file.
    private struct Place {
        let folder: [UInt8]
        let name: FileName

        // `nil` for the root and for a last part that is `.` or `..`.
        init?(_ path: FilePath) {
            guard let name = path.lastComponent else {
                return nil
            }
            folder = path.parent.bytes
            self.name = name
        }
    }

    // What LSTAT says is at a path of the server.
    private enum Looked {
        case file(FileAttributes)
        case absent
        case other
        case failed(OperationFailure)
    }

    private static func look(at path: [UInt8], _ session: SFTPSession) -> Looked {
        do {
            let attributes = try session.linkAttributes(of: path, priority: .editing)
            return isRegularFile(attributes) ? .file(attributes) : .other
        } catch SFTPError.status(.noSuchFile, _) {
            return .absent
        } catch {
            return .failed(OperationFailure(error))
        }
    }

    // Tells whether a file is as recorded: the same size and the same date of change, a missing one matching only a missing one.
    private static func same(_ found: FileAttributes, _ recorded: FileAttributes) -> Bool {
        found.size == recorded.size && found.times?.modified == recorded.times?.modified
    }

    private static func isRegularFile(_ attributes: FileAttributes) -> Bool {
        attributes.permissions.map { $0 & 0o170000 == 0o100000 } ?? false
    }

    // Copies one file with a runner of its own, in the editing lane, and returns how it ended.
    private static func copyOne(
        _ request: CopyRequest, session: SFTPSession, control: CopyControl, events: (CopyRunner.Event) -> Void
    ) -> Result<CopyOutcome, CopyError> {
        let runner = CopyRunner(session: session, limits: .standard, lane: .editing)
        var pending: CopyRequest? = request
        var result: Result<CopyOutcome, CopyError> = .failure(.stopped)
        runner.run(next: {
            defer { pending = nil }
            return pending.map { (request: $0, tag: 0) }
        }, control: control) { event in
            events(event)
            if case .finished(_, let finished) = event {
                result = finished
            }
        }
        return result
    }

    // Removes a copy that is not kept; one that cannot be removed is left to the sweep, which removes a download.
    private static func discard(_ copy: EditCopy) {
        try? copy.remove()
        copy.release()
    }

    private static func failure(_ error: CopyError) -> OperationFailure {
        switch error {
        case .remote(let error):
            OperationFailure(error)
        case .local(let code):
            OperationFailure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
        case .noSpace:
            OperationFailure(POSIXError(.ENOSPC))
        case .serverStalls:
            .browse(.other(TransferRun.stallText))
        default:
            OperationFailure(error)
        }
    }

    // MARK: The temporary file of an upload that was cut

    /// The temporary file an upload that was cut may have left on the server: the one its snapshot names, beside the
    /// real path. `nil` when the record does not say «uploading», or there is no snapshot to name it.
    static func temporary(of copy: EditCopy) -> (folder: FilePath, name: FileName)? {
        guard case .uploading = copy.record.state, let path = FilePath(absolute: copy.record.remotePath),
              let place = Place(path), let folder = try? copy.snapshotFolder() else {
            return nil
        }
        let request = CopyRequest(
            direction: .upload, remoteFolder: place.folder, remoteName: place.name, localFolder: folder, localName: EditCopy.snapshotName
        )
        return request.temporaryName.map { (path.parent, $0) }
    }

    /// Removes a temporary file of the server by the editing lane if a regular file has its path, and tells whether
    /// none is left: something else at the path is not ours and is never touched.
    static func removeTemporary(_ path: FilePath, session: SFTPSession) -> Bool {
        do {
            guard isRegularFile(try session.linkAttributes(of: path.bytes, priority: .editing)) else {
                return true
            }
            try session.remove(path.bytes, priority: .editing)
            return true
        } catch SFTPError.status(.noSuchFile, _) {
            return true
        } catch {
            return false
        }
    }
}

/// The downloads and uploads of the editing lane running on each session, so that no more than
/// `SFTPLimits.editingOpenFiles` run at once on one, whoever calls; each keeps at most one file open on the server.
/// Downloads take one fewer, so that a save always has room to upload.
final class EditingSlots: @unchecked Sendable {
    static let shared = EditingSlots()

    /// What a caller does with its room.
    enum Use {
        case download, upload
    }

    private let condition = NSCondition()
    // By session; an entry is there only while a caller, which holds the session, runs or waits.
    private var running: [ObjectIdentifier: Int] = [:]
    private var downloading: [ObjectIdentifier: Int] = [:]
    private var queued: [ObjectIdentifier: Int] = [:]

    /// How often a caller waiting for room looks whether its control stopped it.
    static let stopCheck: TimeInterval = 0.1

    /// The most downloads that run at once on a session.
    static let mostDownloads = SFTPLimits.editingOpenFiles - 1

    /// Runs `body` once fewer than `SFTPLimits.editingOpenFiles` run on the session, and, for a download, fewer than
    /// `mostDownloads` download, waiting meanwhile; `nil`, without running it or taking any room, if the control stops it first.
    ///
    /// Each one running ends, at the latest when the connection does.
    func holding<Result>(_ session: SFTPSession, for use: Use, control: CopyControl, _ body: () -> Result) -> Result? {
        let key = ObjectIdentifier(session)
        condition.lock()
        queued[key, default: 0] += 1
        while running[key, default: 0] >= SFTPLimits.editingOpenFiles
            || (use == .download && downloading[key, default: 0] >= Self.mostDownloads) {
            guard !control.isStopped else {
                queued[key] = Self.less(queued[key])
                condition.unlock()
                return nil
            }
            _ = condition.wait(until: Date().addingTimeInterval(Self.stopCheck))
        }
        queued[key] = Self.less(queued[key])
        running[key, default: 0] += 1
        if use == .download {
            downloading[key, default: 0] += 1
        }
        condition.unlock()
        defer {
            condition.lock()
            running[key] = Self.less(running[key])
            if use == .download {
                downloading[key] = Self.less(downloading[key])
            }
            condition.broadcast()
            condition.unlock()
        }
        return withExtendedLifetime(session) {
            body()
        }
    }

    /// How many wait for room on a session now.
    func waiting(on session: SFTPSession) -> Int {
        condition.withLock { queued[ObjectIdentifier(session), default: 0] }
    }

    /// How many run on a session now.
    func running(on session: SFTPSession) -> Int {
        condition.withLock { running[ObjectIdentifier(session), default: 0] }
    }

    // One less of a count, and none once it reaches zero.
    private static func less(_ count: Int?) -> Int? {
        guard let count, count > 1 else {
            return nil
        }
        return count - 1
    }
}
