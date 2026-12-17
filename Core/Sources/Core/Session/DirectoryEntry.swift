// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// A file in a directory listing, with a name that is safe to join to a path.
public struct DirectoryEntry: Equatable, Sendable {
    public var name: FileName

    /// A line in the style of `ls -l`. Its format is up to the server.
    public var longname: [UInt8]

    public var attributes: FileAttributes

    /// Creates an entry from its fields.
    public init(name: FileName, longname: [UInt8], attributes: FileAttributes) {
        self.name = name
        self.longname = longname
        self.attributes = attributes
    }
}
