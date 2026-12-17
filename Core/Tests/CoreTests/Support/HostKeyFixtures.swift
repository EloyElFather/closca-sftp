// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Public keys made once for the tests, with their fingerprints as `ssh-keygen -l -E sha256` gives them.
///
/// No server has them: they only fill files of known hosts and stand for the key a server presented.
enum HostKeyFixtures {
    /// A key of a server, as a line of `known_hosts` has it after the name.
    struct Key {
        let line: String
        let fingerprint: String
    }

    static let first = Key(
        line: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAB3kOmwDxJp2KFH7JguZfuVcOL7AWzLgoVbYfmWHKL6",
        fingerprint: "SHA256:tfBVPAr1ipVPKnxjGqpC5z/zLRJNbjbvWWNNh4Rh2fA"
    )

    static let second = Key(
        line: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP7jbKshGMxCerv73e8fBNbMJvTrCZF80ewOSgnoGY+5",
        fingerprint: "SHA256:TdUE2BOxwfxmeqTYA8nN0+RM1qk5YIob0IeX5mvGsiY"
    )

    static let ecdsa = Key(
        line: "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBNUxciuzrZb5jcAaC6Wkd96QlPRFdQY27YoapbfHKdbIJef8X8Jwb0fO6aRBefJGG39OZzI/vMnmPgsD4rJVBAc=",
        fingerprint: "SHA256:n68P53dWyGMZyETNHelldQvIi+8xeKMSIIMxwRWl0DQ"
    )
}
