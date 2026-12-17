// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Where to connect: a host, with an optional user and port, checked to be safe to hand to `ssh`.
///
/// The rules are stricter than those of `ssh`. A leading `-` would be read as an option, and
/// `ssh` pastes the host and the user into commands of the user's configuration that a shell
/// runs, so a `;` or a `$(...)` in them would be executed. Only ASCII letters, digits and a
/// short list of symbols are allowed.
public struct ConnectionTarget: Equatable, Sendable {
    /// The longest host accepted, in bytes: the limit of a DNS name.
    public static let maxHostLength = 253

    /// The longest user accepted, in bytes.
    public static let maxUserLength = 255

    /// The user to log in as, or `nil` to let `ssh` choose.
    public let user: String?

    /// The host name or address, without brackets.
    public let host: String

    /// The port, or `nil` to let `ssh` choose.
    public let port: UInt16?

    /// The name `ssh` saves the key of this host under in `known_hosts`: the host alone on port 22 or with no port, and `[host]:port` on any other.
    ///
    /// A host that the user's configuration renames, or gives another port, is saved under the name and port the configuration gives instead.
    public var knownHostsName: String {
        guard let port, port != 22 else {
            return host
        }
        return "[\(host)]:\(port)"
    }

    /// Writes the target as `[user@]host[:port]`, with an IPv6 address between brackets; `init(parsing:)` reads it back.
    public var text: String {
        Self.text(user: user, host: host, port: port)
    }

    // A colon or a percent sign is only taken back between brackets, so a host with either is written between them.
    static func text(user: String?, host: String, port: UInt16?) -> String {
        let written = host.utf8.contains { addressSymbols.contains($0) } ? "[\(host)]" : host
        return (user.map { "\($0)@" } ?? "") + written + (port.map { ":\($0)" } ?? "")
    }

    /// Parses `[user@]host[:port]`, with an IPv6 address written in brackets.
    ///
    /// Blanks around the text are ignored. The user is what comes before the last `@`.
    ///
    /// - Throws: `ConnectionTargetError` if a part is missing or is not safe.
    public init(parsing text: String) throws {
        // Bytes, not characters: a character can be several code points, and one that
        // merely starts with `@` or `:` must not be taken for a separator.
        var rest = Array(text.utf8)[...]
        while let first = rest.first, Self.isBlank(first) {
            rest.removeFirst()
        }
        while let last = rest.last, Self.isBlank(last) {
            rest.removeLast()
        }

        if let at = rest.lastIndex(of: UInt8(ascii: "@")) {
            user = try Self.checkedUser(rest[..<at])
            rest = rest[(at + 1)...]
        } else {
            user = nil
        }

        let hostBytes: ArraySlice<UInt8>
        let portBytes: ArraySlice<UInt8>?
        let isBracketed = rest.first == UInt8(ascii: "[")
        if isBracketed {
            guard let closing = rest.firstIndex(of: UInt8(ascii: "]")) else {
                throw ConnectionTargetError.unbalancedBrackets
            }
            hostBytes = rest[(rest.startIndex + 1)..<closing]
            let afterBracket = rest[(closing + 1)...]
            if afterBracket.isEmpty {
                portBytes = nil
            } else if afterBracket.first == UInt8(ascii: ":") {
                portBytes = afterBracket.dropFirst()
            } else {
                throw ConnectionTargetError.unbalancedBrackets
            }
        } else if let colon = rest.firstIndex(of: UInt8(ascii: ":")) {
            // With more than one colon, as in an IPv6 address written without brackets,
            // there is no telling which of them starts the port.
            guard rest.lastIndex(of: UInt8(ascii: ":")) == colon else {
                throw ConnectionTargetError.invalidHost
            }
            hostBytes = rest[..<colon]
            portBytes = rest[(colon + 1)...]
        } else {
            hostBytes = rest
            portBytes = nil
        }

        host = try Self.checkedHost(hostBytes, allowingAddressSymbols: isBracketed)
        port = try portBytes.map(Self.checkedPort)
    }

    /// Creates a target from its parts, applying the same rules as to parsed text.
    ///
    /// - Throws: `ConnectionTargetError` if a part is empty or is not safe.
    public init(user: String?, host: String, port: UInt16?) throws {
        self.user = try user.map { try Self.checkedUser(Array($0.utf8)[...]) }
        self.host = try Self.checkedHost(Array(host.utf8)[...], allowingAddressSymbols: true)
        guard port != 0 else {
            throw ConnectionTargetError.invalidPort
        }
        self.port = port
    }

    private static func checkedUser(_ bytes: ArraySlice<UInt8>) throws -> String {
        guard !bytes.isEmpty else {
            throw ConnectionTargetError.emptyUser
        }
        guard bytes.count <= maxUserLength,
              bytes.first != UInt8(ascii: "-"),
              bytes.allSatisfy({ isLetterOrDigit($0) || userSymbols.contains($0) })
        else {
            throw ConnectionTargetError.invalidUser
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // The colon and the percent sign only appear in IPv6 addresses, so they are
    // accepted only where the text marked the host as one by using brackets.
    private static func checkedHost(_ bytes: ArraySlice<UInt8>, allowingAddressSymbols: Bool) throws -> String {
        guard !bytes.isEmpty else {
            throw ConnectionTargetError.emptyHost
        }
        guard bytes.count <= maxHostLength,
              bytes.first != UInt8(ascii: "-"),
              bytes.allSatisfy({
                  isLetterOrDigit($0)
                      || hostSymbols.contains($0)
                      || (allowingAddressSymbols && addressSymbols.contains($0))
              })
        else {
            throw ConnectionTargetError.invalidHost
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func checkedPort(_ bytes: ArraySlice<UInt8>) throws -> UInt16 {
        // The limit on digits also keeps the sum below from overflowing.
        // An empty port adds up to 0, which is refused like any other 0.
        guard bytes.count <= 5, bytes.allSatisfy(isDigit) else {
            throw ConnectionTargetError.invalidPort
        }
        let value = bytes.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
        guard let port = UInt16(exactly: value), port != 0 else {
            throw ConnectionTargetError.invalidPort
        }
        return port
    }

    private static let userSymbols = Array("._-@+".utf8)
    private static let hostSymbols = Array(".-_".utf8)
    private static let addressSymbols = Array(":%".utf8)

    private static func isBlank(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    // By ASCII range on purpose: `Character.isLetter` also accepts the letters of every
    // other alphabet, some of which look the same as these.
    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        isDigit(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
    }
}

/// The reason a connection target was refused.
public enum ConnectionTargetError: Error, Equatable {
    /// There is no host.
    case emptyHost

    /// The host is too long, starts with `-` or has a character that is not allowed.
    case invalidHost

    /// There is an `@` with nothing before it.
    case emptyUser

    /// The user is too long, starts with `-` or has a character that is not allowed.
    case invalidUser

    /// The port is not a number from 1 to 65535.
    case invalidPort

    /// An opening bracket is never closed, or something other than a port follows the closing one.
    case unbalancedBrackets
}
