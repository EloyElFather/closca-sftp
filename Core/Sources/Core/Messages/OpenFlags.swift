// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// How OPEN opens a file, as the flags of SFTP v3 say it.
public struct OpenFlags: OptionSet, Equatable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let read = OpenFlags(rawValue: 0x01)
    public static let write = OpenFlags(rawValue: 0x02)
    public static let append = OpenFlags(rawValue: 0x04)
    /// Makes the file if it is not there.
    public static let create = OpenFlags(rawValue: 0x08)
    /// Empties a file that is there.
    public static let truncate = OpenFlags(rawValue: 0x10)
    /// With `create`, fails if anything has the path, a symbolic link included: nothing is replaced or followed.
    public static let exclusive = OpenFlags(rawValue: 0x20)
}
