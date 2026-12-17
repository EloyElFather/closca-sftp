// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Reads values, in order, from the bytes of an SFTP packet.
public struct ByteReader {
    private let bytes: [UInt8]
    private var offset = 0

    /// Creates a reader over the given bytes.
    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }
    
    /// The number of bytes not yet read.
    public var remaining: Int {
        bytes.count - offset
    }
    
    /// Reads a single byte.
    ///
    /// - Throws: `DecodeError.truncated` if no bytes remain.
    public mutating func readUInt8() throws -> UInt8 {
        guard remaining >= 1 else {
            throw DecodeError.truncated
        }
        
        let value = bytes[offset]
        offset += 1
        return value
    }
    
    /// Reads 4 bytes as a big-endian 32-bit integer.
    ///
    /// - Throws: `DecodeError.truncated` if fewer than 4 bytes remain.
    public mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else {
            throw DecodeError.truncated
        }

        var value: UInt32 = 0
        for _ in 0..<4 {
            value = (value << 8) | UInt32(bytes[offset])
            offset += 1
        }
        return value
    }
    
    /// Reads 8 bytes as a big-endian 64-bit integer.
    ///
    /// - Throws: `DecodeError.truncated` if fewer than 8 bytes remain.
    public mutating func readUInt64() throws -> UInt64 {
        guard remaining >= 8 else {
            throw DecodeError.truncated
        }

        var value: UInt64 = 0
        for _ in 0..<8 {
            value = (value << 8) | UInt64(bytes[offset])
            offset += 1
        }
        return value
    }
    
    /// Reads a byte string: a `UInt32` length, then that many bytes.
    ///
    /// - Throws: `DecodeError.truncated` if the length is larger than what remains.
    public mutating func readString() throws -> [UInt8] {
        let length = Int(try readUInt32())
        guard length <= remaining else {
            throw DecodeError.truncated
        }

        let value = Array(bytes[offset..<offset + length])
        offset += length
        return value
    }
}
