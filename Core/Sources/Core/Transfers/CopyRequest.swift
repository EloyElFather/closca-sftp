// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// One file to copy between a folder of this Mac and a folder of the server, in one direction.
public struct CopyRequest: Sendable {
    /// Which way the file goes.
    public enum Direction: Sendable {
        case download, upload
    }

    /// The file at the destination the person chose to replace.
    public enum Replacing: Equatable, Sendable {
        /// The regular file on the server; uploads only.
        case remote
        /// The regular file of this Mac that had this identity when the person decided; downloads only.
        case local(LocalIdentity)
    }

    public var direction: Direction
    /// The folder of the server, as a path of bytes.
    public var remoteFolder: [UInt8]
    public var remoteName: FileName
    public var localFolder: LocalFolder
    public var localName: FileName
    /// What may be replaced; `nil` means the destination must not exist. A value for the other direction counts as `nil`.
    public var replacing: Replacing?
    /// Whether to go on from a partial file of ours if it is valid.
    public var resume: Bool
    /// Whether the source was chosen directly, so that it may be a symbolic link to a file.
    public var followsLink: Bool
    /// Downloads: whether the file placed is readable only by its owner (600), not with the original's permissions.
    public var privateCopy = false
    /// Downloads: the most bytes the file may have; more fails with `CopyError.tooLarge`, whether the server gives a size or not.
    public var byteLimit: UInt64?
    /// Uploads that replace the file on the server: its size and date of change, which it must still have; `nil` checks nothing.
    public var expectedDestination: FileAttributes?
    /// Uploads that make a new file: the permissions it gets, of which only the nine bits of `0o777` count.
    public var newFilePermissions: UInt32?

    /// Creates a request.
    public init(
        direction: Direction,
        remoteFolder: [UInt8],
        remoteName: FileName,
        localFolder: LocalFolder,
        localName: FileName,
        replacing: Replacing? = nil,
        resume: Bool = false,
        followsLink: Bool = false
    ) {
        self.direction = direction
        self.remoteFolder = remoteFolder
        self.remoteName = remoteName
        self.localFolder = localFolder
        self.localName = localName
        self.replacing = replacing
        self.resume = resume
        self.followsLink = followsLink
    }
}

/// How a copy that worked went.
public struct CopyOutcome: Equatable, Sendable {
    /// The size of the file now at the destination.
    public let bytes: UInt64
    /// Downloads: the file now at the destination.
    public let placed: LocalIdentity?
    /// Uploads: the old file was written over, because the temporary file could not be made or could not have its owner.
    public let wroteInPlace: Bool
    /// Uploads: the old file was removed and the new one renamed, because the server has no `posix-rename@openssh.com`.
    public let withoutAtomicReplace: Bool
    /// Downloads: the file grew while it was copied, and was copied with the size it had at the start.
    public let grew: Bool
    /// What the server said of the file: downloads, FSTAT of the original once open; uploads, FSTAT of the file written, before it was put in place.
    public let remote: FileAttributes?
    /// Downloads: the quarantine of macOS was set on the file; uploads: always false.
    public let quarantined: Bool
}

/// Why a copy of one file did not work.
public enum CopyError: Error, Equatable, Sendable {
    /// The source is not a regular file: a folder, a link that was not chosen directly, a named pipe, a device.
    case notRegularFile
    /// The file of the server ended before the size it had at the start; the partial file is kept.
    case sourceShrank
    /// The file of this Mac changed while it was read.
    case sourceChanged
    /// The disk of this Mac has no room for the file.
    case noSpace
    /// The copy does not measure what the original did.
    case sizeMismatch
    /// Something has the name at the destination, and the person did not choose to replace it.
    case destinationExists
    /// A folder has the name at the destination; a folder is never replaced by a file.
    case destinationIsFolder
    /// A symbolic link has the name at the destination; it is never followed or replaced.
    case destinationIsLink
    /// The file at the destination is not the one the person chose to replace.
    case destinationChanged
    /// Downloads: something else took the name of the partial file while it was written, so the copy is not put in place.
    case partialReplaced
    /// Downloads: the file has more bytes than the request's limit; nothing of it is kept.
    case tooLarge
    /// Downloads: the server answers reads with far fewer bytes than asked, again and again; nothing of it is kept.
    case serverStalls
    /// This Mac refused, with this `errno`.
    case local(Int32)
    /// The server refused, or the conversation with it broke.
    case remote(SFTPError)
    /// The copy was paused or stopped.
    case stopped
}
