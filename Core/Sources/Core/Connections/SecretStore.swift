// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// What a secret is saved for: the password of an account on a server, or the passphrase of a key of this Mac.
public enum SecretAccount: Hashable, Sendable {
    /// The password of `user@host:port`, as the app resolved it and gave it to `ssh`.
    case password(ServerAccount)

    /// The passphrase of the key at this path, as `ssh` writes it in its question.
    case passphrase(keyPath: String)

    /// The longest path of a key that names an account, in bytes: `ssh` cuts the path in its question at 100.
    static let maxKeyPathLength = 99

    /// Takes the path a passphrase question names, if it is UTF-8 of 1 to 99 bytes with no control characters.
    init?(keyPath bytes: [UInt8]) {
        guard (1...Self.maxKeyPathLength).contains(bytes.count),
              let path = String(bytes: bytes, encoding: .utf8),
              !path.unicodeScalars.contains(where: DisplayScalar.isControl)
        else {
            return nil
        }
        self = .passphrase(keyPath: path)
    }

    /// The name of its item in the keychain, `password:user@host:port` or `passphrase:<path>`, or `nil` for the
    /// path of a key too long to be the account of one.
    var itemName: String? {
        switch self {
        case .password(let account):
            return "password:" + account.text
        case .passphrase(let keyPath):
            return keyPath.utf8.count <= Self.maxKeyPathLength ? "passphrase:" + keyPath : nil
        }
    }

    /// The name a person reads for its item in Keychain Access.
    var label: String {
        switch self {
        case .password(let account):
            "SFTPClient: \(account.user)@\(account.host)"
        case .passphrase(let keyPath):
            "SFTPClient: " + keyPath
        }
    }
}

/// What an item of the keychain holds, all of it in its protected data: the secret, the key the server presented
/// when a password was saved, and whether it was sent and not yet seen to work.
///
/// It shows nothing of itself when printed or dumped.
public struct SavedSecret: Equatable, Sendable, CustomReflectable {
    /// The version of the bytes it is kept as.
    static let version: UInt8 = 1

    /// The most bytes an item is read from.
    static let maxEncodedLength = 64 * 1024

    /// The secret, as `ssh` is answered with it.
    let secret: [UInt8]

    /// The key the server presented when the password was saved; none for a passphrase.
    let hostKey: PresentedHostKey?

    /// Whether it was sent and the connection has not been seen to work since: it is never sent again on its own.
    let isPending: Bool

    /// Creates what is saved, if `ssh` would get the secret whole.
    ///
    /// - Throws: `SecretStoreError.unsavable` if the secret is empty, longer than 1023 bytes, or has an end of
    ///   line or a NUL: `ssh` would get another one.
    init(secret: [UInt8], hostKey: PresentedHostKey?, isPending: Bool) throws(SecretStoreError) {
        guard Self.reachesWhole(secret) else {
            throw .unsavable
        }
        self.init(checked: secret, hostKey: hostKey, isPending: isPending)
    }

    private init(checked secret: [UInt8], hostKey: PresentedHostKey?, isPending: Bool) {
        self.secret = secret
        self.hostKey = hostKey
        self.isPending = isPending
    }

    /// Reads what an item holds.
    ///
    /// - Throws: `SecretStoreError.malformed` if it is longer than 64 KiB, of another version, cut short, has bytes
    ///   after its last field, a key of another shape, a flag that is neither 0 nor 1, or a secret `ssh` would not get whole.
    init(decoding bytes: [UInt8]) throws(SecretStoreError) {
        guard bytes.count <= Self.maxEncodedLength,
              let fields = try? Self.fields(of: bytes),
              Self.reachesWhole(fields.secret)
        else {
            throw .malformed
        }
        self.init(checked: fields.secret, hostKey: fields.hostKey, isPending: fields.isPending)
    }

    // Reads the fields in their order, each one checked before the next is read.
    private static func fields(of bytes: [UInt8]) throws -> (secret: [UInt8], hostKey: PresentedHostKey?, isPending: Bool) {
        var reader = ByteReader(bytes)
        guard try reader.readUInt8() == version else {
            throw SecretStoreError.malformed
        }
        let secret = try reader.readString()
        let hostKey: PresentedHostKey?
        switch try reader.readUInt8() {
        case 0:
            hostKey = nil
        case 1:
            let type = try reader.readString()
            hostKey = try PresentedHostKey(type: type, fingerprint: try reader.readString())
        default:
            throw SecretStoreError.malformed
        }
        let mark = try reader.readUInt8()
        guard mark <= 1, reader.remaining == 0 else {
            throw SecretStoreError.malformed
        }
        return (secret, hostKey, mark == 1)
    }

    /// Returns the bytes it is kept as: the version, the secret, 1 and the key or 0, and the mark.
    func encoded() -> [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt8(Self.version)
        writer.writeString(secret)
        if let hostKey {
            writer.writeUInt8(1)
            writer.writeString(hostKey.type)
            writer.writeString(hostKey.fingerprint)
        } else {
            writer.writeUInt8(0)
        }
        writer.writeUInt8(isPending ? 1 : 0)
        return writer.bytes
    }

    /// Returns the same secret, for the same key, with the mark set or taken away.
    func marked(_ isPending: Bool) -> SavedSecret {
        // The secret was checked when this one was made.
        SavedSecret(checked: secret, hostKey: hostKey, isPending: isPending)
    }

    /// Shows no field: the secret is never printed.
    public var customMirror: Mirror {
        Mirror(self, children: [:])
    }

    // ssh reads up to 1023 bytes and stops at the first end of line or NUL (as `PromptOutcome` checks a typed answer).
    private static func reachesWhole(_ secret: [UInt8]) -> Bool {
        !secret.isEmpty
            && secret.count <= PromptOutcome.maxAnswerLength
            && !secret.contains { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") || $0 == 0 }
    }
}

/// Why a secret could not be read, saved or removed. None of them carries the secret.
public enum SecretStoreError: Error, Hashable, Sendable {
    /// The item holds what this version does not understand. It is left as it is.
    case malformed

    /// The secret cannot be kept: it is empty, or `ssh` would not get it whole.
    case unsavable

    /// The account names no item: the path of its key is too long.
    case invalidAccount

    /// The keychain failed, with this status.
    case keychain(status: Int32)
}

/// Where secrets are kept: the keychain, or for the tests one in memory.
///
/// Reading or saving may wait for a dialog of macOS: it is never done on the main thread nor on those of `async` code.
public protocol SecretStore: Sendable {
    /// Returns what is saved for the account, or `nil` if nothing is.
    ///
    /// - Throws: `SecretStoreError` if the item cannot be read or is not understood; it is not removed.
    func read(_ account: SecretAccount) throws(SecretStoreError) -> SavedSecret?

    /// Saves the secret for the account, in place of whatever was saved for it.
    ///
    /// - Throws: `SecretStoreError` if it cannot be saved.
    func save(_ secret: SavedSecret, for account: SecretAccount) throws(SecretStoreError)

    /// Removes what is saved for the account; nothing saved is no failure.
    ///
    /// - Throws: `SecretStoreError` if it cannot be removed.
    func remove(_ account: SecretAccount) throws(SecretStoreError)

    /// Tells whether something is saved for the account, asking only for its attributes, which shows no dialog.
    func exists(_ account: SecretAccount) -> Bool
}
