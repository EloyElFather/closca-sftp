// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Key a server presented")
struct PresentedHostKeyTests {
    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    private static let digits = String(fingerprint.dropFirst(7))
    private static let allButLast = String(digits.dropLast())

    private static let goodKeys: [(String, String)] = [
        ("ssh-ed25519", fingerprint),
        ("ecdsa-sha2-nistp256", "SHA256:NuVYGFUv/vD+XeTuc7QadktiYL/rn9jB7dSQucnO1ns"),
        ("ssh-ed25519-cert-v01@openssh.com", "SHA256:" + String(repeating: "A", count: 43)),
        ("sk-ssh-ed25519@openssh.com", "SHA256:" + String(repeating: "/", count: 21) + String(repeating: "+", count: 22)),
        ("rsa_sha2.512", "SHA256:" + String(repeating: "z", count: 33) + "0123456789"),
        (String(repeating: "a", count: 64), fingerprint),
    ]

    private static let badFingerprints: [String] = [
        String(fingerprint.dropLast()),
        fingerprint + "A",
        String(fingerprint.dropLast()) + "=",
        fingerprint + "=",
        "MD5:" + String(repeating: "ab:", count: 15) + "ab",
        "MD5:" + digits,
        "sha256:" + digits,
        "SHA256 " + digits,
        "SHA256:" + allButLast + " ",
        "SHA256:" + allButLast + "-",
        "SHA256:" + allButLast + "_",
        "SHA256:" + allButLast + "\n",
        "SHA256:" + allButLast + "é",
        "SHA256:",
        "NONE",
        "",
    ]

    private static let badTypes: [String] = [
        "", "ssh-ed25519;", "ssh;touch pwn", "ssh ed25519", "ssh/ed25519", "ssh-ed25519\n", "ssh-éd25519",
        String(repeating: "a", count: 65),
    ]

    private static func key(_ type: String, _ fingerprint: String) throws -> PresentedHostKey {
        try PresentedHostKey(type: Array(type.utf8), fingerprint: Array(fingerprint.utf8))
    }

    @Test("Takes a type and a fingerprint of SHA256 and 43 characters of base64", arguments: goodKeys)
    func takesKey(type: String, fingerprint: String) throws {
        let key = try Self.key(type, fingerprint)

        #expect(key.type == type)
        #expect(key.fingerprint == fingerprint)
    }

    @Test("Refuses a fingerprint of another shape", arguments: badFingerprints)
    func refusesFingerprint(fingerprint: String) {
        #expect(throws: DecodeError.invalidHostKey) {
            try Self.key("ssh-ed25519", fingerprint)
        }
    }

    @Test("Refuses a type of another shape", arguments: badTypes)
    func refusesType(type: String) {
        #expect(throws: DecodeError.invalidHostKey) {
            try Self.key(type, Self.fingerprint)
        }
    }

    @Test("Refuses bytes of a type that are not text")
    func refusesTypeBytes() {
        #expect(throws: DecodeError.invalidHostKey) {
            try PresentedHostKey(type: [0x73, 0xFF, 0x68], fingerprint: Array(Self.fingerprint.utf8))
        }
        #expect(throws: DecodeError.invalidHostKey) {
            try PresentedHostKey(type: [0x73, 0x00, 0x68], fingerprint: Array(Self.fingerprint.utf8))
        }
    }
}
