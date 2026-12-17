// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// A directory open on the server, read a part at a time with `SFTPSession.readDirectory(_:priority:)`.
public struct DirectoryCursor: Sendable {
    /// The handle the server gave the directory.
    public let handle: [UInt8]

    // Servers list the directory itself and its parent, `.` and `..`, which are not files of the
    // directory. Each is skipped once; a second one is refused like any other unsafe name, or a
    // server could repeat them forever.
    var skippable: Set<[UInt8]> = [[0x2E], [0x2E, 0x2E]]

    init(handle: [UInt8]) {
        self.handle = handle
    }
}
