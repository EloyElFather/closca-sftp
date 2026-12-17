// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// What tells one file of this Mac from another: its disk and its inode, which a rename keeps.
public struct LocalIdentity: Hashable, Sendable {
    public let device: UInt64
    public let inode: UInt64

    /// Creates an identity from a disk and an inode.
    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    init(_ info: stat) {
        self.init(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino)
    }
}

/// What a name of a local folder is, without following a symbolic link.
public struct LocalEntry: Equatable, Sendable {
    /// The kinds a copy tells apart.
    public enum Kind: Sendable {
        case file, folder, link, other
    }

    public let kind: Kind
    /// The size in bytes.
    public let size: UInt64
    /// The modification date in seconds since 1970, or `nil` if it does not fit in the 32 bits of SFTP v3.
    public let modified: UInt32?
    /// The permission bits, without the type.
    public let permissions: UInt32
    public let identity: LocalIdentity

    init(_ info: stat) {
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            kind = .file
        case S_IFDIR:
            kind = .folder
        case S_IFLNK:
            kind = .link
        default:
            kind = .other
        }
        size = UInt64(max(0, info.st_size))
        modified = UInt32(exactly: info.st_mtimespec.tv_sec)
        permissions = UInt32(info.st_mode) & 0o7777
        identity = LocalIdentity(info)
    }
}

/// A folder of this Mac, open, that a copy reads from or writes into.
///
/// Everything inside it is reached by its name with the calls relative to the open folder
/// (`openat`, `mkdirat`, `fstatat`), never by a path of text, and without following a link:
/// if the folder is moved meanwhile, the copy still works inside it, and a link someone puts
/// inside it cannot lead the copy anywhere else.
public final class LocalFolder: Sendable {
    /// The path the folder was opened with, only to show.
    public let path: [UInt8]

    /// The open folder.
    let descriptor: Int32

    /// Opens the folder a person chose, following symbolic links on the way: it is the one they chose.
    ///
    /// - Throws: `CopyError.local` with the `errno` of `open`.
    public init(opening path: [UInt8]) throws {
        let descriptor = (path + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { open($0.baseAddress!, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        }
        guard descriptor >= 0 else {
            throw CopyError.local(errno)
        }
        self.path = path
        self.descriptor = descriptor
    }

    /// Takes a folder already open, which it closes when it ends.
    init(descriptor: Int32, path: [UInt8]) {
        self.descriptor = descriptor
        self.path = path
    }

    deinit {
        close(descriptor)
    }

    /// Opens a folder inside this one, making it first if asked; a symbolic link is never followed.
    ///
    /// A folder that is already there is opened as it is: a copy into it merges with it.
    /// A new folder gets what the umask allows.
    ///
    /// - Throws: `CopyError.local` with the `errno` of `mkdirat` or `openat`.
    public func folder(named name: FileName, creating: Bool) throws -> LocalFolder {
        if creating {
            guard Self.withName(name, { mkdirat(descriptor, $0, 0o777) }) == 0 || errno == EEXIST else {
                throw CopyError.local(errno)
            }
        }
        let opened = Self.withName(name) { openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard opened >= 0 else {
            throw CopyError.local(errno)
        }
        return LocalFolder(descriptor: opened, path: path + [0x2F] + name.bytes)
    }

    /// Returns what a name of this folder is, without following a symbolic link, or `nil` if there is nothing with that name.
    ///
    /// - Throws: `CopyError.local` with the `errno` of `fstatat`, unless it is `ENOENT`.
    public func entry(named name: FileName) throws -> LocalEntry? {
        var info = stat()
        guard Self.withName(name, { fstatat(descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            guard errno == ENOENT else {
                throw CopyError.local(errno)
            }
            return nil
        }
        return LocalEntry(info)
    }

    /// Calls a function with a name as a C string.
    static func withName<Result>(_ name: FileName, _ body: (UnsafePointer<CChar>) -> Result) -> Result {
        (name.bytes + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { body($0.baseAddress!) }
        }
    }
}
