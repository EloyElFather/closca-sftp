// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// Where the rows of a pane come from, and what can be changed there: the directories of this Mac or of the server.
///
/// Every call can block, so it is used only from the thread of its worker.
public protocol DirectorySource: FileOperations {
    /// Returns the directory a pane starts in.
    ///
    /// - Throws: An error that `BrowseFailure` can explain.
    func home() throws -> FilePath

    /// Returns the absolute path for what a person typed, with `~` for the home directory.
    ///
    /// - Throws: `BrowseFailure.invalidPath` if the text cannot be a path, or another error that `BrowseFailure` can explain.
    func resolve(typed text: String) throws -> FilePath

    /// Hands over the rows of a directory in batches, in the order they come, until the end or until `onBatch` throws.
    ///
    /// - Throws: The error of `onBatch`, or an error that `BrowseFailure` can explain.
    func list(_ path: FilePath, onBatch: ([FileItem]) throws -> Void) throws

    /// Tells where a symbolic link leads, following it.
    ///
    /// - Throws: An error that `BrowseFailure` can explain, when the conversation itself breaks.
    func linkTarget(of path: FilePath) throws -> FileItem.LinkTarget

    /// Opens a directory to read it a part at a time, following a link to it: whoever opens it has chosen to.
    ///
    /// - Throws: An error that `BrowseFailure` can explain.
    func openListing(_ path: FilePath) throws -> ListingCursor

    /// Reads the next part of an open directory, without `.` and `..`, or returns `nil` once it has ended.
    ///
    /// On this Mac a part has `limit` rows at most; on the server it is what one READDIR gives, and it may be empty.
    ///
    /// - Throws: An error that `BrowseFailure` can explain.
    func readListing(_ cursor: ListingCursor, upTo limit: Int) throws -> [FileItem]?

    /// Closes an open directory; closing it twice does nothing.
    func closeListing(_ cursor: ListingCursor)

    /// Returns the attributes of what a path leads to, following symbolic links.
    ///
    /// - Throws: An error that `OperationFailure` can explain.
    func targetAttributes(of path: FilePath) throws -> FileAttributes

    /// Starts telling when rows are added to, renamed in or taken from a directory, or returns `nil` where nothing can tell it.
    ///
    /// `onChange` is called on a thread of its own, and may be called more than once for one change.
    func watch(_ path: FilePath, onChange: @escaping @Sendable () -> Void) -> FolderWatch?
}

extension DirectorySource {
    /// Tells nothing: SFTP has no way for a server to say that a directory changed.
    public func watch(_ path: FilePath, onChange: @escaping @Sendable () -> Void) -> FolderWatch? {
        nil
    }
}
