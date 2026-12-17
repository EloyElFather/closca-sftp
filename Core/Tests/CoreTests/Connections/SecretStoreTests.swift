// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Saved secrets and the accounts they are saved for")
struct SecretStoreTests {
    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    private static let recognizable = "hunter2-recognizable"

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func key(type: String = "ssh-ed25519", fingerprint: String = fingerprint) throws -> PresentedHostKey {
        try PresentedHostKey(type: bytes(type), fingerprint: bytes(fingerprint))
    }

    // The bytes of an item written by hand: version, secret, whether a key follows, the key, and the mark.
    private static func item(
        version: UInt8 = 1,
        secret: [UInt8] = bytes("hunter2"),
        keyFlag: UInt8 = 1,
        type: String = "ssh-ed25519",
        fingerprint: String = fingerprint,
        mark: UInt8 = 0
    ) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt8(version)
        writer.writeString(secret)
        writer.writeUInt8(keyFlag)
        if keyFlag == 1 {
            writer.writeString(type)
            writer.writeString(fingerprint)
        }
        writer.writeUInt8(mark)
        return writer.bytes
    }

    @Test("Reads back what it writes, with a key of the server or without one, marked or not", arguments: [false, true], [false, true])
    func readsBack(hasKey: Bool, isPending: Bool) throws {
        let saved = try SavedSecret(secret: Self.bytes("hunter2"), hostKey: hasKey ? try Self.key() : nil, isPending: isPending)

        let read = try SavedSecret(decoding: saved.encoded())

        #expect(read.secret == Self.bytes("hunter2"))
        #expect(read.hostKey == (hasKey ? try Self.key() : nil))
        #expect(read.isPending == isPending)
    }

    @Test("Writes the version, the secret, the key of the server and the mark, in that order")
    func writesInOrder() throws {
        let saved = try SavedSecret(secret: Self.bytes("hunter2"), hostKey: try Self.key(), isPending: true)
        let unkeyed = try SavedSecret(secret: Self.bytes("hunter2"), hostKey: nil, isPending: false)

        #expect(saved.encoded() == Self.item(mark: 1))
        #expect(unkeyed.encoded() == Self.item(keyFlag: 0))
    }

    @Test("Gives the same secret marked, or not, and nothing else changed")
    func marks() throws {
        let saved = try SavedSecret(secret: Self.bytes("hunter2"), hostKey: try Self.key(), isPending: false)

        let marked = saved.marked(true)

        #expect(marked.isPending)
        #expect(marked.secret == saved.secret)
        #expect(marked.hostKey == saved.hostKey)
        #expect(!marked.marked(false).isPending)
    }

    @Test("Keeps a secret of 1023 bytes, the most ssh reads")
    func keepsLongestSecret() throws {
        let secret = [UInt8](repeating: UInt8(ascii: "x"), count: 1023)

        let read = try SavedSecret(decoding: try SavedSecret(secret: secret, hostKey: nil, isPending: false).encoded())

        #expect(read.secret == secret)
    }

    private static let unsendable: [[UInt8]] = [
        [],
        [UInt8](repeating: UInt8(ascii: "x"), count: 1024),
        bytes("a\nb"),
        bytes("a\rb"),
        [UInt8(ascii: "a"), 0, UInt8(ascii: "b")],
    ]

    @Test("Refuses to keep a secret that is empty or that ssh would not get whole", arguments: unsendable)
    func refusesUnsendable(secret: [UInt8]) {
        #expect(throws: SecretStoreError.unsavable) {
            try SavedSecret(secret: secret, hostKey: nil, isPending: false)
        }
    }

    @Test("Does not understand an item whose secret is empty or that ssh would not get whole", arguments: unsendable)
    func doesNotUnderstandUnsendable(secret: [UInt8]) {
        #expect(throws: SecretStoreError.malformed) {
            try SavedSecret(decoding: Self.item(secret: secret))
        }
    }

    @Test("Does not understand an item of another version", arguments: [0, 2, 255] as [UInt8])
    func doesNotUnderstandOtherVersion(version: UInt8) {
        #expect(throws: SecretStoreError.malformed) {
            try SavedSecret(decoding: Self.item(version: version))
        }
    }

    @Test("Does not understand an item cut short anywhere", arguments: [false, true])
    func doesNotUnderstandCutItem(hasKey: Bool) {
        let whole = Self.item(keyFlag: hasKey ? 1 : 0)

        for length in 0..<whole.count {
            #expect(throws: SecretStoreError.malformed, "cut at \(length) of \(whole.count)") {
                try SavedSecret(decoding: Array(whole.prefix(length)))
            }
        }
    }

    @Test("Does not understand an item with bytes after the mark")
    func doesNotUnderstandTrailingBytes() {
        #expect(throws: SecretStoreError.malformed) {
            try SavedSecret(decoding: Self.item() + [0])
        }
    }

    @Test("Does not understand a key of the server of another shape", arguments: [
        ("ssh-ed25519", String(fingerprint.dropLast())),
        ("ssh-ed25519", "MD5:" + String(fingerprint.dropFirst(7))),
        ("ssh;touch pwn", fingerprint),
        ("", fingerprint),
        ("ssh-ed25519", ""),
    ])
    func doesNotUnderstandMalformedKey(type: String, fingerprint: String) {
        #expect(throws: SecretStoreError.malformed) {
            try SavedSecret(decoding: Self.item(type: type, fingerprint: fingerprint))
        }
    }

    @Test("Does not understand a mark or a sign of the key that is neither 0 nor 1", arguments: [(2, 0), (255, 0), (1, 2), (0, 255)] as [(UInt8, UInt8)])
    func doesNotUnderstandOtherFlags(keyFlag: UInt8, mark: UInt8) {
        #expect(throws: SecretStoreError.malformed) {
            try SavedSecret(decoding: Self.item(keyFlag: keyFlag, mark: mark))
        }
    }

    @Test("Does not understand an item longer than 64 KiB")
    func doesNotUnderstandHugeItem() {
        let huge = [UInt8](repeating: 0, count: SavedSecret.maxEncodedLength + 1)

        #expect(SavedSecret.maxEncodedLength == 64 * 1024)
        #expect(throws: SecretStoreError.malformed) {
            try SavedSecret(decoding: huge)
        }
    }

    @Test("Shows nothing of the secret when it is described, reflected or dumped")
    func showsNothing() throws {
        let saved = try SavedSecret(secret: Self.bytes(Self.recognizable), hostKey: try Self.key(), isPending: true)
        var dumped = ""
        dump(saved, to: &dumped)
        var dumpedInList = ""
        dump([saved], to: &dumpedInList)

        let shown = [String(describing: saved), String(reflecting: saved), dumped, "\([saved])"]
        let hidden = shown.allSatisfy { !$0.contains("hunter2") && !$0.contains(where: \.isNumber) }
            && !dumpedInList.contains("hunter2") && !dumpedInList.contains("104")
        #expect(hidden, "\(shown + [dumpedInList])")
    }

    @Test("Names the item of a password by its whole account, and labels it with the user and the host", arguments: [
        ("root@host:22", "password:root@host:22", "SFTPClient: root@host"),
        ("eloy@[::1]:2222", "password:eloy@[::1]:2222", "SFTPClient: eloy@::1"),
    ])
    func namesPassword(text: String, name: String, label: String) throws {
        let account = SecretAccount.password(try #require(ServerAccount(text: text)))

        #expect(account.itemName == name)
        #expect(account.label == label)
    }

    @Test("Names the item of a passphrase by the path of its key")
    func namesPassphrase() {
        let account = SecretAccount.passphrase(keyPath: "/Users/u/.ssh/id_ed25519")

        #expect(account.itemName == "passphrase:/Users/u/.ssh/id_ed25519")
        #expect(account.label == "SFTPClient: /Users/u/.ssh/id_ed25519")
    }

    @Test("Gives no item name to the path of a key that could not be its account")
    func namesNoLongPath() {
        let account = SecretAccount.passphrase(keyPath: "/" + String(repeating: "k", count: 99))

        #expect(account.itemName == nil)
    }

    @Test("Takes the path a passphrase question names: text of 1 to 99 bytes with no controls", arguments: [
        "/Users/u/.ssh/id",
        "k",
        "/Users/ñandú/.ssh/clé",
        "/" + String(repeating: "k", count: 98),
        "/Users/u/my key",
    ])
    func takesKeyPath(path: String) throws {
        let account = try #require(SecretAccount(keyPath: Self.bytes(path)))

        #expect(account == .passphrase(keyPath: path))
    }

    @Test("Takes no account from a path that is empty, of 100 bytes or more, not UTF-8, or with a control", arguments: [
        [],
        bytes("/" + String(repeating: "k", count: 99)),
        bytes("/" + String(repeating: "ñ", count: 50)),
        [0x2F, 0xFF, 0x6B],
        bytes("/Users/u/\u{1B}[2Jkey"),
        bytes("/Users/u/key\t"),
        bytes("/Users/u/key\u{7F}"),
        bytes("/Users/u/key\u{85}"),
    ] as [[UInt8]])
    func takesNoKeyPath(path: [UInt8]) {
        #expect(SecretAccount(keyPath: path) == nil)
    }
}
