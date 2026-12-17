// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// An account on a server with all its parts known: `user@host:port`.
///
/// It is what a target turns into once nothing is left for `ssh` to choose, and what a saved
/// site and a recent entry remember of the connection they made.
public struct ServerAccount: Equatable, Hashable, Sendable {
    /// The user logged in as.
    public let user: String

    /// The host name or address, without brackets.
    public let host: String

    /// The port.
    public let port: UInt16

    /// Creates an account from its parts, with the rules of `ConnectionTarget`.
    ///
    /// - Throws: `ConnectionTargetError` if a part is empty or is not safe.
    public init(user: String, host: String, port: UInt16) throws {
        let target = try ConnectionTarget(user: user, host: host, port: port)
        self.user = user
        self.host = target.host
        self.port = port
    }

    /// Reads `user@host:port`, or returns `nil` if a part is missing or is not safe.
    public init?(text: String) {
        guard let target = try? ConnectionTarget(parsing: text) else {
            return nil
        }
        self.init(target)
    }

    /// Takes the account of a target, or returns `nil` if the target leaves the user or the port to `ssh`.
    public init?(_ target: ConnectionTarget) {
        guard let user = target.user, let port = target.port else {
            return nil
        }
        self.user = user
        self.host = target.host
        self.port = port
    }

    /// Writes the account as `user@host:port`, with an IPv6 address between brackets.
    public var text: String {
        ConnectionTarget.text(user: user, host: host, port: port)
    }

    /// The name `ssh` saves the key of this server under in `known_hosts`: the host alone on port 22, and `[host]:port` on any other.
    public var knownHostsName: String {
        port == 22 ? host : "[\(host)]:\(port)"
    }
}
