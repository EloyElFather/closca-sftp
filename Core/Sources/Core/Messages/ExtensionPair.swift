// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// A name and its data, as sent in VERSION extensions and in extended attributes.
public struct ExtensionPair: Equatable, Sendable {
    public var name: [UInt8]
    public var data: [UInt8]

    /// Creates a pair from its name and data.
    public init(name: [UInt8], data: [UInt8]) {
        self.name = name
        self.data = data
    }

    /// Reads a pair: the name string, then the data string.
    ///
    /// - Throws: `DecodeError.truncated` if the packet ends before the pair does.
    init(reading reader: inout ByteReader) throws {
        name = try reader.readString()
        data = try reader.readString()
    }
}
