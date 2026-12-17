// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// What became of a file sent to the Trash.
public enum TrashOutcome: Equatable, Sendable {
    case trashed
    /// The disk has no Trash, as on the server and on some network disks; nothing was moved.
    case noTrash
}

/// What a pane can change in its directories: each call is one request to the server or one call to this Mac.
///
/// Every call can block, so it is used only from the thread of its worker.
public protocol FileOperations: AnyObject {
    /// Returns the attributes of a path itself, without following a symbolic link.
    ///
    /// - Throws: An error that `OperationFailure` can explain.
    func linkAttributes(of path: FilePath) throws -> FileAttributes

    /// Gives a path a new name in the same directory, and never replaces anything.
    ///
    /// - Throws: `OperationFailure.alreadyExists` if something has the new name, or an error that `OperationFailure` can explain.
    func rename(_ path: FilePath, to name: FileName) throws

    /// Makes a directory with the permissions the system gives by default.
    ///
    /// - Throws: `OperationFailure.alreadyExists` if something is at the path, or an error that `OperationFailure` can explain.
    func makeDirectory(_ path: FilePath) throws

    /// Makes an empty file with the permissions the system gives by default, never over anything that is there.
    ///
    /// - Throws: `OperationFailure.alreadyExists` if something is at the path, a broken link included,
    ///   or an error that `OperationFailure` can explain.
    func makeFile(_ path: FilePath) throws

    /// Removes anything that is not a directory; a symbolic link itself, never what it points to.
    ///
    /// - Throws: An error that `OperationFailure` can explain.
    func removeFile(_ path: FilePath) throws

    /// Removes many paths that are not directories, and returns how each went, in the order given.
    ///
    /// Each failure is an error that `OperationFailure` can explain.
    func removeFiles(_ paths: [FilePath]) -> [Result<Void, any Error>]

    /// Removes an empty directory.
    ///
    /// - Throws: An error that `OperationFailure` can explain.
    func removeDirectory(_ path: FilePath) throws

    /// Sets the twelve permission bits of a path. On the server this follows a symbolic link: ask `linkAttributes(of:)` first.
    ///
    /// - Throws: An error that `OperationFailure` can explain.
    func setPermissions(_ bits: UInt32, of path: FilePath) throws

    /// Returns where a symbolic link points, as bytes that are only shown and never joined to a path.
    ///
    /// - Throws: An error that `OperationFailure` can explain.
    func linkDestination(of path: FilePath) throws -> [UInt8]

    /// Moves a path to the Trash, or says the disk has none.
    ///
    /// - Throws: An error that `OperationFailure` can explain.
    func moveToTrash(_ path: FilePath) throws -> TrashOutcome

    /// Returns the disk a path is on, or `nil` where it cannot be known, as on the server.
    ///
    /// - Throws: An error that `OperationFailure` can explain.
    func device(of path: FilePath) throws -> UInt64?
}

extension FileOperations {
    /// Removes the paths one by one, which costs nothing more on this Mac.
    public func removeFiles(_ paths: [FilePath]) -> [Result<Void, any Error>] {
        paths.map { path in Result { try removeFile(path) } }
    }
}
