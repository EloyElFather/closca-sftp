// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// How much a transfer asks of the server at once: the bytes of each READ and WRITE, and how many files it keeps open.
public struct SFTPLimits: Equatable, Sendable {
    /// What every SFTP v3 server must accept, used when a server does not say its limits.
    public static let standard = SFTPLimits(readLength: 32_768, writeLength: 32_768, openFiles: 64)

    /// The most bytes of one READ or WRITE: what fits, with its header, in a packet of 256 KiB.
    public static let largestLength = 261_120

    /// The fewest bytes of one READ or WRITE: a server that announces less would make a request of every few bytes.
    public static let smallestLength = 4_096

    /// The most files a transfer keeps open on the server at once.
    public static let mostOpenFiles = 64

    /// The most files the editing lane keeps open on the server at once.
    public static let editingOpenFiles = 4

    /// The bytes each READ asks for.
    public let readLength: Int
    /// The bytes each WRITE carries.
    public let writeLength: Int
    /// The files a transfer keeps open at once.
    public let openFiles: Int

    /// Creates the limits from their values, as they are.
    public init(readLength: Int, writeLength: Int, openFiles: Int) {
        self.readLength = readLength
        self.writeLength = writeLength
        self.openFiles = openFiles
    }

    /// Creates the limits from what a server announced: zero means it did not say, and nothing goes past the smallest
    /// and the largest this client uses.
    init(readLength: UInt64, writeLength: UInt64, openHandles: UInt64) {
        func bounded(_ value: UInt64, standard: Int, smallest: Int, largest: Int) -> Int {
            value == 0 ? standard : Int(min(max(value, UInt64(smallest)), UInt64(largest)))
        }
        self.init(
            readLength: bounded(readLength, standard: Self.standard.readLength, smallest: Self.smallestLength, largest: Self.largestLength),
            writeLength: bounded(writeLength, standard: Self.standard.writeLength, smallest: Self.smallestLength, largest: Self.largestLength),
            openFiles: bounded(openHandles, standard: Self.standard.openFiles, smallest: 1, largest: Self.mostOpenFiles)
        )
    }

    /// These limits with `editingOpenFiles` fewer open files, never fewer than one: what the queue of transfers uses.
    public var leavingRoomForEditing: SFTPLimits {
        SFTPLimits(
            readLength: readLength,
            writeLength: writeLength,
            openFiles: openFiles > Self.editingOpenFiles ? openFiles - Self.editingOpenFiles : 1
        )
    }
}
