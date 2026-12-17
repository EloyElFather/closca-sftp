// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Lists the directories of the server through an SFTP session.
///
/// The session is used only from the thread of the worker that owns it.
public final class RemoteDirectory: DirectorySource {
    private let session: SFTPSession
    // The turn its listings and the attributes it asks take: a copy walks as control, behind what the panes ask.
    private let priority: RequestPriority

    /// Creates a source that asks the server through a session already greeted, with its listings and attributes at this priority.
    public init(session: SFTPSession, priority: RequestPriority = .interactive) {
        self.session = session
        self.priority = priority
    }

    /// Returns the directory the server starts in, which is the home of the user on OpenSSH.
    ///
    /// - Throws: An error of the session.
    public func home() throws -> FilePath {
        try absolute(session.realPath([0x2E]))
    }

    /// Asks the server for the absolute form of what a person typed.
    ///
    /// Spaces and line breaks at either end are taken away. Empty text and `~` are the
    /// directory the server starts in, and `~/x` is `x` inside it; anything else is sent
    /// as it is, so a relative path is taken from there too.
    ///
    /// - Throws: `BrowseFailure.invalidPath` for text with a NUL byte, which is not sent,
    ///   or an error of the session.
    public func resolve(typed text: String) throws -> FilePath {
        var bytes = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard !bytes.contains(0x00) else {
            throw BrowseFailure.invalidPath
        }
        if bytes.starts(with: [0x7E, 0x2F]) {
            bytes.removeFirst(2)
        } else if bytes == [0x7E] {
            bytes = []
        }
        return try absolute(session.realPath(bytes.isEmpty ? [0x2E] : bytes))
    }

    /// Hands over the rows of a directory of the server, in the order and the batches the server sends them.
    ///
    /// - Throws: The error of `onBatch`, or an error of the session.
    public func list(_ path: FilePath, onBatch: ([FileItem]) throws -> Void) throws {
        try session.listDirectory(path.bytes) { entries in
            try onBatch(entries.map { FileItem(name: $0.name, attributes: $0.attributes) })
        }
    }

    /// Asks the server where a link leads; one the server cannot follow is broken.
    ///
    /// - Throws: An error of the session when the conversation breaks; a refusal is not one.
    public func linkTarget(of path: FilePath) throws -> FileItem.LinkTarget {
        let attributes: FileAttributes
        do {
            attributes = try session.attributes(of: path.bytes)
        } catch SFTPError.status {
            return .broken
        }
        return FileMode.kind(of: attributes.permissions) == .directory ? .directory : .notDirectory
    }

    /// Opens a directory of the server (OPENDIR), which follows a link to it.
    ///
    /// - Throws: An error of the session.
    public func openListing(_ path: FilePath) throws -> ListingCursor {
        ListingCursor(path: path, state: .remote(try session.openDirectory(path.bytes, priority: priority)))
    }

    /// Reads the next part with one READDIR; it ignores the limit, since the server chooses how much it sends.
    ///
    /// - Throws: An error of the session.
    public func readListing(_ cursor: ListingCursor, upTo limit: Int) throws -> [FileItem]? {
        guard case .remote(var directory) = cursor.state, !cursor.ended else {
            return nil
        }
        let entries = try session.readDirectory(&directory, priority: priority)
        cursor.state = .remote(directory)
        guard let entries else {
            cursor.ended = true
            return nil
        }
        return entries.map { FileItem(name: $0.name, attributes: $0.attributes) }
    }

    /// Closes the directory on the server; a refusal or a broken conversation changes nothing for whoever closes it.
    public func closeListing(_ cursor: ListingCursor) {
        if case .remote(let directory) = cursor.state {
            try? session.closeDirectory(directory, priority: priority)
        }
        cursor.state = .closed
    }

    /// Asks the server for the attributes of what a path leads to (STAT).
    ///
    /// - Throws: An error of the session.
    public func targetAttributes(of path: FilePath) throws -> FileAttributes {
        try session.attributes(of: path.bytes, priority: priority)
    }

    /// Asks the server for the attributes of a path itself (LSTAT).
    ///
    /// - Throws: An error of the session.
    public func linkAttributes(of path: FilePath) throws -> FileAttributes {
        try session.linkAttributes(of: path.bytes, priority: priority)
    }

    /// Renames a path within its directory, asking first whether the new name is taken.
    ///
    /// RENAME of the standard fails when the new path exists, but OpenSSH only keeps to that for
    /// regular files: a link or a pipe replaces a broken link. So nothing is sent if anything
    /// has the new name; something made in the instant between could still be replaced.
    ///
    /// - Throws: `OperationFailure.alreadyExists` if something has the new name,
    ///   `OperationFailure.refusedLongName` if the server refuses a name longer than 255 bytes
    ///   that nothing has, or an error of the session.
    public func rename(_ path: FilePath, to name: FileName) throws {
        let target = path.parent.appending(name)
        if try exists(target) {
            throw OperationFailure.alreadyExists
        }
        do {
            try session.rename(path.bytes, to: target.bytes)
        } catch {
            throw explained(error, at: target, named: name)
        }
    }

    /// Makes a directory, which the server gives what its umask allows.
    ///
    /// - Throws: `OperationFailure.alreadyExists` if something is at the path,
    ///   `OperationFailure.refusedLongName` if the server refuses a name longer than 255 bytes
    ///   that nothing has, or an error of the session.
    public func makeDirectory(_ path: FilePath) throws {
        do {
            try session.makeDirectory(path.bytes)
        } catch {
            throw explained(error, at: path, named: path.lastComponent)
        }
    }

    /// Makes an empty file (OPEN made only if nothing has the path, and CLOSE), which the server gives what its umask allows.
    ///
    /// - Throws: `OperationFailure.alreadyExists` if something is at the path,
    ///   `OperationFailure.refusedLongName` if the server refuses a name longer than 255 bytes
    ///   that nothing has, or an error of the session.
    public func makeFile(_ path: FilePath) throws {
        do {
            try session.makeFile(path.bytes)
        } catch {
            throw explained(error, at: path, named: path.lastComponent)
        }
    }

    /// Removes anything that is not a directory (REMOVE); a link itself, never what it points to.
    ///
    /// - Throws: An error of the session.
    public func removeFile(_ path: FilePath) throws {
        try session.remove(path.bytes)
    }

    /// Removes many paths with all their REMOVEs in flight at once, so that they cost one round trip and not one each.
    ///
    /// A refusal is the failure of its path; once the conversation breaks, every path without an answer fails with it.
    public func removeFiles(_ paths: [FilePath]) -> [Result<Void, any Error>] {
        let inbox = ReplyInbox()
        for (index, path) in paths.enumerated() {
            session.send({ .remove(id: $0, path: path.bytes) }, priority: .interactive, to: inbox, tag: UInt64(index))
        }
        var results = [Result<Void, any Error>](repeating: .failure(SFTPError.connectionClosed), count: paths.count)
        // Every request is answered, or failed when the conversation ends, so this waits for as many replies as were sent.
        for _ in paths.indices {
            guard let reply = inbox.next(until: .distantFuture) else {
                break
            }
            results[Int(reply.tag)] = reply.result.flatMap { response in
                guard case .status(_, let code, let message, _) = response, code != .ok else {
                    return .success(())
                }
                return .failure(SFTPError.status(code: code, message: message))
            }
        }
        return results
    }

    /// Removes an empty directory (RMDIR).
    ///
    /// - Throws: An error of the session.
    public func removeDirectory(_ path: FilePath) throws {
        try session.removeDirectory(path.bytes)
    }

    /// Sets the twelve permission bits of a path (SETSTAT), which follows a symbolic link.
    ///
    /// - Throws: An error of the session.
    public func setPermissions(_ bits: UInt32, of path: FilePath) throws {
        try session.setPermissions(bits, of: path.bytes)
    }

    /// Asks the server where a symbolic link points (READLINK).
    ///
    /// - Throws: An error of the session.
    public func linkDestination(of path: FilePath) throws -> [UInt8] {
        try session.readLink(path.bytes)
    }

    /// Says the server has no Trash: SFTP has none.
    public func moveToTrash(_ path: FilePath) throws -> TrashOutcome {
        .noTrash
    }

    /// Says nothing of disks: SFTP v3 cannot tell them apart.
    public func device(of path: FilePath) throws -> UInt64? {
        nil
    }

    // Tells whether anything is at a path, broken links too; a refusal other than "no such file" is passed on.
    private func exists(_ path: FilePath) throws -> Bool {
        do {
            _ = try session.linkAttributes(of: path.bytes)
            return true
        } catch SFTPError.status(.noSuchFile, _) {
            return false
        }
    }

    // Explains a refusal to make something at a path by asking whether something is there now.
    //
    // The server answers "Failure" for many things, and even "No such file" for a directory renamed
    // onto a broken link. A broken conversation is passed on without asking anything more.
    private func explained(_ error: any Error, at path: FilePath, named name: FileName?) -> any Error {
        // A broken conversation has closed the session already, so asking fails and the error is passed on.
        guard let taken = try? exists(path) else {
            return error
        }
        if taken {
            return OperationFailure.alreadyExists
        }
        // A refusal that says why (no such file, no access) is not taken for one about the length.
        if let name, name.bytes.count > NewName.usualServerByteLimit, case .refused(let message) = BrowseFailure(error) {
            return OperationFailure.refusedLongName(message: message)
        }
        return error
    }

    // The session has checked already that the path is absolute and has no NUL byte.
    private func absolute(_ bytes: [UInt8]) throws -> FilePath {
        guard let path = FilePath(absolute: bytes) else {
            throw SFTPError.invalidPath(bytes)
        }
        return path
    }
}
