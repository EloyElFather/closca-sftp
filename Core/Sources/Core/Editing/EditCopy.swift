// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// What a snapshot of the file of a copy found.
public enum Snapshot: Equatable, Sendable {
    /// `outgoing` holds the file as it was, with this many bytes.
    case taken(size: UInt64)
    /// `file/<name>` is not there.
    case missing
    /// What is there is a link, a folder or anything but a regular file.
    case notRegularFile
    /// Its inode, its size or its modification time moved during the clone: nothing was kept.
    case changedWhileCopying
    /// The record says an upload began: `outgoing` is the snapshot it sends, and nothing was taken.
    case uploadPending
}

/// What tells one snapshot in `outgoing` from another: its disk, its inode, its size and its date of change.
public struct SnapshotIdentity: Equatable, Sendable {
    /// Its size in bytes.
    public let size: UInt64
    /// Its date of change in seconds since 1970, or `nil` if it does not fit in the 32 bits of SFTP v3.
    public let modified: UInt32?
    let device: Int32
    let inode: UInt64
    let seconds: Int
    let nanoseconds: Int

    init(_ info: stat) {
        size = UInt64(max(0, info.st_size))
        modified = UInt32(exactly: info.st_mtimespec.tv_sec)
        device = info.st_dev
        inode = info.st_ino
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}

/// One copy: its folder and its lock, held while this lives.
///
/// Everything in it is reached by name from its open folder, never following a link. Of what is in `file/`, only
/// `file/<name>` is ever read: it is opened first, checked to be a regular file, and cloned from that open file. Each
/// file the copy writes goes first to `<name>.new` and takes its place with a rename, so a failure leaves the one before.
public final class EditCopy: @unchecked Sendable {
    static let recordName = Array("record.json".utf8)
    static let lockName = Array("lock".utf8)
    static let baseName = Array("base".utf8)
    static let outgoingName = Array("outgoing".utf8)
    static let filesName = Array("file".utf8)

    /// What a file being written in place of another is called until it is whole: `<name>.new`.
    static let newSuffix = Array(".new".utf8)

    /// The bytes read or written at once when copying and comparing.
    static let chunk = 1 << 16

    /// The most folders inside one another that removing a copy goes into.
    static let deepest = 32

    /// The name of its folder: 32 lowercase hex digits.
    public let id: String

    /// The absolute path of `file/<name>`: what the editor opens.
    public let filePath: [UInt8]

    /// `file/`, where `FileDownload` writes.
    public let fileFolder: LocalFolder

    /// What `record.json` holds, as this copy last wrote or read it.
    public var record: EditRecord {
        recordLock.withLock { current }
    }

    /// Runs between the two looks of a snapshot, for a test to change the file meanwhile.
    var whileCloning: () -> Void = {}

    /// Runs as `promoteOutgoing` starts, before it looks, for a test to take a snapshot meanwhile.
    var beforePromoting: () -> Void = {}

    private let store: EditStore
    private let folder: Int32
    private let lock: Int32
    private let recordLock = NSLock()
    private var current: EditRecord
    // One operation at a time, and none once the descriptors are closed: their numbers may belong to other files then.
    private let use = NSLock()
    private var released = false

    /// Takes a copy whose folder, lock and `file/` are open, with the lock taken; it closes them when it ends.
    init(store: EditStore, id: String, folder: Int32, lock: Int32, files: Int32, record: EditRecord) {
        self.store = store
        self.id = id
        self.folder = folder
        self.lock = lock
        let filesPath = store.path + [0x2F] + Array(id.utf8) + [0x2F] + Self.filesName
        fileFolder = LocalFolder(descriptor: files, path: filesPath)
        filePath = filesPath + [0x2F] + record.name.bytes
        current = record
    }

    deinit {
        release()
    }

    /// Writes `record.json` whole: a temporary file of 600 and a rename.
    ///
    /// A record that reading would refuse is never written.
    ///
    /// - Throws: `EditRecordError` for such a record, or `POSIXError`.
    public func save(_ record: EditRecord) throws {
        let bytes = record.encoded()
        _ = try EditRecord(decoding: bytes)
        try withOpen {
            try Self.write(bytes, as: Self.recordName, in: folder)
        }
        recordLock.withLock { current = record }
    }

    /// Clones `file/<name>` to `base`, after a download.
    ///
    /// - Throws: `POSIXError`; `EFTYPE` if it is not a regular file and `ENOENT` if it is not there.
    public func makeBase() throws {
        try withOpen {
            let (source, info) = try Self.openFile(record.name.bytes, in: fileFolder.descriptor)
            defer { close(source) }
            let temporary = Self.baseName + Self.newSuffix
            try Self.clone(source, size: info.st_size, to: temporary, in: folder)
            try Self.place(temporary, as: Self.baseName, in: folder)
        }
    }

    /// Opens `file/<name>` without following links and only if it is a regular file, clones it from that descriptor
    /// to `outgoing` (a copy where the disk takes no clones), and checks it did not change meanwhile.
    ///
    /// The `outgoing` there was stays until the new one is whole and checked. While the record says an upload began,
    /// `outgoing` is the snapshot that upload sends, and that its temporary file on the server is named after: it is
    /// left as it is.
    ///
    /// - Throws: `POSIXError`.
    public func snapshot() throws -> Snapshot {
        try withOpen {
            guard !record.state.isUploading else {
                return .uploadPending
            }
            let name = record.name.bytes
            let source: Int32
            let before: stat
            switch try Self.openRegular(name, in: fileFolder.descriptor) {
            case .missing:
                return .missing
            case .notRegular:
                return .notRegularFile
            case .file(let opened, let info):
                source = opened
                before = info
            }
            defer { close(source) }
            let temporary = Self.outgoingName + Self.newSuffix
            try Self.clone(source, size: before.st_size, to: temporary, in: folder)
            whileCloning()
            var after = stat()
            let looked = Self.withName(name) { fstatat(fileFolder.descriptor, $0, &after, AT_SYMLINK_NOFOLLOW) } == 0
            guard looked, Self.same(before, after) else {
                Self.unlink(temporary, in: folder)
                return .changedWhileCopying
            }
            try Self.place(temporary, as: Self.outgoingName, in: folder)
            return .taken(size: UInt64(before.st_size))
        }
    }

    /// The name of the snapshot an upload sends, in the folder `snapshotFolder()` opens.
    public static let snapshotName = FileName(outgoingName)!

    /// Opens the folder of the copy again, to upload `outgoing` from it; what it returns closes it when it ends.
    ///
    /// - Throws: `POSIXError`.
    public func snapshotFolder() throws -> LocalFolder {
        try withOpen {
            let again = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard again >= 0 else {
                throw Self.failure(errno)
            }
            return LocalFolder(descriptor: again, path: store.path + [0x2F] + Array(id.utf8))
        }
    }

    /// Reads up to `length` bytes from the start of `file/<name>`, opened without following links and only if it is a
    /// regular file.
    ///
    /// - Throws: `POSIXError`; `ENOENT` if it is not there and `EFTYPE` if it is not a regular file.
    public func fileStart(_ length: Int) throws -> [UInt8] {
        try withOpen {
            let (file, _) = try Self.openFile(record.name.bytes, in: fileFolder.descriptor)
            defer { close(file) }
            var start = [UInt8](repeating: 0, count: max(0, length))
            let read = try Self.readFully(file, into: &start, at: 0)
            return Array(start.prefix(read))
        }
    }

    /// Tells whether `outgoing` differs from `base`: size first, then the bytes. No `base` counts as different.
    ///
    /// - Throws: `POSIXError`; `ENOENT` if there is no `outgoing`.
    public func outgoingDiffers() throws -> Bool {
        try withOpen {
            let (outgoing, _) = try Self.openFile(Self.outgoingName, in: folder)
            defer { close(outgoing) }
            guard case .file(let base, _) = try Self.openRegular(Self.baseName, in: folder) else {
                return true
            }
            defer { close(base) }
            return try !Self.equal(outgoing, base)
        }
    }

    /// Tells whether `file/<name>` is the same as `base` now: a file that is missing or is not a regular file is not.
    ///
    /// - Throws: `POSIXError`.
    public func fileMatchesBase() throws -> Bool {
        try withOpen {
            try Self.matches(record.name.bytes, in: fileFolder.descriptor, baseIn: folder)
        }
    }

    /// Removes `outgoing`, if it is there.
    ///
    /// - Throws: `POSIXError`.
    public func removeOutgoing() throws {
        try withOpen {
            guard Self.withName(Self.outgoingName, { unlinkat(folder, $0, 0) }) == 0 || errno == ENOENT else {
                throw Self.failure(errno)
            }
        }
    }

    /// What identifies `outgoing` now, or `nil` if there is none.
    ///
    /// - Throws: `POSIXError`.
    public func snapshotIdentity() throws -> SnapshotIdentity? {
        try withOpen {
            try Self.outgoingIdentity(in: folder)
        }
    }

    /// Puts `outgoing` in the place of `base` if it is still the snapshot `sent` identifies; returns whether it did.
    ///
    /// The look and the rename go together, so no snapshot taken meanwhile becomes the base without being uploaded.
    ///
    /// - Throws: `POSIXError`.
    public func promoteOutgoing(ifStill sent: SnapshotIdentity) throws -> Bool {
        beforePromoting()
        return try withOpen {
            guard try Self.outgoingIdentity(in: folder) == sent else {
                return false
            }
            try Self.rename(Self.outgoingName, to: Self.baseName, in: folder)
            return true
        }
    }

    // What identifies `outgoing` of an open copy, not following a link, or `nil` if there is none.
    private static func outgoingIdentity(in folder: Int32) throws -> SnapshotIdentity? {
        var info = stat()
        guard withName(outgoingName, { fstatat(folder, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            guard errno == ENOENT else {
                throw failure(errno)
            }
            return nil
        }
        return SnapshotIdentity(info)
    }

    /// The newest change, of contents or of status, among `record.json`, `file/` and what is in `file/`.
    ///
    /// - Throws: `POSIXError`.
    public func lastTouched() throws -> Date {
        try withOpen {
            var newest = timespec(tv_sec: 0, tv_nsec: 0)
            var info = stat()
            guard Self.withName(Self.recordName, { fstatat(folder, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 || errno == ENOENT else {
                throw Self.failure(errno)
            }
            newest = Self.newer(newest, info)
            guard fstat(fileFolder.descriptor, &info) == 0 else {
                throw Self.failure(errno)
            }
            newest = Self.newer(newest, info)
            for name in try Self.names(in: fileFolder.descriptor) {
                guard Self.withName(name, { fstatat(fileFolder.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                    continue
                }
                newest = Self.newer(newest, info)
            }
            return Date(timeIntervalSince1970: TimeInterval(newest.tv_sec) + TimeInterval(newest.tv_nsec) / 1e9)
        }
    }

    /// Removes what is in `file/` (never following a link out of it), the files and the folder; lets go of the lock.
    ///
    /// The lock is let go also if something cannot be removed; `record.json` and the lock go last.
    ///
    /// - Throws: `POSIXError`.
    public func remove() throws {
        try withOpen {
            defer { letGo() }
            try Self.removeEverything(in: folder, depth: 0, keeping: [Self.recordName, Self.lockName])
            for name in [Self.recordName, Self.lockName] {
                guard Self.withName(name, { unlinkat(folder, $0, 0) }) == 0 || errno == ENOENT else {
                    throw Self.failure(errno)
                }
            }
            guard Self.withName(Array(id.utf8), { unlinkat(store.descriptor, $0, AT_REMOVEDIR) }) == 0 else {
                throw Self.failure(errno)
            }
        }
    }

    /// Lets go of the lock and the folder without removing anything.
    public func release() {
        use.withLock {
            letGo()
        }
    }

    // MARK: - Using the folder

    private func withOpen<Result>(_ body: () throws -> Result) throws -> Result {
        use.lock()
        defer { use.unlock() }
        guard !released else {
            throw POSIXError(.EBADF)
        }
        return try body()
    }

    private func letGo() {
        guard !released else {
            return
        }
        released = true
        close(lock)
        close(folder)
    }

    // MARK: - Calls on open folders, shared with the store

    /// Calls a function with a name as a C string.
    static func withName<Result>(_ name: [UInt8], _ body: (UnsafePointer<CChar>) -> Result) -> Result {
        (name + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { body($0.baseAddress!) }
        }
    }

    static func failure(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// What opening a name to read found.
    enum Opened {
        case file(Int32, stat)
        case missing
        case notRegular
    }

    /// Opens a name of a folder to read, without following a link and only if it is a regular file.
    ///
    /// It does not wait: a named pipe in its place is refused, not waited on.
    ///
    /// - Throws: `POSIXError` for anything but a missing name or one that is not a regular file.
    static func openRegular(_ name: [UInt8], in folder: Int32) throws -> Opened {
        let descriptor = withName(name) { openat(folder, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC) }
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT {
                return .missing
            }
            // A link, or something open refuses, such as a socket.
            var info = stat()
            let looked = withName(name) { fstatat(folder, $0, &info, AT_SYMLINK_NOFOLLOW) } == 0
            if code == ELOOP || (looked && info.st_mode & S_IFMT != S_IFREG) {
                return .notRegular
            }
            throw failure(code)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw failure(code)
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            return .notRegular
        }
        return .file(descriptor, info)
    }

    /// Opens a name that must be a regular file.
    ///
    /// - Throws: `POSIXError`; `ENOENT` if it is missing and `EFTYPE` if it is not a regular file.
    static func openFile(_ name: [UInt8], in folder: Int32) throws -> (Int32, stat) {
        switch try openRegular(name, in: folder) {
        case .file(let descriptor, let info):
            (descriptor, info)
        case .missing:
            throw POSIXError(.ENOENT)
        case .notRegular:
            throw POSIXError(.EFTYPE)
        }
    }

    /// Tells whether two looks at a file see the same file with the same contents: inode, size and modification time.
    static func same(_ before: stat, _ after: stat) -> Bool {
        before.st_dev == after.st_dev && before.st_ino == after.st_ino && before.st_size == after.st_size
            && before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec
            && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
    }

    /// Makes a name of a folder a clone of an open file, in 600; where the disk takes no clones, a copy of its first
    /// `size` bytes. Whatever had that name is removed first.
    ///
    /// - Throws: `POSIXError`.
    static func clone(_ source: Int32, size: off_t, to name: [UInt8], in folder: Int32) throws {
        unlink(name, in: folder)
        if withName(name, { fclonefileat(source, folder, $0, 0) }) != 0 {
            let code = errno
            guard code == ENOTSUP else {
                throw failure(code)
            }
            try copy(source, size: size, to: name, in: folder)
        }
        let made = withName(name) { openat(folder, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard made >= 0 else {
            let code = errno
            unlink(name, in: folder)
            throw failure(code)
        }
        defer { close(made) }
        guard fchmod(made, 0o600) == 0 else {
            let code = errno
            unlink(name, in: folder)
            throw failure(code)
        }
    }

    // Writes the first `size` bytes of an open file to a new file, made in 600.
    private static func copy(_ source: Int32, size: off_t, to name: [UInt8], in folder: Int32) throws {
        let target = withName(name) { openat(folder, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        guard target >= 0 else {
            throw failure(errno)
        }
        var buffer = [UInt8](repeating: 0, count: chunk)
        var offset: off_t = 0
        var code: Int32?
        copying: while offset < size {
            let wanted = Int(min(off_t(chunk), size - offset))
            let got = buffer.withUnsafeMutableBytes { pread(source, $0.baseAddress, wanted, offset) }
            if got < 0 {
                guard errno == EINTR else {
                    code = errno
                    break
                }
                continue
            }
            if got == 0 {
                break
            }
            var written = 0
            while written < got {
                let count = buffer.withUnsafeBytes { pwrite(target, $0.baseAddress! + written, got - written, offset + off_t(written)) }
                if count < 0 {
                    guard errno == EINTR else {
                        code = errno
                        break copying
                    }
                    continue
                }
                written += count
            }
            offset += off_t(got)
        }
        close(target)
        if let code {
            unlink(name, in: folder)
            throw failure(code)
        }
    }

    /// Writes bytes to a new file of 600, forced to the disk, and puts it in the place of a name.
    ///
    /// - Throws: `POSIXError`.
    static func write(_ bytes: [UInt8], as name: [UInt8], in folder: Int32) throws {
        let temporary = name + newSuffix
        unlink(temporary, in: folder)
        let descriptor = withName(temporary) { openat(folder, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        guard descriptor >= 0 else {
            throw failure(errno)
        }
        var code: Int32?
        if fchmod(descriptor, 0o600) != 0 {
            code = errno
        }
        var written = 0
        while code == nil, written < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + written, $0.count - written) }
            if count < 0 {
                if errno != EINTR {
                    code = errno
                }
                continue
            }
            written += count
        }
        if code == nil, fsync(descriptor) != 0 {
            code = errno
        }
        if close(descriptor) != 0, code == nil {
            code = errno
        }
        if let code {
            unlink(temporary, in: folder)
            throw failure(code)
        }
        try place(temporary, as: name, in: folder)
    }

    /// Renames a name of a folder over another of the same folder.
    ///
    /// - Throws: `POSIXError`.
    static func rename(_ name: [UInt8], to other: [UInt8], in folder: Int32) throws {
        let renamed = withName(name) { from in
            withName(other) { to in renameat(folder, from, folder, to) }
        }
        guard renamed == 0 else {
            throw failure(errno)
        }
    }

    // Puts a temporary file in the place of a name, and removes it if it cannot.
    private static func place(_ temporary: [UInt8], as name: [UInt8], in folder: Int32) throws {
        do {
            try rename(temporary, to: name, in: folder)
        } catch {
            unlink(temporary, in: folder)
            throw error
        }
    }

    /// Removes a name of a folder that is not a folder, if it is there.
    static func unlink(_ name: [UInt8], in folder: Int32) {
        _ = withName(name) { unlinkat(folder, $0, 0) }
    }

    /// Tells whether two open files have the same bytes: the sizes first, then every byte.
    ///
    /// - Throws: `POSIXError`.
    static func equal(_ first: Int32, _ second: Int32) throws -> Bool {
        var one = stat()
        var other = stat()
        guard fstat(first, &one) == 0, fstat(second, &other) == 0 else {
            throw failure(errno)
        }
        guard one.st_size == other.st_size else {
            return false
        }
        var left = [UInt8](repeating: 0, count: chunk)
        var right = [UInt8](repeating: 0, count: chunk)
        var offset: off_t = 0
        while true {
            let got = try readFully(first, into: &left, at: offset)
            let also = try readFully(second, into: &right, at: offset)
            guard got == also, memcmp(left, right, got) == 0 else {
                return false
            }
            if got == 0 {
                return true
            }
            offset += off_t(got)
        }
    }

    // Reads up to a whole buffer from an offset, as much as there is.
    private static func readFully(_ descriptor: Int32, into buffer: inout [UInt8], at offset: off_t) throws -> Int {
        var filled = 0
        while filled < buffer.count {
            let got = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + filled, $0.count - filled, offset + off_t(filled)) }
            if got < 0 {
                guard errno == EINTR else {
                    throw failure(errno)
                }
                continue
            }
            if got == 0 {
                break
            }
            filled += got
        }
        return filled
    }

    /// Tells whether a file of `file/` has the bytes of the `base` of its copy; a missing file or base, or one that is
    /// not a regular file, does not.
    ///
    /// - Throws: `POSIXError`.
    static func matches(_ name: [UInt8], in files: Int32, baseIn folder: Int32) throws -> Bool {
        guard case .file(let file, _) = try openRegular(name, in: files) else {
            return false
        }
        defer { close(file) }
        guard case .file(let base, _) = try openRegular(baseName, in: folder) else {
            return false
        }
        defer { close(base) }
        return try equal(file, base)
    }

    /// The names in an open folder, without `.` and `..`, up to a number of them.
    ///
    /// - Throws: `POSIXError`.
    static func names(in folder: Int32, upTo limit: Int = .max) throws -> [[UInt8]] {
        // A folder opened again has its own place in the listing.
        let descriptor = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw failure(errno)
        }
        guard let listing = fdopendir(descriptor) else {
            let code = errno
            close(descriptor)
            throw failure(code)
        }
        defer { closedir(listing) }
        var names: [[UInt8]] = []
        while names.count < limit, let entry = readdir(listing) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix(length)) }
            if name != [0x2E], name != [0x2E, 0x2E] {
                names.append(name)
            }
        }
        return names
    }

    /// Removes everything in an open folder but some names, going into folders and never following a link.
    ///
    /// - Throws: `POSIXError`; `ELOOP` past `deepest` folders.
    static func removeEverything(in folder: Int32, depth: Int, keeping kept: Set<[UInt8]> = []) throws {
        guard depth < deepest else {
            throw POSIXError(.ELOOP)
        }
        for name in try names(in: folder) where !kept.contains(name) {
            var info = stat()
            guard withName(name, { fstatat(folder, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                guard errno == ENOENT else {
                    throw failure(errno)
                }
                continue
            }
            if info.st_mode & S_IFMT == S_IFDIR {
                let inner = withName(name) { openat(folder, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                guard inner >= 0 else {
                    throw failure(errno)
                }
                do {
                    defer { close(inner) }
                    try removeEverything(in: inner, depth: depth + 1)
                }
                guard withName(name, { unlinkat(folder, $0, AT_REMOVEDIR) }) == 0 || errno == ENOENT else {
                    throw failure(errno)
                }
            } else {
                guard withName(name, { unlinkat(folder, $0, 0) }) == 0 || errno == ENOENT else {
                    throw failure(errno)
                }
            }
        }
    }

    // The later of a time and the newest change of a file, of contents or of status.
    private static func newer(_ time: timespec, _ info: stat) -> timespec {
        [time, info.st_mtimespec, info.st_ctimespec].max { ($0.tv_sec, $0.tv_nsec) < ($1.tv_sec, $1.tv_nsec) }!
    }
}
