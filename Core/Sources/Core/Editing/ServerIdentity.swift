// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The server a copy belongs to: the accounts the configuration resolved, and the key the server presented.
///
/// Its `==` compares every part, a `nil` key with a `nil` key too: it is for tests and the log. Whether two are the
/// same server is told only by `sameServer(as:)`, where a key that is not known matches nothing.
public struct ServerIdentity: Equatable, Hashable, Sendable {
    /// The account of the server the files are on.
    public let account: ServerAccount

    /// The account of the server the connection jumped through, if any.
    public let jump: ServerAccount?

    /// `nil` when the connection did not learn it: then it matches no key, not even another `nil`.
    public let hostKey: PresentedHostKey?

    /// Creates an identity from its accounts and the key the server presented.
    public init(account: ServerAccount, jump: ServerAccount?, hostKey: PresentedHostKey?) {
        self.account = account
        self.jump = jump
        self.hostKey = hostKey
    }

    /// Same account and same jump, whatever the key.
    public func sameAccount(as other: ServerIdentity) -> Bool {
        account == other.account && jump == other.jump
    }

    /// Same account, same jump and the same key, which must be known on both sides.
    public func sameServer(as other: ServerIdentity) -> Bool {
        guard let mine = hostKey, let theirs = other.hostKey else {
            return false
        }
        return sameAccount(as: other) && mine == theirs
    }
}
