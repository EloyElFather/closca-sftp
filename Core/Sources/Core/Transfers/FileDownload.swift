// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// Downloads one file of the server into a folder of this Mac, through a partial file that is put in its place at the end.
///
/// Only what LSTAT (or STAT, for a link chosen directly) and then the open file call a regular
/// file is read, and never past the size it had when it was opened. The partial file is made with
/// the permissions of the original, so the umask cuts them, and is readable only by its owner
/// before the first byte. It carries a mark that says it is ours and how far it is safe to go on.
final class FileDownload: FileCopy {
    /// How often a download forces what it has to the disk and marks how far that goes.
    static let syncInterval: UInt64 = 64 * 1_024 * 1_024

    /// Without a known size, how much a download takes before it checks the free space again.
    static let stretch: UInt64 = 8 * 1_024 * 1_024

    /// The fewest bytes a download leaves free, on a small disk.
    static let smallestFloor: UInt64 = 16 * 1_024 * 1_024

    /// The most bytes a download leaves free, on a large disk.
    static let largestFloor: UInt64 = 1_024 * 1_024 * 1_024

    /// An answer with less than one part in this many of what its read asked for is short.
    static let shortShare = 16

    /// How many short answers in a row, none of them reaching the end of the file, make a download fail.
    static let mostShortAnswers = 64

    /// How many names it tries for its partial file before it gives up.
    static let partialAttempts = 8

    /// What the server asks a downloaded file to go through when it is opened: the quarantine of macOS.
    static let quarantineName = "com.apple.quarantine"

    private struct Partial {
        let name: FileName
        let descriptor: Int32
        let identity: LocalIdentity
    }

    private enum Probe {
        case notNeeded, waiting, sent, done
    }

    private var handle: [UInt8]?
    private var size: UInt64?
    private var times: FileAttributes.Times?
    // What FSTAT said of the original once it was open.
    private var remote: FileAttributes?
    private var originalPermissions: UInt32 = 0o644
    private var finalPermissions: UInt32?
    private var replacing: LocalIdentity?
    private var partial: Partial?
    private var window: DataWindow?
    private var allowedEnd: UInt64 = 0
    private var syncedUpTo: UInt64 = 0
    private var probe = Probe.notNeeded
    private var grew = false
    private var failed: CopyError?
    private var windingDown = false
    private var shortAnswers = 0

    private var folder: Int32 {
        request.localFolder.descriptor
    }

    /// Returns the bytes a download leaves free on a disk of this size: 2 % of it, never less than 16 MiB nor more than 1 GiB.
    static func floor(onDiskOf total: UInt64) -> UInt64 {
        min(largestFloor, max(smallestFloor, total / 50))
    }

    // Tells whether writing this many more bytes would leave the disk of the folder below its floor; a disk that does
    // not say its space is not checked.
    private func leavesTooLittle(writing bytes: UInt64) -> Bool {
        guard let space = runner.freeSpaceOf(folder) else {
            return false
        }
        let (needed, overflowed) = bytes.addingReportingOverflow(Self.floor(onDiskOf: space.total))
        return overflowed || space.free < needed
    }

    // MARK: Starting

    override func begin() {
        let found: LocalEntry?
        do {
            found = try request.localFolder.entry(named: request.localName)
        } catch {
            return finish(.failure(error as? CopyError ?? .local(EIO)))
        }
        if let found {
            switch found.kind {
            case .folder:
                return finish(.failure(.destinationIsFolder))
            case .link:
                return finish(.failure(.destinationIsLink))
            case .file, .other:
                guard found.kind == .file, case .local(let identity)? = request.replacing else {
                    return finish(.failure(.destinationExists))
                }
                guard identity == found.identity else {
                    return finish(.failure(.destinationChanged))
                }
                replacing = identity
                finalPermissions = found.permissions & 0o777
            }
        }
        let path = remotePath
        let follows = request.followsLink
        ask({ follows ? .stat(id: $0, path: path) : .linkStat(id: $0, path: path) }) { [self] answer in
            guard case .success(.attributes(_, let attributes)) = answer else {
                return finish(.failure(failure(answer)))
            }
            guard Self.kind(attributes) == Self.regularFile else {
                return finish(.failure(.notRegularFile))
            }
            open()
        }
    }

    private func open() {
        let path = remotePath
        ask({ .open(id: $0, path: path, flags: [.read], attributes: FileAttributes()) }) { [self] answer in
            guard case .success(.handle(_, let opened)) = answer else {
                return finish(.failure(failure(answer)))
            }
            handle = opened
            ask({ .fileStat(id: $0, handle: opened) }) { [self] answer in
                guard case .success(.attributes(_, let attributes)) = answer else {
                    return close(failing: failure(answer))
                }
                // What was opened may not be what LSTAT saw a moment before.
                if let kind = Self.kind(attributes), kind != Self.regularFile {
                    return close(failing: .notRegularFile)
                }
                size = attributes.size
                times = attributes.times
                remote = attributes
                originalPermissions = (attributes.permissions ?? 0o644) & 0o777
                runner.emit(.started(tag: tag, size: size))
                // A file larger than its limit is not asked for at all, and leaves nothing.
                if let limit = request.byteLimit, let size, size > limit {
                    return close(failing: .tooLarge)
                }
                choosePartial()
            }
        }
    }

    // Finds a partial file of ours to go on from, or the name for a new one; a file that is not ours is never touched.
    private func choosePartial() {
        guard !isPausing else {
            return close(failing: .stopped)
        }
        var free: FileName?
        var ours: (partial: Partial, record: ResumeRecord)?
        for attempt in 0..<Self.partialAttempts {
            let name = PartialName.local(for: request.localName, attempt: attempt)
            let found: LocalEntry?
            do {
                found = try request.localFolder.entry(named: name)
            } catch {
                continue
            }
            guard let found else {
                free = free ?? name
                continue
            }
            if ours == nil, found.kind == .file, !runner.claimed.contains(found.identity), let opened = openOurs(name) {
                ours = opened
            }
        }
        if let ours {
            runner.claimed.insert(ours.partial.identity)
            runner.emit(.partial(tag: tag, identity: ours.partial.identity))
            partial = ours.partial
            let record = ours.record
            // A mark that says more is safe than the file has is caught by the comparison: past the end, nothing matches.
            if request.resume, let size, let handle, record.size == size, record.modified == (times?.modified ?? 0) {
                let checked = min(record.safe, 65_536)
                compare(record.safe - checked..<record.safe, of: handle, with: ours.partial.descriptor) { [self] difference in
                    guard !connectionBroken else {
                        return windDown(.remote(.connectionClosed))
                    }
                    guard !isPausing else {
                        return windDown(.stopped)
                    }
                    start(from: difference == record.safe ? record.safe : 0, making: nil)
                }
                return
            }
            // Ours, but not one to go on from: it is made again from nothing, under the same name.
            letGoOfPartial(removing: true)
            free = ours.partial.name
        }
        guard let free else {
            return close(failing: .local(EEXIST))
        }
        start(from: 0, making: free)
    }

    // Opens a partial file and returns it if it carries our mark.
    private func openOurs(_ name: FileName) -> (partial: Partial, record: ResumeRecord)? {
        let descriptor = LocalFolder.withName(name) { openat(folder, $0, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else {
            return nil
        }
        var info = stat()
        var bytes = [UInt8](repeating: 0, count: 32)
        let length = fgetxattr(descriptor, ResumeRecord.attributeName, &bytes, bytes.count, 0, 0)
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, length >= 0,
              let record = ResumeRecord(bytes: Array(bytes.prefix(length))) else {
            Darwin.close(descriptor)
            return nil
        }
        return (Partial(name: name, descriptor: descriptor, identity: LocalIdentity(info)), record)
    }

    // Checks the free space, makes the partial file if it is new, and starts asking for data from an offset.
    private func start(from offset: UInt64, making name: FileName?) {
        // What is left to write, or the first stretch without a size, has to leave the floor free.
        let left = size.map { $0 > offset ? $0 - offset : 0 } ?? Self.stretch
        if leavesTooLittle(writing: left) {
            return windDown(.noSpace)
        }
        if size == nil {
            allowedEnd = Self.stretch
        }
        if let name {
            // Nothing had the name a moment ago; making it only if it is still free, and never through a link, closes the gap.
            let descriptor = LocalFolder.withName(name) {
                openat(folder, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(originalPermissions))
            }
            guard descriptor >= 0 else {
                return windDown(.local(errno))
            }
            var info = stat()
            fstat(descriptor, &info)
            partial = Partial(name: name, descriptor: descriptor, identity: LocalIdentity(info))
            runner.claimed.insert(LocalIdentity(info))
            runner.emit(.partial(tag: tag, identity: LocalIdentity(info)))
            if finalPermissions == nil {
                finalPermissions = UInt32(info.st_mode) & 0o777
            }
            // Nobody else may read it from its first byte on; the permissions it came out with are given back at the end.
            guard fchmod(descriptor, 0o600) == 0 else {
                return windDown(.local(errno))
            }
        } else if finalPermissions == nil {
            finalPermissions = learnPermissions()
        }
        guard let partial, ftruncate(partial.descriptor, off_t(offset)) == 0 else {
            return windDown(.local(errno))
        }
        mark(safe: offset)
        syncedUpTo = offset
        // Without a size, a limit still bounds what is asked for: one byte past it tells the file is larger.
        let end = size ?? request.byteLimit.flatMap { $0 < .max ? $0 + 1 : nil }
        window = DataWindow(from: offset, to: end, chunk: runner.readPiece)
        confirmed = offset
        if offset > 0 {
            reportProgress()
        }
        probe = (size ?? 0) > 0 ? .waiting : .notNeeded
        settle()
    }

    // Learns what the umask does to the original's permissions, making and removing an empty file.
    private func learnPermissions() -> UInt32 {
        let name = PartialName.local(for: request.localName, attempt: Int.random(in: 1_000...Int(Int32.max)))
        let descriptor = LocalFolder.withName(name) {
            openat(folder, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(originalPermissions))
        }
        guard descriptor >= 0 else {
            return originalPermissions & 0o755
        }
        defer {
            LocalFolder.withName(name) { _ = unlinkat(folder, $0, 0) }
            Darwin.close(descriptor)
        }
        var info = stat()
        fstat(descriptor, &info)
        return UInt32(info.st_mode) & 0o777
    }

    // MARK: Reading

    override func sendData() -> Bool {
        if super.sendData() {
            return true
        }
        guard var window, let handle, failed == nil, !connectionBroken, !windingDown else {
            return false
        }
        if probe == .waiting, window.isHandedOut, let size {
            probe = .sent
            askForData(cost: 1, { .read(id: $0, handle: handle, offset: size, length: 1) }) { [self] answer in
                probed(answer)
            }
            return true
        }
        guard !isPausing, runner.hasRoom(for: window.chunk) else {
            return false
        }
        if size == nil, window.next >= allowedEnd {
            guard !leavesTooLittle(writing: Self.stretch) else {
                failed = .noSpace
                settle()
                return false
            }
            allowedEnd += Self.stretch
        }
        guard let piece = window.take(span: CopyRunner.maxSpan) else {
            return false
        }
        self.window = window
        askForData(cost: piece.count, { .read(id: $0, handle: handle, offset: piece.lowerBound, length: UInt32(piece.count)) }) { [self] answer in
            read(piece, answer)
        }
        return true
    }

    private func read(_ piece: Range<UInt64>, _ answer: Result<Response, any Error>) {
        guard var window, let partial else {
            return
        }
        window.answered(piece)
        // More than the limit came: none of it is written, and the copy fails without its partial file.
        if case .success(.data(_, let data)) = answer, let limit = request.byteLimit,
           UInt64(data.count) > limit - min(limit, piece.lowerBound) {
            failed = failed ?? .tooLarge
            self.window = window
            return settle()
        }
        switch answer {
        case .success(.data(_, let data)) where !data.isEmpty:
            // Data past where the server said the file ends is not written. Pieces never overlap and an end is
            // learned where a piece starts, so a piece that starts before the end never reaches past it.
            let end = window.end ?? .max
            if piece.lowerBound < end {
                do {
                    try Self.writeFully(partial.descriptor, data, at: piece.lowerBound)
                    confirmed += UInt64(data.count)
                    window.askAgain(piece.lowerBound + UInt64(data.count)..<piece.upperBound)
                    reportProgress()
                } catch {
                    failed = failed ?? (error as? CopyError ?? .local(EIO))
                }
                countShort(data.count, of: piece)
            }
        case .success(.data), .success(.status(_, .endOfFile, _, _)):
            // An empty answer counts as the end too, or a server could make it ask again forever.
            if let size {
                if piece.lowerBound < size {
                    failed = failed ?? .sourceShrank
                }
            } else {
                window.end(at: piece.lowerBound)
            }
        default:
            failed = failed ?? failure(answer)
        }
        self.window = window
        if failed == nil, !isPausing, window.low >= syncedUpTo + Self.syncInterval {
            mark(safe: window.low, forcing: true)
        }
        settle()
    }

    // Counts the answers in a row that bring less than a sixteenth of what was asked: a server that does it again and
    // again would keep the download asking a few bytes at a time for ever. One that is not short starts the count
    // again. No piece asks past a known size, so the last answer of a file is short only if the server made it so.
    private func countShort(_ count: Int, of piece: Range<UInt64>) {
        guard count * Self.shortShare < piece.count else {
            shortAnswers = 0
            return
        }
        shortAnswers += 1
        if shortAnswers >= Self.mostShortAnswers {
            failed = failed ?? .serverStalls
        }
    }

    private func probed(_ answer: Result<Response, any Error>) {
        switch answer {
        case .success(.data(_, let data)):
            grew = !data.isEmpty
        case .success(.status):
            break
        default:
            failed = failed ?? failure(answer)
        }
        probe = .done
        settle()
    }

    override func settle() {
        guard !windingDown, result == nil, !isComparing, let window, window.isIdle, probe != .sent else {
            return
        }
        if let failed {
            return windDown(failed)
        }
        if window.isComplete {
            if probe != .waiting {
                finishReading(length: window.end ?? 0)
            }
            return
        }
        if isPausing {
            windDown(.stopped)
        }
    }

    // MARK: Ending

    // Ends the copy with a failure or a pause: the partial file is kept to go on from, unless it cannot be used.
    private func windDown(_ error: CopyError) {
        windingDown = true
        let keeps: Bool
        switch error {
        case .stopped, .sourceShrank, .remote:
            keeps = true
        default:
            keeps = false
        }
        if keeps, let window {
            mark(safe: window.low, forcing: true)
        }
        letGoOfPartial(removing: !keeps)
        close(failing: error)
    }

    private func close(failing error: CopyError) {
        windingDown = true
        guard let handle, !connectionBroken else {
            letGoOfPartial(removing: false)
            return finish(.failure(error))
        }
        self.handle = nil
        ask({ .close(id: $0, handle: handle) }) { [self] _ in
            letGoOfPartial(removing: false)
            finish(.failure(error))
        }
    }

    private func finishReading(length: UInt64) {
        windingDown = true
        guard let handle else {
            return
        }
        self.handle = nil
        ask({ .close(id: $0, handle: handle) }) { [self] _ in
            // Every byte is here: whatever the server says to CLOSE does not change them.
            place(length: length)
        }
    }

    private func place(length: UInt64) {
        guard let partial else {
            return
        }
        // A second barrier: the partial file was cut to where the copy started, and nothing is written past the end.
        var info = stat()
        guard fstat(partial.descriptor, &info) == 0, UInt64(info.st_size) == length else {
            letGoOfPartial(removing: true)
            return finish(.failure(.sizeMismatch))
        }
        fremovexattr(partial.descriptor, ResumeRecord.attributeName, 0)
        let quarantined = Self.quarantine(partial.descriptor)
        // A private copy is readable only by its owner, whatever the original's permissions or those of the file it replaces.
        if request.privateCopy {
            finalPermissions = 0o600
        }
        guard fchmod(partial.descriptor, mode_t(finalPermissions ?? originalPermissions & 0o755)) == 0 else {
            let code = errno
            letGoOfPartial(removing: true)
            return finish(.failure(.local(code)))
        }
        if let times {
            var both = [
                timespec(tv_sec: Int(times.accessed), tv_nsec: 0),
                timespec(tv_sec: Int(times.modified), tv_nsec: 0),
            ]
            futimens(partial.descriptor, &both)
        }
        // The partial file is placed by its name: the name has to be still the file that was written.
        guard holdsPartial(partial) else {
            letGoOfPartial(removing: false)
            return finish(.failure(.partialReplaced))
        }
        if let error = putInPlace(partial.name) {
            letGoOfPartial(removing: true)
            return finish(.failure(error))
        }
        letGoOfPartial(removing: false)
        finish(.success(CopyOutcome(
            bytes: length, placed: partial.identity, wroteInPlace: false, withoutAtomicReplace: false, grew: grew,
            remote: remote, quarantined: quarantined
        )))
    }

    // Gives the partial file the name of the destination: without replacing anything, or replacing only the file the person chose.
    private func putInPlace(_ name: FileName) -> CopyError? {
        let target = request.localName
        if let replacing {
            switch entry(target) {
            case .success(nil):
                break
            case .success(let found?):
                guard found.kind == .file, found.identity == replacing else {
                    return Self.blocked(by: found, otherwise: .destinationChanged)
                }
                let renamed = LocalFolder.withName(name) { old in LocalFolder.withName(target) { renameat(folder, old, folder, $0) } }
                return renamed == 0 ? nil : .local(errno)
            case .failure(let error):
                return error
            }
        }
        let renamed = LocalFolder.withName(name) { old in
            LocalFolder.withName(target) { renameatx_np(folder, old, folder, $0, UInt32(RENAME_EXCL)) }
        }
        guard renamed != 0 else {
            return nil
        }
        let code = errno
        if code == ENOTSUP, case .success(nil) = entry(target) {
            // A disk that cannot rename without replacing: it was checked a moment ago that nothing has the name.
            let fallback = LocalFolder.withName(name) { old in LocalFolder.withName(target) { renameat(folder, old, folder, $0) } }
            return fallback == 0 ? nil : .local(errno)
        }
        if code == EEXIST || code == ENOTSUP, case .success(let found?) = entry(target) {
            return Self.blocked(by: found, otherwise: .destinationExists)
        }
        return .local(code)
    }

    private func entry(_ name: FileName) -> Result<LocalEntry?, CopyError> {
        do {
            return .success(try request.localFolder.entry(named: name))
        } catch {
            return .failure(error as? CopyError ?? .local(EIO))
        }
    }

    private static func blocked(by found: LocalEntry, otherwise: CopyError) -> CopyError {
        switch found.kind {
        case .folder:
            .destinationIsFolder
        case .link:
            .destinationIsLink
        case .file, .other:
            otherwise
        }
    }

    override func stopNow() {
        if let handle, !connectionBroken {
            discard { .close(id: $0, handle: handle) }
        }
        handle = nil
        letGoOfPartial(removing: true)
        finish(.failure(.stopped))
    }

    // MARK: The partial file

    // Writes the mark of the partial file, after forcing to the disk what it says is safe if asked.
    private func mark(safe: UInt64, forcing: Bool = false) {
        guard let partial else {
            return
        }
        if forcing {
            Self.forceToDisk(partial.descriptor)
            syncedUpTo = safe
        }
        let bytes = ResumeRecord(size: size ?? .max, modified: times?.modified ?? 0, safe: safe).bytes
        fsetxattr(partial.descriptor, ResumeRecord.attributeName, bytes, bytes.count, 0, 0)
    }

    // Tells whether the name of the partial file is still the file this copy has open; a moment can pass before it is used.
    private func holdsPartial(_ partial: Partial) -> Bool {
        guard let found = try? request.localFolder.entry(named: partial.name) else {
            return false
        }
        return found.kind == .file && found.identity == partial.identity
    }

    private func letGoOfPartial(removing: Bool) {
        guard let partial else {
            return
        }
        // Only the file that was written goes: something else that took its name meanwhile stays.
        if removing, holdsPartial(partial) {
            LocalFolder.withName(partial.name) { _ = unlinkat(folder, $0, 0) }
        }
        Darwin.close(partial.descriptor)
        runner.claimed.remove(partial.identity)
        self.partial = nil
    }

    // Marks a downloaded file the way macOS marks what a browser downloads, so that opening it goes through Gatekeeper;
    // tells whether the mark was set.
    private static func quarantine(_ descriptor: Int32) -> Bool {
        let seconds = String(UInt32(truncatingIfNeeded: time(nil)), radix: 16)
        let value = Array("0081;\(String(repeating: "0", count: 8 - seconds.count))\(seconds);;".utf8)
        return fsetxattr(descriptor, quarantineName, value, value.count, 0, 0) == 0
    }
}
