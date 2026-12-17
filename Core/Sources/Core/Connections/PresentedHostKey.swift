// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The key a `ssh` said the server presented: its type and its fingerprint, each with the shape `ssh` gives it.
///
/// It comes from the helper `ssh` runs as its `KnownHostsCommand`, before any question. The server chooses the key,
/// never what reaches the application: `ssh` works the fingerprint out itself.
public struct PresentedHostKey: Equatable, Hashable, Sendable {
    /// The longest type taken, in bytes.
    static let maxTypeLength = 64

    /// What a fingerprint starts with: `ssh` is always told to use SHA-256.
    static let fingerprintPrefix = Array("SHA256:".utf8)

    /// The characters after the prefix: a SHA-256 hash in base64, without padding.
    static let fingerprintDigits = 43

    /// The type of the key as `ssh` names it, such as `ssh-ed25519` or `ecdsa-sha2-nistp256`.
    public let type: String

    /// The fingerprint of the key: `SHA256:` and 43 characters of base64 without padding.
    public let fingerprint: String

    /// Takes the type and the fingerprint `ssh` gave, if each has its shape.
    ///
    /// - Throws: `DecodeError.invalidHostKey` if the type or the fingerprint does not have its shape.
    init(type: [UInt8], fingerprint: [UInt8]) throws {
        guard !type.isEmpty, type.count <= Self.maxTypeLength, type.allSatisfy(Self.isTypeByte) else {
            throw DecodeError.invalidHostKey
        }
        guard fingerprint.count == Self.fingerprintPrefix.count + Self.fingerprintDigits,
              fingerprint.starts(with: Self.fingerprintPrefix),
              fingerprint.dropFirst(Self.fingerprintPrefix.count).allSatisfy(Self.isBase64Byte)
        else {
            throw DecodeError.invalidHostKey
        }
        // Both are ASCII by now.
        self.type = String(decoding: type, as: UTF8.self)
        self.fingerprint = String(decoding: fingerprint, as: UTF8.self)
    }

    // Letters, digits and `@ . - _`, as in `ssh-ed25519-cert-v01@openssh.com`.
    private static func isTypeByte(_ byte: UInt8) -> Bool {
        isLetterOrDigit(byte) || Array("@.-_".utf8).contains(byte)
    }

    private static func isBase64Byte(_ byte: UInt8) -> Bool {
        isLetterOrDigit(byte) || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "/")
    }

    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}
