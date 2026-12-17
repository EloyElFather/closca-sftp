// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Darwin

/// What a name already is at the destination of a copy.
public struct DestinationEntry: Equatable, Sendable {
    public let kind: FileItem.Kind
    public let size: UInt64?
    /// The time of the last change, in seconds since 1970 UTC.
    public let modified: UInt32?
    /// On the server: who owns it. On this Mac it is not needed.
    public let owner: FileAttributes.Owner?
    /// On this Mac: its disk and inode, for replacing exactly the file that was seen.
    public let identity: LocalIdentity?

    init(kind: FileItem.Kind, size: UInt64?, modified: UInt32?, owner: FileAttributes.Owner?, identity: LocalIdentity?) {
        self.kind = kind
        self.size = size
        self.modified = modified
        self.owner = owner
        self.identity = identity
    }

    init(_ attributes: FileAttributes) {
        self.init(
            kind: FileMode.kind(of: attributes.permissions),
            size: attributes.size,
            modified: attributes.times?.modified,
            owner: attributes.owner,
            identity: nil
        )
    }

    init(_ entry: LocalEntry) {
        let kind: FileItem.Kind = switch entry.kind {
        case .file: .file
        case .folder: .directory
        case .link: .link
        case .other: .other
        }
        self.init(kind: kind, size: entry.size, modified: entry.modified, owner: nil, identity: entry.identity)
    }
}

/// Tells what is already where a copy writes, without asking the server name by name.
///
/// On the server each destination folder is listed once, a part at a time, and its names are
/// kept; what they hold is bounded, counting a fixed cost for each name besides its bytes. To
/// make room it forgets the folders it listed first; a folder whose names do not fit even
/// alone, or whose listing has a name it cannot use, is answered name by name with LSTAT. On
/// this Mac it looks inside the open folder with `fstatat`, never through a link. It is used on
/// one thread.
public final class DestinationIndex {
    /// The most bytes the names kept may take, each counted with `perNameCost`.
    public static let bytesLimit = 16 * 1_024 * 1_024

    /// What keeping a name costs besides its bytes: the entry, its row and the dictionary.
    public static let perNameCost = 128

    private enum Side {
        case remote(SFTPSession, root: FilePath)
        case local(LocalFolder)
    }

    // What is known of a folder of the server.
    private enum Known {
        case listed([FileName: DestinationEntry], bytes: Int)
        /// Answered name by name.
        case asked
    }

    private let side: Side
    private let limit: Int
    private var folders: [RelativePath: Known] = [:]
    // The folders listed, the first listed first, to forget them in that order.
    private var listed: [RelativePath] = []
    private var kept = 0
    private var open: (relative: RelativePath, folder: LocalFolder)?

    /// Creates an index of a folder of the server.
    public convenience init(remote session: SFTPSession, at folder: FilePath) {
        self.init(remote: session, at: folder, bytesLimit: Self.bytesLimit)
    }

    // Takes the limit, so that a test can make a small one.
    init(remote session: SFTPSession, at folder: FilePath, bytesLimit: Int) {
        side = .remote(session, root: folder)
        limit = bytesLimit
    }

    /// Creates an index of a folder of this Mac, already open.
    public init(local root: LocalFolder) {
        side = .local(root)
        limit = Self.bytesLimit
    }

    /// Returns what a name is in a folder of the destination, or `nil` if nothing has it.
    ///
    /// - Throws: An error of the session or a `CopyError` of this Mac; a folder that is not there is not one: nothing is in it.
    public func entry(_ name: FileName, in folder: RelativePath) throws -> DestinationEntry? {
        switch side {
        case .remote(let session, let root):
            let path = folder.components.reduce(root) { $0.appending($1) }
            if folders[folder] == nil {
                try list(folder, at: path, with: session)
            }
            switch folders[folder] {
            case .listed(let entries, _):
                return entries[name]
            case .asked, nil:
                do {
                    return DestinationEntry(try session.linkAttributes(of: path.appending(name).bytes))
                } catch SFTPError.status(.noSuchFile, _) {
                    return nil
                }
            }
        case .local(let root):
            guard let opened = try openLocal(folder, from: root) else {
                return nil
            }
            return try opened.entry(named: name).map(DestinationEntry.init)
        }
    }

    /// Takes a folder of the server just made as empty, so that it is not listed.
    func markEmpty(_ folder: RelativePath) {
        folders[folder] = .listed([:], bytes: 0)
    }

    // Lists a folder of the server and keeps its names, or settles for asking name by name.
    private func list(_ folder: RelativePath, at path: FilePath, with session: SFTPSession) throws {
        var cursor: DirectoryCursor
        do {
            cursor = try session.openDirectory(path.bytes, priority: .control)
        } catch SFTPError.status(.noSuchFile, _) {
            // Nothing is in a folder that is not there.
            folders[folder] = .listed([:], bytes: 0)
            return
        } catch SFTPError.status {
            folders[folder] = .asked
            return
        }
        var entries: [FileName: DestinationEntry] = [:]
        var bytes = 0
        var fits = true
        do {
            while fits, let part = try session.readDirectory(&cursor, priority: .control) {
                for entry in part {
                    let cost = Self.perNameCost + entry.name.bytes.count
                    while kept + bytes + cost > limit, let oldest = listed.first {
                        forget(oldest)
                    }
                    guard kept + bytes + cost <= limit else {
                        fits = false
                        break
                    }
                    entries[entry.name] = DestinationEntry(entry.attributes)
                    bytes += cost
                }
            }
        } catch SFTPError.status, SFTPError.invalidFileName {
            // A refusal halfway, or a name that is not safe: this folder is asked about name by name.
            fits = false
        }
        try? session.closeDirectory(cursor, priority: .control)
        guard fits else {
            folders[folder] = .asked
            return
        }
        folders[folder] = .listed(entries, bytes: bytes)
        listed.append(folder)
        kept += bytes
    }

    private func forget(_ folder: RelativePath) {
        if case .listed(_, let bytes) = folders[folder] {
            kept -= bytes
        }
        folders[folder] = nil
        listed.removeAll { $0 == folder }
    }

    // Opens a folder of this Mac name by name from the root, never through a link; `nil` if it is not there.
    private func openLocal(_ folder: RelativePath, from root: LocalFolder) throws -> LocalFolder? {
        if let open, open.relative == folder {
            return open.folder
        }
        var current = root
        for name in folder.components {
            do {
                current = try current.folder(named: name, creating: false)
            } catch CopyError.local(ENOENT) {
                return nil
            }
        }
        open = (folder, current)
        return current
    }
}
