// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Splits the stream of bytes coming from the server into SFTP packets.
///
/// An SFTP packet is a 4-byte big-endian length followed by that many bytes.
/// The server's bytes arrive in chunks of any size, so one chunk may hold half
/// a packet or several of them. Pass each chunk to `append(_:)`, then call
/// `nextPacket()` until it returns `nil`.
///
/// Once `nextPacket()` throws, the stream is out of sync and the connection
/// must be closed.
///
/// `append(_:)` keeps whatever it is given. The memory used stays small only if the
/// caller appends chunks of a limited size and takes the packets out after each one:
/// used that way, the framer never holds much more than two packets and one chunk.
public struct PacketFramer {
    /// The largest packet accepted, in bytes. The OpenSSH client uses the same limit.
    public static let maxPacketLength = 256 * 1024

    private static let lengthSize = 4

    // Readable outside the type so that a test can check that returned bytes are freed.
    private(set) var buffer: [UInt8] = []
    private var start = 0

    /// Creates an empty framer.
    public init() {}

    /// Returns the packet preceded by its length, ready to be sent.
    public static func frame(_ payload: [UInt8]) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeString(payload)
        return writer.bytes
    }

    /// Whether bytes have arrived that are not part of a returned packet yet.
    ///
    /// If the stream ends while this is `true`, it ended in the middle of a packet.
    public var hasPendingBytes: Bool {
        start < buffer.count
    }

    /// Adds bytes received from the server.
    public mutating func append(_ bytes: [UInt8]) {
        buffer.append(contentsOf: bytes)
    }

    /// Returns the next complete packet, without its length, or `nil` if more
    /// bytes are needed.
    ///
    /// The length is checked as soon as its four bytes are in, so a packet with a
    /// bad length is refused without waiting for the rest of it.
    ///
    /// - Throws: `DecodeError.emptyPacket` if the length is zero, or
    ///   `DecodeError.packetTooLarge` if it is above `maxPacketLength`.
    public mutating func nextPacket() throws -> [UInt8]? {
        let available = buffer.count - start
        guard available >= Self.lengthSize else {
            return nil
        }

        let length = Int(buffer[start]) << 24
            | Int(buffer[start + 1]) << 16
            | Int(buffer[start + 2]) << 8
            | Int(buffer[start + 3])
        guard length > 0 else {
            throw DecodeError.emptyPacket
        }
        guard length <= Self.maxPacketLength else {
            throw DecodeError.packetTooLarge
        }

        guard available - Self.lengthSize >= length else {
            return nil
        }

        let bodyStart = start + Self.lengthSize
        let packet = Array(buffer[bodyStart..<bodyStart + length])
        start = bodyStart + length
        discardReadBytes()
        return packet
    }

    // Frees the bytes already returned. Moving the rest of the buffer costs
    // time, so it only happens once more than half of it has been read.
    private mutating func discardReadBytes() {
        if start == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            start = 0
        } else if start > buffer.count / 2 {
            buffer.removeFirst(start)
            start = 0
        }
    }
}
