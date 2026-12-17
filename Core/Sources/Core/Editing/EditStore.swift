// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// Why the folder of the copies cannot be used.
public enum EditStoreError: Error, Equatable, Sendable {
    /// `Editing.noindex` is a symbolic link.
    case isLink
    /// `Editing.noindex` is there and is not a folder.
    case notFolder
    /// `Editing.noindex` has other permissions than 700.
    case notPrivate
    /// `Editing.noindex` belongs to another user.
    case notOwned
    /// The folder or a copy could not be made or opened, with this `errno`.
    case cannotCreate(Int32)
}

/// What a sweep of the loose copies did.
public struct SweepReport: Equatable, Sendable {
    /// Copies removed.
    public var removed: Int
    /// Copies looked at and left: kept by a rule, held by someone, or not read.
    public var kept: Int
    /// The folder had more entries than a sweep looks at; those past the limit were not looked at.
    public var overLimit: Bool

    /// Creates a report.
    public init(removed: Int = 0, kept: Int = 0, overLimit: Bool = false) {
        self.removed = removed
        self.kept = kept
        self.overLimit = overLimit
    }
}

/// What discarding the loose copies of an account did.
public struct DiscardReport: Equatable, Sendable {
    /// Copies removed.
    public var removed: Int
    /// Copies of the account another store holds, left as they are.
    public var held: Int
    /// Copies of the account that could not be removed whole; what is left of each keeps its record.
    public var failed: Int
    /// The folder had more entries than are looked at; those past the limit were not looked at.
    public var overLimit: Bool
    /// Copies removed whose record said an upload began: the temporary file of each may be left on the server.
    public var uploading: Int

    /// Creates a report.
    public init(removed: Int = 0, held: Int = 0, failed: Int = 0, overLimit: Bool = false, uploading: Int = 0) {
        self.removed = removed
        self.held = held
        self.failed = failed
        self.overLimit = overLimit
        self.uploading = uploading
    }
}

/// What the copies hold, for the list of servers.
public struct Summary: Equatable, Sendable {
    /// An account and the jump on the way to it: the copies of one are not those of the other.
    public struct Server: Hashable, Sendable {
        public let account: ServerAccount
        public let jump: ServerAccount?

        /// Creates the server of an account, through a jump or none.
        public init(account: ServerAccount, jump: ServerAccount? = nil) {
            self.account = account
            self.jump = jump
        }

        init(_ identity: ServerIdentity) {
            self.init(account: identity.account, jump: identity.jump)
        }
    }

    /// Copies that differ from their base, by the account and the jump they belong to.
    public var unsent: [Server: Int]
    /// Copies whose record cannot be read.
    public var unreadable: Int
    /// The folder had more entries than are looked at.
    public var overLimit: Bool

    /// Creates a summary.
    public init(unsent: [Server: Int] = [:], unreadable: Int = 0, overLimit: Bool = false) {
        self.unsent = unsent
        self.unreadable = unreadable
        self.overLimit = overLimit
    }
}

/// The folder of the copies of the app.
///
/// `Editing.noindex` (Spotlight skips a name with that ending) is made in 700, kept out of backups, and used only if it
/// is a folder of this user in 700. Each copy is a folder named with 32 random hex digits, with a lock (`flock` on its
/// file `lock`) that one store holds at a time; another store of this process or of another one does not touch it.
public final class EditStore: Sendable {
    /// The name of the folder of the copies.
    public static let folderName = "Editing.noindex"

    /// How long a copy equal to its base is left untouched before a sweep removes it.
    public static let idleBeforeRemoval: TimeInterval = 24 * 3_600

    /// The most entries of the folder a sweep or a summary looks at.
    public static let mostEntries = 1_000

    /// How many names a new copy tries, should one be taken.
    static let tries = 4

    /// The path of `Editing.noindex`.
    public let path: [UInt8]

    /// The open `Editing.noindex`.
    let descriptor: Int32

    /// Opens or makes `parent/Editing.noindex` in 700 and keeps it out of backups.
    ///
    /// - Throws: `EditStoreError`.
    public convenience init(parent: [UInt8]) throws {
        try self.init(parent: parent, owner: geteuid())
    }

    /// Opens or makes `parent/Editing.noindex`, which must belong to `owner`.
    ///
    /// - Throws: `EditStoreError`.
    init(parent: [UInt8], owner: uid_t) throws {
        guard !parent.isEmpty, !parent.contains(0) else {
            throw EditStoreError.cannotCreate(EINVAL)
        }
        // The folder of the app, chosen by it: links on the way are followed.
        let above = EditCopy.withName(parent) { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard above >= 0 else {
            throw EditStoreError.cannotCreate(errno)
        }
        defer { close(above) }
        let name = Array(Self.folderName.utf8)
        let made = EditCopy.withName(name) { mkdirat(above, $0, 0o700) } == 0
        guard made || errno == EEXIST else {
            throw EditStoreError.cannotCreate(errno)
        }
        var info = stat()
        guard EditCopy.withName(name, { fstatat(above, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw EditStoreError.cannotCreate(errno)
        }
        guard info.st_mode & S_IFMT != S_IFLNK else {
            throw EditStoreError.isLink
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw EditStoreError.notFolder
        }
        let opened = EditCopy.withName(name) { openat(above, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard opened >= 0 else {
            switch errno {
            case ELOOP:
                throw EditStoreError.isLink
            case ENOTDIR:
                throw EditStoreError.notFolder
            default:
                throw EditStoreError.cannotCreate(errno)
            }
        }
        // What counts is the folder opened, whatever the name leads to by now.
        do {
            guard fstat(opened, &info) == 0 else {
                throw EditStoreError.cannotCreate(errno)
            }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                throw EditStoreError.notFolder
            }
            guard info.st_uid == owner else {
                throw EditStoreError.notOwned
            }
            // A folder made now gets 700 whatever the umask took away.
            if made, fchmod(opened, 0o700) == 0 {
                info.st_mode = (info.st_mode & ~0o777) | 0o700
            }
            guard info.st_mode & 0o777 == 0o700 else {
                throw EditStoreError.notPrivate
            }
            let folderPath = parent.last == 0x2F ? parent + name : parent + [0x2F] + name
            try Self.keepOutOfBackups(folderPath)
            path = folderPath
        } catch {
            close(opened)
            throw error
        }
        descriptor = opened
    }

    deinit {
        close(descriptor)
    }

    /// Makes the folder of a new copy, with its lock taken and its record written.
    ///
    /// Nothing is left behind if it cannot: a record that reading would refuse is never written.
    ///
    /// - Throws: `EditRecordError` for such a record, `EditStoreError.cannotCreate`, or `POSIXError`.
    public func create(_ record: EditRecord) throws -> EditCopy {
        for _ in 0..<Self.tries {
            let id = Self.newID()
            let name = Array(id.utf8)
            guard EditCopy.withName(name, { mkdirat(descriptor, $0, 0o700) }) == 0 else {
                guard errno == EEXIST else {
                    throw EditStoreError.cannotCreate(errno)
                }
                continue
            }
            guard let copy = try make(id, record) else {
                continue
            }
            return copy
        }
        throw EditStoreError.cannotCreate(EEXIST)
    }

    /// The copies nobody holds the lock of, for `server` (`sameAccount`); each comes with its lock taken.
    ///
    /// Copies left halfway through a download and those whose record cannot be read are left to the sweep.
    public func takeLoose(of server: ServerIdentity) -> [EditCopy] {
        var copies: [EditCopy] = []
        for id in candidates().ids {
            guard case .copy(let copy) = look(at: id) else {
                continue
            }
            if copy.record.server.sameAccount(as: server), copy.record.state != .downloading {
                copies.append(copy)
            } else {
                copy.release()
            }
        }
        return copies
    }

    /// Removes loose copies left halfway through a download, and those equal to their base untouched for `idleBeforeRemoval`.
    ///
    /// Each is looked at with its lock taken, and one another store holds is left alone. A copy whose record says an
    /// upload began is never removed: only the next connection can tell what the server holds. Entries past
    /// `mostEntries` are not looked at.
    public func sweep(now: Date) -> SweepReport {
        let (ids, overLimit) = candidates()
        var report = SweepReport(overLimit: overLimit)
        for id in ids {
            switch look(at: id) {
            case nil:
                continue
            case .held, .unreadable:
                report.kept += 1
            case .copy(let copy):
                if Self.isRemovable(copy, now: now), (try? copy.remove()) != nil {
                    report.removed += 1
                } else {
                    copy.release()
                    report.kept += 1
                }
            }
        }
        return report
    }

    /// Removes the loose copies of an account through a jump, or none, whatever their key or state: the person discards them.
    ///
    /// Each is looked at with its lock taken, never following a link; one another store holds is left alone and
    /// counted, and those whose record cannot be read, of other accounts or of other jumps are not touched. Entries
    /// past `mostEntries` are not looked at.
    public func discardLoose(of server: Summary.Server) -> DiscardReport {
        let (ids, overLimit) = candidates()
        var report = DiscardReport(overLimit: overLimit)
        for id in ids {
            switch look(at: id) {
            case nil, .unreadable:
                continue
            case .held:
                // Read without its lock, as the list of servers reads it: only the person's account and jump are counted.
                if let record = record(of: id), Summary.Server(record.server) == server {
                    report.held += 1
                }
            case .copy(let copy):
                guard Summary.Server(copy.record.server) == server else {
                    copy.release()
                    continue
                }
                let uploading = copy.record.state.isUploading
                if (try? copy.remove()) != nil {
                    report.removed += 1
                    report.uploading += uploading ? 1 : 0
                } else {
                    report.failed += 1
                }
            }
        }
        return report
    }

    /// What loose copies hold, read without taking any lock: for the list of servers.
    ///
    /// A copy counts as unsent, by its account and jump, if it differs from its base or its record says an upload began,
    /// even if its file is its base. Copies a window holds are counted as well. Copies left halfway through a download are not counted.
    public func summary() -> Summary {
        let (ids, overLimit) = candidates()
        var summary = Summary(overLimit: overLimit)
        for id in ids {
            let folder = EditCopy.withName(Array(id.utf8)) { openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard folder >= 0 else {
                if ![ENOENT, ENOTDIR, ELOOP].contains(errno) {
                    summary.unreadable += 1
                }
                continue
            }
            defer { close(folder) }
            guard let record = Self.readRecord(in: folder) else {
                summary.unreadable += 1
                continue
            }
            guard record.state != .downloading else {
                continue
            }
            if record.state.isUploading || !Self.fileMatchesBase(record, in: folder) {
                summary.unsent[Summary.Server(record.server), default: 0] += 1
            }
        }
        return summary
    }

    // MARK: - Copies

    // What looking at an entry of the folder found.
    private enum Looked {
        case held
        case unreadable
        case copy(EditCopy)
    }

    // The names of the folder that may be copies, up to `mostEntries` entries, and whether there were more.
    private func candidates() -> (ids: [String], overLimit: Bool) {
        guard let names = try? EditCopy.names(in: descriptor, upTo: Self.mostEntries + 1) else {
            return ([], false)
        }
        let ids = names.prefix(Self.mostEntries).filter(Self.isID).map { String(decoding: $0, as: UTF8.self) }
        return (ids, names.count > Self.mostEntries)
    }

    // Reads the record of a copy without taking its lock, never following a link; `nil` if it cannot be read.
    private func record(of id: String) -> EditRecord? {
        let folder = EditCopy.withName(Array(id.utf8)) { openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard folder >= 0 else {
            return nil
        }
        defer { close(folder) }
        return Self.readRecord(in: folder)
    }

    // Opens a copy and takes its lock; `nil` for something that is not a copy: not a folder, or a link.
    private func look(at id: String) -> Looked? {
        let folder = EditCopy.withName(Array(id.utf8)) { openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard folder >= 0 else {
            return [ENOENT, ENOTDIR, ELOOP].contains(errno) ? nil : .unreadable
        }
        // A copy without its lock is being made or removed: it is not touched.
        let lock = EditCopy.withName(EditCopy.lockName) { openat(folder, $0, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        var info = stat()
        guard lock >= 0, fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            if lock >= 0 {
                close(lock)
            }
            close(folder)
            return .unreadable
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            let held = errno == EWOULDBLOCK
            close(lock)
            close(folder)
            return held ? .held : .unreadable
        }
        let files = EditCopy.withName(EditCopy.filesName) { openat(folder, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard let record = Self.readRecord(in: folder), files >= 0 else {
            if files >= 0 {
                close(files)
            }
            close(lock)
            close(folder)
            return .unreadable
        }
        return .copy(EditCopy(store: self, id: id, folder: folder, lock: lock, files: files, record: record))
    }

    // Makes the inside of a new folder of a copy and takes its lock; `nil` if another took the lock first.
    private func make(_ id: String, _ record: EditRecord) throws -> EditCopy? {
        let name = Array(id.utf8)
        let folder = EditCopy.withName(name) { openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard folder >= 0 else {
            throw EditStoreError.cannotCreate(errno)
        }
        var lock: Int32 = -1
        var files: Int32 = -1
        do {
            guard fchmod(folder, 0o700) == 0 else {
                throw EditStoreError.cannotCreate(errno)
            }
            lock = EditCopy.withName(EditCopy.lockName) {
                openat(folder, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            }
            guard lock >= 0, fchmod(lock, 0o600) == 0 else {
                throw EditStoreError.cannotCreate(errno)
            }
            // A sweep that opened the lock between its making and here holds it: another name is tried.
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                Self.abandon(name, folder: folder, lock: lock, files: files, in: descriptor)
                return nil
            }
            guard EditCopy.withName(EditCopy.filesName, { mkdirat(folder, $0, 0o700) }) == 0 else {
                throw EditStoreError.cannotCreate(errno)
            }
            files = EditCopy.withName(EditCopy.filesName) { openat(folder, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard files >= 0, fchmod(files, 0o700) == 0 else {
                throw EditStoreError.cannotCreate(errno)
            }
        } catch {
            Self.abandon(name, folder: folder, lock: lock, files: files, in: descriptor)
            throw error
        }
        let copy = EditCopy(store: self, id: id, folder: folder, lock: lock, files: files, record: record)
        do {
            try copy.save(record)
        } catch {
            try? copy.remove()
            throw error
        }
        return copy
    }

    // Removes a folder of a copy that could not be made whole, and closes what was open of it.
    private static func abandon(_ name: [UInt8], folder: Int32, lock: Int32, files: Int32, in store: Int32) {
        try? EditCopy.removeEverything(in: folder, depth: 0)
        _ = EditCopy.withName(name) { unlinkat(store, $0, AT_REMOVEDIR) }
        for descriptor in [files, lock, folder] where descriptor >= 0 {
            close(descriptor)
        }
    }

    // MARK: - Rules

    // Tells whether a loose copy, with its lock taken, may go: halfway through a download, or equal to its base and
    // untouched long enough.
    private static func isRemovable(_ copy: EditCopy, now: Date) -> Bool {
        if copy.record.state == .downloading {
            return true
        }
        // Whether the server holds the upload or half of it, only the next connection tells.
        if copy.record.state.isUploading {
            return false
        }
        guard let touched = try? copy.lastTouched(), now.timeIntervalSince(touched) >= idleBeforeRemoval else {
            return false
        }
        return (try? copy.fileMatchesBase()) == true
    }

    // Tells whether `file/<name>` of an open copy is its base; a copy that cannot be read is not.
    private static func fileMatchesBase(_ record: EditRecord, in folder: Int32) -> Bool {
        let files = EditCopy.withName(EditCopy.filesName) { openat(folder, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard files >= 0 else {
            return false
        }
        defer { close(files) }
        return (try? EditCopy.matches(record.name.bytes, in: files, baseIn: folder)) == true
    }

    // Reads the record of an open copy, within its limit; `nil` if it is not a regular file or cannot be read.
    private static func readRecord(in folder: Int32) -> EditRecord? {
        guard case .file(let descriptor, _) = try? EditCopy.openRegular(EditCopy.recordName, in: folder) else {
            return nil
        }
        defer { close(descriptor) }
        // One byte more than the limit, so that a larger file is refused and not cut.
        var bytes = [UInt8](repeating: 0, count: EditRecord.maxBytes + 1)
        var filled = 0
        while filled < bytes.count {
            let got = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress! + filled, $0.count - filled) }
            if got < 0 {
                guard errno == EINTR else {
                    return nil
                }
                continue
            }
            if got == 0 {
                break
            }
            filled += got
        }
        return try? EditRecord(decoding: Array(bytes.prefix(filled)))
    }

    // Tells whether a name is one a copy is given: 32 lowercase hex digits.
    private static func isID(_ name: [UInt8]) -> Bool {
        name.count == 32 && name.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    // Returns 16 random bytes as 32 lowercase hex digits.
    private static func newID() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    // Marks a folder to stay out of backups.
    private static func keepOutOfBackups(_ path: [UInt8]) throws {
        var url = EditCopy.withName(path) { URL(fileURLWithFileSystemRepresentation: $0, isDirectory: true, relativeTo: nil) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try url.setResourceValues(values)
        } catch {
            throw EditStoreError.cannotCreate(EIO)
        }
    }
}

extension EditRecord.State {
    /// Tells whether an upload began and was not known to end.
    var isUploading: Bool {
        if case .uploading = self {
            return true
        }
        return false
    }
}
