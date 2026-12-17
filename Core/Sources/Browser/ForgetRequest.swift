// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// Saved secrets to forget, as the person is asked about them: the accounts of passwords and the keys of passphrases.
///
/// What is shown is exactly what is forgotten: the request carries both.
public struct ForgetRequest: Equatable, Sendable {
    /// The accounts whose saved passwords go, as `user@host:port`, safe to show.
    public let passwords: [String]

    /// The paths of the keys whose saved passphrases go, safe to show.
    public let passphrases: [String]

    /// What is forgotten, each once, in the order given.
    let accounts: [SecretAccount]

    /// Creates the request of these accounts, each once, or returns `nil` if there is none.
    init?(_ accounts: [SecretAccount]) {
        var seen = Set<SecretAccount>()
        let unique = accounts.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else {
            return nil
        }
        self.accounts = unique
        passwords = unique.compactMap { account in
            guard case .password(let server) = account else {
                return nil
            }
            return String(displaying: Array(server.text.utf8))
        }
        passphrases = unique.compactMap { account in
            guard case .passphrase(let keyPath) = account else {
                return nil
            }
            return String(displaying: Array(keyPath.utf8))
        }
    }
}
