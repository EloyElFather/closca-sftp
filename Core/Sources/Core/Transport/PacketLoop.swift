// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// What a packet loop asks for and hands over. It is called only on the loop's own thread, one call at a time.
public protocol PacketLoopDelegate: AnyObject, Sendable {
    /// Returns the next packet to write, without its length, or `nil` if nothing may be written now.
    func nextPacket() -> [UInt8]?

    /// Takes a packet that arrived, without its length.
    ///
    /// - Throws: an error if the stream can no longer be trusted; the loop then closes the channel.
    func received(_ packet: [UInt8]) throws

    /// Is told once that the loop has ended: `nil` after a clean end of the stream or a close, or the error that ended it.
    func loopEnded(_ error: (any Error)?)
}

/// A channel that writes and reads SFTP packets on a thread of its own, so that it reads while it writes.
public protocol PacketLoop: AnyObject, Sendable {
    /// Starts the loop; from then on only its thread touches the channel.
    func start(_ delegate: any PacketLoopDelegate)

    /// Tells the loop there may be something new to write.
    func wake()

    /// Ends the loop, which closes the channel itself. Closing twice is harmless.
    func close()
}
