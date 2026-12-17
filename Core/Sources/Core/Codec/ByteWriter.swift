// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Builds an SFTP packet by appending values as bytes.
public struct ByteWriter {
    /// The bytes written so far.
    public private(set) var bytes: [UInt8] = []

    /// Creates an empty writer.
    public init() {}

    /// Appends a single byte.
    public mutating func writeUInt8(_ value: UInt8) {
        bytes.append(value)
    }
    
    /// Appends a 32-bit integer as 4 bytes, big-endian.
    public mutating func writeUInt32(_ value: UInt32){
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }
    
    /// Appends a 64-bit integer as 8 bytes, big-endian.
    public mutating func writeUInt64(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: value >> shift))
        }
    }
    
    /// Appends a byte string: its length as a `UInt32`, then the bytes.
    public mutating func writeString(_ value: [UInt8]) {
        writeUInt32(UInt32(value.count))
        bytes.append(contentsOf: value)
    }
    
    /// Appends text as a UTF-8 byte string.
    public mutating func writeString(_ value: String) {
        writeString(Array(value.utf8))
    }

    /// Appends bytes as they are, without a length in front.
    public mutating func writeBytes(_ value: [UInt8]) {
        bytes.append(contentsOf: value)
    }
}
