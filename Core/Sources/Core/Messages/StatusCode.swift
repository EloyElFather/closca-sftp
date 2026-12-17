// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The result code of a STATUS response.
///
/// It keeps any value the server sends, including codes this client has no name for.
public struct StatusCode: RawRepresentable, Equatable, Sendable {
    public let rawValue: UInt32

    /// Creates a status code from the number sent by the server.
    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let ok = StatusCode(rawValue: 0)
    public static let endOfFile = StatusCode(rawValue: 1)
    public static let noSuchFile = StatusCode(rawValue: 2)
    public static let permissionDenied = StatusCode(rawValue: 3)
    public static let failure = StatusCode(rawValue: 4)
    public static let badMessage = StatusCode(rawValue: 5)
    public static let noConnection = StatusCode(rawValue: 6)
    public static let connectionLost = StatusCode(rawValue: 7)
    public static let operationUnsupported = StatusCode(rawValue: 8)
}
