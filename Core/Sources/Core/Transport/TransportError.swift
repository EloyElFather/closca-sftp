// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// An error thrown when the pipes to the process fail.
public enum TransportError: Error, Equatable {
    /// The transport was closed, or the process closed its end of the pipe.
    case closed

    /// The process stopped sending in the middle of a packet.
    case endedMidPacket

    /// A system call failed with this error number.
    case systemCallFailed(errno: Int32)

    /// The executable was not given as a file URL.
    case notAFileURL
}
