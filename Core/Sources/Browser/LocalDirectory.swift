// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Darwin
import Foundation

/// Lists and changes the directories of this Mac with the calls of POSIX, so that names are bytes as they are on the server.
public final class LocalDirectory: DirectorySource, Sendable {
    /// The most rows handed over at once.
    static let batchSize = 1000

    private let homePath: FilePath
    private let trash: @Sendable (URL) throws -> Void

    /// Creates a source whose home is the one given, or that of the user.
    ///
    /// - Parameter trash: What moves a file to the Trash; the tests give their own, so as not to fill the Trash of the person.
    public init(
        homePath: FilePath? = nil,
        trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) {
        self.homePath = homePath ?? Self.userHome()
        self.trash = trash
    }

    /// Returns the home directory.
    public func home() throws -> FilePath {
        homePath
    }

    /// Returns the absolute path for what a person typed, without asking the disk.
    ///
    /// Spaces and line breaks at either end are taken away. Empty text and `~` are the
    /// home directory, and `~/x` is `x` inside it. Repeated and trailing slashes go away;
    /// `.` and `..` stay.
    ///
    /// - Throws: `BrowseFailure.invalidPath` for a relative path or one with a NUL byte.
    public func resolve(typed text: String) throws -> FilePath {
        var bytes = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        if bytes.isEmpty || bytes == [0x7E] {
            return homePath
        }
        if bytes.starts(with: [0x7E, 0x2F]) {
            bytes = homePath.bytes + bytes.dropFirst(1)
        }
        guard let path = FilePath(absolute: bytes) else {
            throw BrowseFailure.invalidPath
        }
        return path
    }

    /// Hands over the rows of a directory in batches of `batchSize` at most, without `.` and `..`.
    ///
    /// The attributes of each row are those of the row itself, not of where a link leads. A
    /// name that is not a safe file name is left out. A row whose attributes cannot be read,
    /// as in a directory that can be read but not entered, comes without them.
    ///
    /// - Throws: The error of `onBatch`, or a `POSIXError` if the directory cannot be read.
    public func list(_ path: FilePath, onBatch: ([FileItem]) throws -> Void) throws {
        guard let directory = Self.withCString(path.bytes, { opendir($0) }) else {
            throw Self.error(errno)
        }
        defer { closedir(directory) }
        let descriptor = dirfd(directory)
        var batch: [FileItem] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 {
                    throw Self.error(errno)
                }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix(length)) }
            guard let name = FileName(bytes) else {
                continue
            }
            batch.append(FileItem(name: name, attributes: Self.attributes(of: name, in: descriptor)))
            if batch.count == Self.batchSize {
                try onBatch(batch)
                batch.removeAll(keepingCapacity: true)
            }
        }
        if !batch.isEmpty {
            try onBatch(batch)
        }
    }

    /// Follows a link on the disk; one that leads nowhere, or that cannot be followed, is broken.
    public func linkTarget(of path: FilePath) throws -> FileItem.LinkTarget {
        var info = stat()
        guard Self.withCString(path.bytes, { stat($0, &info) }) == 0 else {
            return .broken
        }
        return info.st_mode & S_IFMT == S_IFDIR ? .directory : .notDirectory
    }

    /// Opens a directory with `opendir`, which follows a link to it.
    ///
    /// - Throws: A `POSIXError` if it cannot be opened.
    public func openListing(_ path: FilePath) throws -> ListingCursor {
        guard let directory = Self.withCString(path.bytes, { opendir($0) }) else {
            throw Self.error(errno)
        }
        return ListingCursor(path: path, state: .local(directory))
    }

    /// Reads up to `limit` rows, each with the attributes of the row itself, read inside the open directory.
    ///
    /// - Throws: A `POSIXError` if the directory cannot be read.
    public func readListing(_ cursor: ListingCursor, upTo limit: Int) throws -> [FileItem]? {
        guard case .local(let directory) = cursor.state else {
            return nil
        }
        let descriptor = dirfd(directory)
        var part: [FileItem] = []
        while part.count < limit {
            // readdir gives nil both at the end and on a failure, and only errno tells them apart.
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 {
                    throw Self.error(errno)
                }
                cursor.ended = true
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix(length)) }
            guard let name = FileName(bytes) else {
                continue
            }
            part.append(FileItem(name: name, attributes: Self.attributes(of: name, in: descriptor)))
        }
        return part.isEmpty && cursor.ended ? nil : part
    }

    /// Closes the directory.
    public func closeListing(_ cursor: ListingCursor) {
        if case .local(let directory) = cursor.state {
            closedir(directory)
        }
        cursor.state = .closed
    }

    /// The queue that tells of the changes of every directory watched; telling only hands the change over.
    private static let watchQueue = DispatchQueue(label: "folder watch")

    /// Tells when rows are added to, renamed in or taken from a directory, or when it is itself moved or removed.
    ///
    /// The directory is opened only to be told of its changes (`O_EVTONLY`), which does not keep its disk
    /// from being ejected. It is the directory as it is when watched: one put in its place later is another.
    ///
    /// - Returns: `nil` if the path is not a directory that can be opened.
    public func watch(_ path: FilePath, onChange: @escaping @Sendable () -> Void) -> FolderWatch? {
        let descriptor = Self.withCString(path.bytes) { open($0, O_EVTONLY | O_DIRECTORY | O_CLOEXEC) }
        guard descriptor >= 0 else {
            return nil
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: Self.watchQueue
        )
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return FolderWatch { source.cancel() }
    }

    /// Returns the attributes of what a path leads to, following links (`stat`).
    ///
    /// - Throws: A `POSIXError` if there is nothing at the end of the path or it cannot be read.
    public func targetAttributes(of path: FilePath) throws -> FileAttributes {
        var info = stat()
        guard Self.withCString(path.bytes, { stat($0, &info) }) == 0 else {
            throw Self.error(errno)
        }
        return Self.attributes(from: info)
    }

    /// Returns the attributes of a path itself, without following a symbolic link.
    ///
    /// - Throws: A `POSIXError` if there is nothing at the path or it cannot be read.
    public func linkAttributes(of path: FilePath) throws -> FileAttributes {
        Self.attributes(from: try Self.linkStat(path))
    }

    /// Renames a path within its directory with `renameatx_np` and `RENAME_EXCL`, which the system does without replacing anything.
    ///
    /// On APFS a new name that differs only in capitals or in how its accents are written is
    /// the same file, and is renamed. A disk that does not take `RENAME_EXCL` is checked first
    /// and then renamed: something made in that instant could be replaced.
    ///
    /// - Throws: `OperationFailure.alreadyExists` if something has the new name, or a `POSIXError`.
    public func rename(_ path: FilePath, to name: FileName) throws {
        let target = path.parent.appending(name)
        let result = Self.withCString(path.bytes) { old in
            Self.withCString(target.bytes) { new in
                renameatx_np(AT_FDCWD, old, AT_FDCWD, new, UInt32(RENAME_EXCL))
            }
        }
        guard result != 0 else {
            return
        }
        switch errno {
        case EEXIST:
            throw OperationFailure.alreadyExists
        case ENOTSUP:
            guard (try? Self.linkStat(target)) == nil else {
                throw OperationFailure.alreadyExists
            }
            try Self.check(Self.withCString(path.bytes) { old in
                Self.withCString(target.bytes) { new in Darwin.rename(old, new) }
            })
        default:
            throw Self.error(errno)
        }
    }

    /// Makes a directory with `mkdir`, whose permissions the umask of the person decides.
    ///
    /// - Throws: `OperationFailure.alreadyExists` if something is at the path, or a `POSIXError`.
    public func makeDirectory(_ path: FilePath) throws {
        guard Self.withCString(path.bytes, { mkdir($0, 0o777) }) == 0 else {
            throw errno == EEXIST ? OperationFailure.alreadyExists : Self.error(errno)
        }
    }

    /// Makes an empty file with `open`, made only if nothing has the path (`O_EXCL`, which never follows
    /// a link), and whose permissions the umask of the person decides.
    ///
    /// - Throws: `OperationFailure.alreadyExists` if something is at the path, or a `POSIXError`.
    public func makeFile(_ path: FilePath) throws {
        let descriptor = Self.withCString(path.bytes) { open($0, O_WRONLY | O_CREAT | O_EXCL, 0o666) }
        guard descriptor >= 0 else {
            throw errno == EEXIST ? OperationFailure.alreadyExists : Self.error(errno)
        }
        close(descriptor)
    }

    /// Removes anything that is not a directory with `unlink`, which never follows a symbolic link.
    ///
    /// - Throws: A `POSIXError`.
    public func removeFile(_ path: FilePath) throws {
        try Self.check(Self.withCString(path.bytes) { unlink($0) })
    }

    /// Removes an empty directory with `rmdir`.
    ///
    /// - Throws: A `POSIXError`, with `ENOTEMPTY` for a directory that is not empty.
    public func removeDirectory(_ path: FilePath) throws {
        try Self.check(Self.withCString(path.bytes) { rmdir($0) })
    }

    /// Sets the twelve permission bits of a path itself: on macOS a symbolic link is never followed.
    ///
    /// - Throws: A `POSIXError`.
    public func setPermissions(_ bits: UInt32, of path: FilePath) throws {
        try Self.check(Self.withCString(path.bytes) {
            fchmodat(AT_FDCWD, $0, mode_t(bits & 0o7777), AT_SYMLINK_NOFOLLOW)
        })
    }

    /// Returns where a symbolic link points, as `readlink` gives it.
    ///
    /// - Throws: A `POSIXError`, with `EINVAL` for a path that is not a link.
    public func linkDestination(of path: FilePath) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let length = Self.withCString(path.bytes) { name in
            buffer.withUnsafeMutableBufferPointer { readlink(name, $0.baseAddress!, $0.count) }
        }
        guard length >= 0 else {
            throw Self.error(errno)
        }
        return Array(buffer.prefix(length))
    }

    /// Moves a path to the Trash, with the URL made from its bytes so that nothing is converted on the way.
    ///
    /// - Throws: `POSIXError(.ENOENT)` if nothing is there, or the error of moving it, unless the disk has no Trash.
    public func moveToTrash(_ path: FilePath) throws -> TrashOutcome {
        let url = Self.withCString(path.bytes) { URL(fileURLWithFileSystemRepresentation: $0, isDirectory: false, relativeTo: nil) }
        do {
            try trash(url)
        } catch let error as CocoaError where error.code == .featureUnsupported {
            return .noTrash
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Said as the other calls of this Mac say it, so that it reads "not found".
            throw POSIXError(.ENOENT)
        }
        return .trashed
    }

    /// Returns the disk a path is on, following a symbolic link.
    ///
    /// - Throws: A `POSIXError` if there is nothing at the path or it cannot be read.
    public func device(of path: FilePath) throws -> UInt64? {
        // Following a link: the directory a pane reached through one is on the disk the link leads to.
        // A directory a deletion enters is never a link, so for it this is the same as not following.
        var info = stat()
        guard Self.withCString(path.bytes, { stat($0, &info) }) == 0 else {
            throw Self.error(errno)
        }
        return UInt64(UInt32(bitPattern: info.st_dev))
    }

    // Reads the attributes of a path itself, without following a symbolic link.
    private static func linkStat(_ path: FilePath) throws -> stat {
        var info = stat()
        guard withCString(path.bytes, { lstat($0, &info) }) == 0 else {
            throw error(errno)
        }
        return info
    }

    // Turns the result of a call that returns -1 on failure into an error.
    private static func check(_ result: Int32) throws {
        guard result == 0 else {
            throw error(errno)
        }
    }

    // Reads the attributes of a name relative to the directory already open, so that they are of that directory even if it is moved meanwhile.
    private static func attributes(of name: FileName, in directory: Int32) -> FileAttributes {
        var info = stat()
        guard withCString(name.bytes, { fstatat(directory, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            return FileAttributes()
        }
        return attributes(from: info)
    }

    private static func attributes(from info: stat) -> FileAttributes {
        // A date that does not fit is left out rather than shown wrong.
        var times: FileAttributes.Times?
        if let accessed = UInt32(exactly: info.st_atimespec.tv_sec), let modified = UInt32(exactly: info.st_mtimespec.tv_sec) {
            times = FileAttributes.Times(accessed: accessed, modified: modified)
        }
        return FileAttributes(
            size: UInt64(exactly: info.st_size),
            owner: FileAttributes.Owner(userID: info.st_uid, groupID: info.st_gid),
            permissions: UInt32(info.st_mode),
            times: times
        )
    }

    private static func withCString<Result>(_ bytes: [UInt8], _ body: (UnsafePointer<CChar>) -> Result) -> Result {
        (bytes + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { body($0.baseAddress!) }
        }
    }

    private static func error(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private static func userHome() -> FilePath {
        FilePath(absolute: Array(FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false).utf8)) ?? .root
    }
}
