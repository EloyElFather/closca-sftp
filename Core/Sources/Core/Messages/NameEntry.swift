// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// One entry of a NAME response: a file and its attributes.
public struct NameEntry: Equatable, Sendable {
    /// The name as sent by the server, not validated: it may be a full path, `.` or `..`.
    public var filename: [UInt8]

    /// A line in the style of `ls -l`. Its format is up to the server.
    public var longname: [UInt8]

    public var attributes: FileAttributes

    /// Creates an entry from its fields.
    public init(filename: [UInt8], longname: [UInt8], attributes: FileAttributes) {
        self.filename = filename
        self.longname = longname
        self.attributes = attributes
    }
}
