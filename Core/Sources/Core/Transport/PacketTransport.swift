// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// A channel that carries whole SFTP packets to a server and back.
public protocol PacketTransport: AnyObject {
    /// Sends a packet, given without its length.
    func send(_ packet: [UInt8]) throws

    /// Waits for the next packet and returns it without its length, or `nil` once the server stops sending.
    func receive() throws -> [UInt8]?

    /// Closes the channel. Closing twice is harmless.
    func close()
}

extension ProcessTransport: PacketTransport {}
