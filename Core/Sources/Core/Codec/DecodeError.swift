// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// An error thrown when a packet cannot be decoded.
public enum DecodeError: Error, Equatable {
    /// The packet ended before the expected data.
    case truncated

    /// The packet declares a length of zero.
    case emptyPacket

    /// The packet declares a length above `PacketFramer.maxPacketLength`.
    case packetTooLarge

    /// The packet has a type byte that is not a response this client understands.
    case unknownMessageType(UInt8)

    /// The handle is longer than `Response.maxHandleLength`.
    case handleTooLong

    /// The attributes carry flag bits that SFTP v3 does not define, so their layout is unknown.
    case unknownAttributeFlags(UInt32)

    /// The key `ssh` said the server presented does not have the shape of a type and a SHA-256 fingerprint.
    case invalidHostKey
}
