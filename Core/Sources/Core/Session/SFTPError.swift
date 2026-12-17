// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// An error in the conversation with the SFTP server.
public enum SFTPError: Error, Equatable {
    /// The server speaks a protocol version other than 3.
    case unsupportedVersion(UInt32)

    /// The server stopped sending before it answered.
    case connectionClosed

    /// The server answered with a message that does not fit the request.
    case unexpectedResponse

    /// The server answered with an id that no request is waiting for.
    case unknownID(UInt32)

    /// The server refused the request.
    case status(code: StatusCode, message: [UInt8])

    /// The server listed a file name that is not safe to use.
    case invalidFileName([UInt8])

    /// The server resolved a path to something that is not an absolute path without NUL bytes.
    case invalidPath([UInt8])
}
