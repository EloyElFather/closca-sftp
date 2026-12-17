// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// Uploads one file of this Mac into a folder of the server, through a temporary file that replaces the destination in one step.
///
/// Only a regular file is opened, without following a link unless it was chosen directly. The
/// temporary file is hidden, is made with the permissions of the original so that the server's
/// umask cuts them, and is readable only by its owner before the first byte. It is named after
/// what identifies the original, so a later copy of the same original can go on from it.
final class FileUpload: FileCopy {
    private var source: Int32 = -1
    private var original = stat()
    private var size: UInt64 = 0
    private var marker: UInt64 = 0
    private var temporary: [UInt8] = []
    private var replaced: FileAttributes?
    private var handle: [UInt8]?
    private var inPlace = false
    private var temporaryMayExist = false
    private var probe: [UInt8]?
    private var finalPermissions: UInt32?
    // The owner the server gives a file this session makes, learned with the probe file when it is made.
    private var newFileOwner: FileAttributes.Owner?
    private var window: DataWindow?
    private var failed: CopyError?
    private var windingDown = false
    private var withoutAtomicReplace = false
    // What FSTAT said of the file written, before it is put in place.
    private var written: FileAttributes?
    // Set before the first request that may change the destination: opening it to write over, removing it, or renaming onto it.
    private var touchedDestination = false
    // A temporary file of an earlier copy, or the probe file, that could not be removed: the server keeps it.
    private var leftOver = false

    // The dates a paused upload leaves on its temporary file: a later copy knows from its date of change that it was forced to the server's disk.
    private var pauseTimes: FileAttributes.Times {
        Self.pauseTimes(for: marker)
    }

    /// Returns what identifies an original of this Mac: its size, its date to the nanosecond, its disk and its inode.
    static func marker(of info: stat) -> UInt64 {
        var identity = ByteWriter()
        identity.writeUInt64(UInt64(max(0, info.st_size)))
        identity.writeUInt64(UInt64(bitPattern: Int64(info.st_mtimespec.tv_sec)))
        identity.writeUInt64(UInt64(bitPattern: Int64(info.st_mtimespec.tv_nsec)))
        identity.writeUInt64(UInt64(UInt32(bitPattern: info.st_dev)))
        identity.writeUInt64(info.st_ino)
        return StableHash.fnv1a64(identity.bytes)
    }

    /// Returns the dates a paused upload with this marker leaves on its temporary file: both its lower 32 bits.
    ///
    /// Only the date of change tells a paused file: a read changes the date of access, and the system,
    /// an indexer or a backup read new files (measured on this Mac: within seconds); only a write changes the date of change.
    static func pauseTimes(for marker: UInt64) -> FileAttributes.Times {
        let mark = UInt32(truncatingIfNeeded: marker)
        return FileAttributes.Times(accessed: mark, modified: mark)
    }

    // Whether the request expects the file it replaces to be as it says.
    private var expectsDestination: Bool {
        request.replacing == .remote && request.expectedDestination != nil
    }

    // Tells whether the file at the destination is as the request expects: the same size and date of change, a missing
    // one matching only a missing one. Its permissions and owner do not count. Any file is, without an expectation.
    private func isExpected(_ found: FileAttributes) -> Bool {
        guard let expected = request.expectedDestination else {
            return true
        }
        return found.size == expected.size && found.times?.modified == expected.times?.modified
    }

    // MARK: Starting

    override func begin() {
        let folder = request.localFolder.descriptor
        let follows = request.followsLink
        var info = stat()
        guard LocalFolder.withName(request.localName, { fstatat(folder, $0, &info, follows ? 0 : AT_SYMLINK_NOFOLLOW) }) == 0 else {
            return failUntouched(.local(errno))
        }
        // Opening a named pipe would wait for a writer: what is not a regular file is never opened.
        guard info.st_mode & S_IFMT == S_IFREG else {
            return failUntouched(.notRegularFile)
        }
        let opened = LocalFolder.withName(request.localName) {
            openat(folder, $0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (follows ? 0 : O_NOFOLLOW))
        }
        guard opened >= 0 else {
            return failUntouched(errno == ELOOP ? .notRegularFile : .local(errno))
        }
        source = opened
        // The check before opening keeps devices from being opened at all; this one, and not following a link,
        // close the gap in which the name could have changed. Each is a second barrier of the other.
        guard fstat(opened, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            closeSource()
            return failUntouched(.notRegularFile)
        }
        original = info
        size = UInt64(max(0, info.st_size))
        marker = Self.marker(of: info)
        temporary = Self.join(request.remoteFolder, PartialName.remote(for: request.remoteName, marker: marker))
        runner.emit(.started(tag: tag, size: size))

        let destination = remotePath
        let temporary = temporary
        var questions: [(UInt32) -> Request] = [{ .linkStat(id: $0, path: destination) }]
        if request.resume {
            questions.append { .linkStat(id: $0, path: temporary) }
        }
        askAll(questions) { [self] answers in
            switch answers[0] {
            case .success(.attributes(_, let attributes)):
                switch Self.kind(attributes) {
                case .some(Self.regularFile) where request.replacing == .remote:
                    // What is not as expected is left alone before anything is made.
                    guard isExpected(attributes) else {
                        return fail(.destinationChanged)
                    }
                    replaced = attributes
                    finalPermissions = attributes.permissions.map { $0 & 0o777 }
                case .some(Self.folder):
                    return fail(.destinationIsFolder)
                case .some(Self.link):
                    return fail(.destinationIsLink)
                default:
                    return fail(.destinationExists)
                }
            case .success(.status(_, .noSuchFile, _, _)):
                // A file expected and gone is not made again unasked.
                guard !expectsDestination else {
                    return fail(.destinationChanged)
                }
            default:
                return fail(failure(answers[0]))
            }
            if answers.count > 1, case .success(.attributes(_, let found)) = answers[1], Self.kind(found) == Self.regularFile {
                resumeTemporary(found)
            } else {
                makeTemporary(retried: false)
            }
        }
    }

    private func makeTemporary(retried: Bool) {
        guard !isPausing else {
            return fail(.stopped)
        }
        let temporary = temporary
        let attributes = FileAttributes(permissions: UInt32(original.st_mode) & 0o777)
        // Before the answer: if it never comes, stopping still removes what it may have made.
        temporaryMayExist = true
        ask({ .open(id: $0, path: temporary, flags: [.write, .create, .exclusive], attributes: attributes) }) { [self] answer in
            switch answer {
            case .success(.handle(_, let opened)):
                handle = opened
                secureTemporary()
            case .success(.status(_, .permissionDenied, _, _)) where replaced != nil:
                temporaryMayExist = false
                writeInPlace()
            case .success(.status) where !retried:
                // Maybe a temporary file a copy of this same original left: it is ours, so it goes.
                temporaryMayExist = false
                ask({ .linkStat(id: $0, path: temporary) }) { [self] found in
                    guard case .success(.attributes(_, let attributes)) = found, Self.kind(attributes) == Self.regularFile else {
                        return fail(failure(answer))
                    }
                    ask({ .remove(id: $0, path: temporary) }) { [self] removed in
                        guard Self.isOK(removed) else {
                            leftOver = true
                            return fail(failure(removed))
                        }
                        makeTemporary(retried: true)
                    }
                }
            default:
                temporaryMayExist = false
                fail(failure(answer))
            }
        }
    }

    // Learns the permissions the umask left, makes the file readable only by its owner, and gives it the owner of the file it replaces.
    private func secureTemporary() {
        guard let handle else {
            return
        }
        askAll([
            { .fileStat(id: $0, handle: handle) },
            { .fileSetStat(id: $0, handle: handle, attributes: FileAttributes(permissions: 0o600)) },
        ]) { [self] answers in
            guard case .success(.attributes(_, let attributes)) = answers[0] else {
                return fail(failure(answers[0]))
            }
            guard Self.isOK(answers[1]) else {
                return fail(failure(answers[1]))
            }
            if finalPermissions == nil {
                finalPermissions = attributes.permissions.map { $0 & 0o777 }
            }
            if let wanted = replaced?.owner, let owner = attributes.owner, owner != wanted {
                takeOwner(wanted)
            } else {
                startWriting(from: 0)
            }
        }
    }

    private func takeOwner(_ wanted: FileAttributes.Owner) {
        guard let handle else {
            return
        }
        askAll([
            { .fileSetStat(id: $0, handle: handle, attributes: FileAttributes(owner: wanted)) },
            { .fileStat(id: $0, handle: handle) },
        ]) { [self] answers in
            if case .success(.attributes(_, let attributes)) = answers[1], attributes.owner == wanted {
                return startWriting(from: 0)
            }
            if let broken = answers.first(where: { if case .failure = $0 { return true }; return false }) {
                return fail(failure(broken))
            }
            // The temporary file cannot have the owner of the old one: it goes, and the old one is written over.
            let temporary = temporary
            self.handle = nil
            askAll([{ .close(id: $0, handle: handle) }, { .remove(id: $0, path: temporary) }]) { [self] answers in
                temporaryMayExist = !Self.isOK(answers[1])
                if let broken = answers.first(where: { if case .failure = $0 { return true }; return false }) {
                    return fail(failure(broken))
                }
                writeInPlace()
            }
        }
    }

    // Writes over the old file, as the sftp of OpenSSH always does: only after LSTAT says it is a regular file, never through a link.
    private func writeInPlace() {
        guard !isPausing else {
            return fail(.stopped)
        }
        inPlace = true
        let destination = remotePath
        ask({ .linkStat(id: $0, path: destination) }) { [self] answer in
            guard case .success(.attributes(_, let attributes)) = answer else {
                return fail(Self.refusal(answer) == .noSuchFile ? .destinationChanged : failure(answer))
            }
            switch Self.kind(attributes) {
            case .some(Self.regularFile):
                // The last look before emptying it: a file that changed meanwhile is not written over.
                guard isExpected(attributes) else {
                    return fail(.destinationChanged)
                }
            case .some(Self.folder):
                return fail(.destinationIsFolder)
            case .some(Self.link):
                return fail(.destinationIsLink)
            default:
                return fail(.destinationExists)
            }
            touchedDestination = true
            ask({ .open(id: $0, path: destination, flags: [.write, .truncate], attributes: FileAttributes()) }) { [self] answer in
                guard case .success(.handle(_, let opened)) = answer else {
                    return fail(failure(answer))
                }
                handle = opened
                startWriting(from: 0)
            }
        }
    }

    // MARK: Resuming

    // Goes on from a temporary file an earlier copy of this same original left: after a pause it checks the last 64 KiB
    // before a point 4 MiB back; after anything else it reads it all back and goes on from the first byte that differs.
    private func resumeTemporary(_ found: FileAttributes) {
        let paused = found.times?.modified == pauseTimes.modified
        let temporary = temporary
        temporaryMayExist = true
        ask({ .open(id: $0, path: temporary, flags: [.read, .write], attributes: FileAttributes()) }) { [self] answer in
            guard case .success(.handle(_, let opened)) = answer else {
                temporaryMayExist = false
                return connectionBroken ? fail(failure(answer)) : makeTemporary(retried: false)
            }
            handle = opened
            // Not one to go on from: it goes, and a new one is made.
            let startOver = { [self] in
                self.handle = nil
                askAll([{ .close(id: $0, handle: opened) }, { .remove(id: $0, path: temporary) }]) { [self] answers in
                    leftOver = leftOver || !Self.isOK(answers[1])
                    makeTemporary(retried: true)
                }
            }
            ask({ .fileStat(id: $0, handle: opened) }) { [self] answer in
                // A temporary file of ours is readable only by its owner from its first byte; one that is not was made by someone else.
                guard case .success(.attributes(_, let attributes)) = answer, Self.kind(attributes) == Self.regularFile,
                      let written = attributes.size, written <= size, (attributes.permissions ?? 0) & 0o7777 == 0o600,
                      replaced?.owner == nil || attributes.owner == replaced?.owner else {
                    if case .failure = answer {
                        return fail(failure(answer))
                    }
                    return startOver()
                }
                learnPermissions { [self] in
                    // A new file has the owner the server gives what this session makes: one of another owner is not ours.
                    if replaced == nil, let mine = newFileOwner, let theirs = attributes.owner, theirs != mine {
                        return startOver()
                    }
                    let point = paused ? (written > UInt64(CopyRunner.maxSpan) ? written - UInt64(CopyRunner.maxSpan) : 0) : written
                    let start = paused ? point - min(point, 65_536) : 0
                    compare(start..<point, of: opened, with: source) { [self] difference in
                        guard !connectionBroken else {
                            return fail(.remote(.connectionClosed))
                        }
                        guard !isPausing else {
                            return pauseNow()
                        }
                        startWriting(from: paused ? (difference == point ? point : 0) : difference)
                    }
                }
            }
        }
    }

    // Learns what the server's umask does to the original's permissions, making and removing an empty file, unless they are known.
    private func learnPermissions(then go: @escaping () -> Void) {
        guard finalPermissions == nil else {
            return go()
        }
        let fallback = UInt32(original.st_mode) & 0o755
        let probe = Self.join(request.remoteFolder, PartialName.remote(for: request.remoteName, marker: UInt64.random(in: 0...UInt64.max)))
        self.probe = probe
        let attributes = FileAttributes(permissions: UInt32(original.st_mode) & 0o777)
        ask({ .open(id: $0, path: probe, flags: [.write, .create, .exclusive], attributes: attributes) }) { [self] answer in
            guard case .success(.handle(_, let opened)) = answer else {
                self.probe = nil
                finalPermissions = fallback
                return connectionBroken ? fail(failure(answer)) : go()
            }
            askAll([
                { .fileStat(id: $0, handle: opened) },
                { .close(id: $0, handle: opened) },
                { .remove(id: $0, path: probe) },
            ]) { [self] answers in
                self.probe = nil
                leftOver = leftOver || !Self.isOK(answers[2])
                if case .success(.attributes(_, let learned)) = answers[0], let permissions = learned.permissions {
                    finalPermissions = permissions & 0o777
                    newFileOwner = learned.owner
                } else {
                    finalPermissions = fallback
                }
                if let broken = answers.first(where: { if case .failure = $0 { return true }; return false }) {
                    return fail(failure(broken))
                }
                go()
            }
        }
    }

    // MARK: Writing

    private func startWriting(from offset: UInt64) {
        guard !isPausing else {
            return pauseNow()
        }
        window = DataWindow(from: offset, to: size, chunk: runner.writePiece)
        confirmed = offset
        if offset > 0 {
            reportProgress()
        }
        settle()
    }

    override func sendData() -> Bool {
        if super.sendData() {
            return true
        }
        guard var window, let handle, failed == nil, !isPausing, !connectionBroken, !windingDown,
              runner.hasRoom(for: window.chunk), let piece = window.take(span: CopyRunner.maxSpan) else {
            return false
        }
        var data = [UInt8](repeating: 0, count: piece.count)
        let read = Self.readFully(source, &data, at: piece.lowerBound)
        guard read == piece.count else {
            // The original is shorter than when it was opened: it changed while it was read. A second barrier:
            // the check at the end sees the change too, but this one never sends what was not read.
            failed = read < 0 ? .local(errno) : .sourceChanged
            window.answered(piece)
            self.window = window
            settle()
            return false
        }
        self.window = window
        askForData(cost: piece.count, { .write(id: $0, handle: handle, offset: piece.lowerBound, data: data) }) { [self] answer in
            wrote(piece, answer)
        }
        return true
    }

    private func wrote(_ piece: Range<UInt64>, _ answer: Result<Response, any Error>) {
        window?.answered(piece)
        if Self.isOK(answer) {
            confirmed += UInt64(piece.count)
            reportProgress()
        } else {
            failed = failed ?? failure(answer)
        }
        settle()
    }

    override func settle() {
        guard !windingDown, result == nil, !isComparing, let window, window.isIdle else {
            return
        }
        if let failed {
            return fail(failed)
        }
        if window.isComplete {
            return finishWriting()
        }
        if isPausing {
            pauseNow()
        }
    }

    // MARK: Ending

    private func finishWriting() {
        windingDown = true
        guard let handle else {
            return
        }
        var now = stat()
        guard fstat(source, &now) == 0, now.st_size == original.st_size,
              now.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec, now.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else {
            return fail(.sourceChanged)
        }
        closeSource()
        var attributes = FileAttributes()
        // A new file gets the permissions asked for, if any. They are set only now: learning those the umask leaves, to
        // resume, also learns the owner a temporary file of this session has.
        if replaced == nil, let wanted = request.newFilePermissions {
            finalPermissions = wanted & 0o777
        }
        // Written over, the file keeps its permissions. Not tested: they differ from those it would get only when
        // the server did not give the old file's permissions.
        if !inPlace {
            attributes.permissions = finalPermissions ?? UInt32(original.st_mode) & 0o755
        }
        if let accessed = UInt32(exactly: original.st_atimespec.tv_sec), let modified = UInt32(exactly: original.st_mtimespec.tv_sec) {
            attributes.times = FileAttributes.Times(accessed: accessed, modified: modified)
        }
        self.handle = nil
        askAll([
            { .fileSetStat(id: $0, handle: handle, attributes: attributes) },
            { .fileStat(id: $0, handle: handle) },
            { .close(id: $0, handle: handle) },
        ]) { [self] answers in
            if let broken = answers.first(where: { if case .failure = $0 { return true }; return false }) {
                return fail(failure(broken))
            }
            // Written over, the file keeps its permissions; a server that refuses the date does not undo the copy.
            guard inPlace || Self.isOK(answers[0]) else {
                return fail(failure(answers[0]))
            }
            guard case .success(.attributes(_, let written)) = answers[1] else {
                return fail(failure(answers[1]))
            }
            guard written.size.map({ $0 == size }) ?? true else {
                return fail(.sizeMismatch)
            }
            self.written = written
            guard Self.isOK(answers[2]) else {
                return fail(failure(answers[2]))
            }
            if inPlace {
                return succeed()
            }
            place()
        }
    }

    // Puts the temporary file in its place: RENAME of the standard, which never replaces, for a new file;
    // posix-rename, which replaces in one step, for the file the person chose to replace, once LSTAT says it is still a regular file.
    private func place() {
        guard replaced != nil else {
            return rename()
        }
        let destination = remotePath
        ask({ .linkStat(id: $0, path: destination) }) { [self] answer in
            switch answer {
            case .success(.attributes(_, let attributes)):
                switch Self.kind(attributes) {
                case .some(Self.regularFile):
                    // The file to replace has to be still as expected: one that changed while this was sent is left alone.
                    isExpected(attributes) ? replace() : fail(.destinationChanged)
                case .some(Self.folder):
                    fail(.destinationIsFolder)
                case .some(Self.link):
                    fail(.destinationIsLink)
                default:
                    fail(.destinationExists)
                }
            case .success(.status(_, .noSuchFile, _, _)):
                expectsDestination ? fail(.destinationChanged) : rename()
            default:
                fail(failure(answer))
            }
        }
    }

    private func rename() {
        let destination = remotePath
        let temporary = temporary
        touchedDestination = true
        ask({ .rename(id: $0, from: temporary, to: destination) }) { [self] answer in
            if Self.isOK(answer) {
                return succeed()
            }
            guard Self.refusal(answer) != nil else {
                return fail(failure(answer))
            }
            // The standard refuses to rename onto something that exists: something appeared meanwhile.
            ask({ .linkStat(id: $0, path: destination) }) { [self] found in
                guard case .success(.attributes(_, let attributes)) = found else {
                    return fail(failure(answer))
                }
                switch Self.kind(attributes) {
                case .some(Self.folder):
                    fail(.destinationIsFolder)
                case .some(Self.link):
                    fail(.destinationIsLink)
                default:
                    fail(.destinationExists)
                }
            }
        }
    }

    private func replace() {
        let destination = remotePath
        let temporary = temporary
        touchedDestination = true
        guard runner.canReplaceAtOnce else {
            // Without posix-rename there is an instant without the file, but never one with half of it.
            return ask({ .remove(id: $0, path: destination) }) { [self] answer in
                guard Self.isOK(answer) else {
                    return fail(failure(answer))
                }
                withoutAtomicReplace = true
                rename()
            }
        }
        ask({ .posixRename(id: $0, from: temporary, to: destination) }) { [self] answer in
            Self.isOK(answer) ? succeed() : fail(failure(answer))
        }
    }

    private func succeed() {
        temporaryMayExist = false
        finish(.success(CopyOutcome(
            bytes: size, placed: nil, wroteInPlace: inPlace, withoutAtomicReplace: withoutAtomicReplace, grew: false,
            remote: written, quarantined: false
        )))
    }

    // Ends the copy with a failure: the temporary file goes, unless the conversation broke and nothing more can be asked.
    private func fail(_ error: CopyError) {
        windingDown = true
        closeSource()
        var cleaning: [(UInt32) -> Request] = []
        var removing = false
        if !connectionBroken {
            if let handle {
                cleaning.append { .close(id: $0, handle: handle) }
            }
            if temporaryMayExist, !inPlace, error != .stopped {
                let temporary = temporary
                cleaning.append { .remove(id: $0, path: temporary) }
                removing = true
            }
        }
        handle = nil
        // The server is as it was only if nothing touched the destination and nothing of this copy may be left on it.
        let mayBeUntouched = !touchedDestination && !connectionBroken && error != .stopped && probe == nil && !leftOver
            && (!temporaryMayExist || removing)
        guard !cleaning.isEmpty else {
            return mayBeUntouched ? failUntouched(error) : finish(.failure(error))
        }
        askAll(cleaning) { [self] answers in
            let removed = !removing || Self.isOK(answers[answers.count - 1]) || Self.refusal(answers[answers.count - 1]) == .noSuchFile
            if mayBeUntouched, removed, !connectionBroken {
                return failUntouched(error)
            }
            finish(.failure(error))
        }
    }

    // Ends the copy with a failure that left the server as it was, and says so before it ends.
    private func failUntouched(_ error: CopyError) {
        runner.emit(.serverUntouched(tag: tag))
        finish(.failure(error))
    }

    // Ends a paused copy: the temporary file is forced to the server's disk and marked, so that a later copy only checks its end.
    private func pauseNow() {
        windingDown = true
        closeSource()
        guard let handle, !connectionBroken else {
            return finish(.failure(.stopped))
        }
        self.handle = nil
        guard !inPlace, runner.canSync else {
            return ask({ .close(id: $0, handle: handle) }) { [self] _ in finish(.failure(.stopped)) }
        }
        let marked = FileAttributes(times: pauseTimes)
        ask({ .fsync(id: $0, handle: handle) }) { [self] answer in
            guard Self.isOK(answer) else {
                // Not on the disk for sure, so not marked: a later copy reads it all back.
                return ask({ .close(id: $0, handle: handle) }) { [self] _ in finish(.failure(.stopped)) }
            }
            askAll([{ .fileSetStat(id: $0, handle: handle, attributes: marked) }, { .close(id: $0, handle: handle) }]) { [self] _ in
                finish(.failure(.stopped))
            }
        }
    }

    override func stopNow() {
        closeSource()
        if !connectionBroken {
            if let handle {
                discard { .close(id: $0, handle: handle) }
            }
            if temporaryMayExist, !inPlace {
                let temporary = temporary
                discard { .remove(id: $0, path: temporary) }
            }
            if let probe {
                discard { .remove(id: $0, path: probe) }
            }
        }
        handle = nil
        finish(.failure(.stopped))
    }

    private func closeSource() {
        if source >= 0 {
            Darwin.close(source)
            source = -1
        }
    }
}
