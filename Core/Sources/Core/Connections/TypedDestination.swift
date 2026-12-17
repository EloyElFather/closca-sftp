// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// What a person types to connect: `[user@]host[:port]`, or an `sftp://` address with a folder to start in.
///
/// A password never goes in an address: one with a password is refused, with any scheme or none, and
/// the reason does not carry what was typed, so that it can be shown and kept without the password.
public struct TypedDestination: Equatable, Sendable {
    /// Why typed text is not a place to connect to.
    public enum Problem: Error, Equatable, Sendable {
        /// The place to connect to is not one, for this reason.
        case target(ConnectionTargetError)
        /// The address has a password, as in `sftp://user:password@host`.
        case passwordInAddress
        /// The address is of another protocol, such as `ftp://` or `https://`.
        case notSFTP
        /// The folder of the address has an escape that is not one, a control character or bytes that are not UTF-8.
        case pathInvalid
    }

    /// Where to connect.
    public let target: ConnectionTarget

    /// The folder of an `sftp://` address, decoded, to start in on the server; the server resolves it.
    ///
    /// One that starts with `/~/`, or is `/~` alone, is read from the home directory, as `curl` reads it: `~/x` or `~`.
    public let folder: String?

    /// Reads `[user@]host[:port]` as `ConnectionTarget` does, or `sftp://[user@]host[:port][/folder]`.
    ///
    /// Blanks around the text are ignored, and the scheme is read in any capitals.
    ///
    /// - Throws: `Problem`.
    public init(parsing text: String) throws {
        var bytes = Array(text.utf8)[...]
        while let first = bytes.first, Self.isBlank(first) {
            bytes.removeFirst()
        }
        while let last = bytes.last, Self.isBlank(last) {
            bytes.removeLast()
        }
        guard let (scheme, rest) = Self.address(bytes) else {
            // With no folder, the whole text: a slash in a password does not hide it.
            try Self.checkNoPassword(bytes)
            target = try Self.target(bytes)
            folder = nil
            return
        }
        // The authority ends at the first slash; what follows is the folder, which may have a colon and an `@`.
        let slash = rest.firstIndex(of: UInt8(ascii: "/"))
        let authority = rest[..<(slash ?? rest.endIndex)]
        // Before anything else, whatever the scheme: the field that holds it is then emptied.
        try Self.checkNoPassword(authority)
        // A slash in a password ends the authority early: in `u:pa/ss@h` what follows the colon is no port.
        if !authority.contains(UInt8(ascii: "@")), let slash, rest[slash...].contains(UInt8(ascii: "@")),
           let port = Self.afterColon(authority), port.isEmpty || !port.allSatisfy(Self.isDigit) {
            throw Problem.passwordInAddress
        }
        guard scheme.count == 4, zip(scheme, "sftp".utf8).allSatisfy({ $0 | 0x20 == $1 }) else {
            throw Problem.notSFTP
        }
        target = try Self.target(authority)
        folder = try slash.map { try Self.decoded(rest[$0...]) }
    }

    /// Tells whether text has the shape of a place to connect to, and not of a word to search for.
    ///
    /// It has the shape when it has an `@`, a `:`, a `.` or a `/`: a user, a port, a name with dots or an address.
    public static func hasShape(_ text: String) -> Bool {
        text.utf8.contains { $0 == UInt8(ascii: "@") || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "/") }
    }

    // Splits `scheme://rest`, if the text starts with a scheme: a letter, then letters, digits, `+`, `-` or `.`.
    private static func address(_ bytes: ArraySlice<UInt8>) -> (scheme: ArraySlice<UInt8>, rest: ArraySlice<UInt8>)? {
        guard let colon = bytes.firstIndex(of: UInt8(ascii: ":")),
              bytes[colon...].starts(with: "://".utf8),
              let first = bytes.first, isLetter(first),
              bytes[..<colon].allSatisfy({ isLetter($0) || isDigit($0) || Array("+-.".utf8).contains($0) })
        else {
            return nil
        }
        return (bytes[..<colon], bytes[(colon + 3)...])
    }

    private static func target(_ bytes: ArraySlice<UInt8>) throws -> ConnectionTarget {
        do {
            return try ConnectionTarget(parsing: String(decoding: bytes, as: UTF8.self))
        } catch let error as ConnectionTargetError {
            throw Problem.target(error)
        }
    }

    // Decodes the `%` escapes of a folder; the result has to be UTF-8 with no control character, a NUL or a line break among them,
    // and fit the folder of a site.
    private static func decoded(_ bytes: ArraySlice<UInt8>) throws -> String {
        var decoded: [UInt8] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            guard bytes[index] == UInt8(ascii: "%") else {
                decoded.append(bytes[index])
                index += 1
                continue
            }
            guard index + 2 < bytes.endIndex, let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2]) else {
                throw Problem.pathInvalid
            }
            decoded.append(high << 4 | low)
            index += 3
        }
        let text = String(decoding: decoded, as: UTF8.self)
        guard text.utf8.elementsEqual(decoded), !text.unicodeScalars.contains(where: DisplayScalar.isControl) else {
            throw Problem.pathInvalid
        }
        // From the home directory only at the start, and on the decoded folder: `/%7E/x` is `~/x` too.
        let fromHome = decoded.elementsEqual("/~".utf8) || decoded.starts(with: "/~/".utf8)
        let folder = fromHome ? String(text.dropFirst()) : text
        guard folder.utf8.count <= SavedSite.maxFolderBytes else {
            throw Problem.pathInvalid
        }
        return folder
    }

    // What follows the first colon of an authority that is not inside the brackets of an IPv6 address, if it has one.
    private static func afterColon(_ authority: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
        var start = authority.startIndex
        if authority.first == UInt8(ascii: "[") {
            start = authority.firstIndex(of: UInt8(ascii: "]")) ?? authority.endIndex
        }
        return authority[start...].firstIndex(of: UInt8(ascii: ":")).map { authority[($0 + 1)...] }
    }

    // Refuses `user:password@host`: a colon before the last `@`. The colons of an IPv6 address come after it.
    private static func checkNoPassword(_ bytes: ArraySlice<UInt8>) throws {
        if let at = bytes.lastIndex(of: UInt8(ascii: "@")), bytes[..<at].contains(UInt8(ascii: ":")) {
            throw Problem.passwordInAddress
        }
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        if isDigit(byte) {
            return byte - UInt8(ascii: "0")
        }
        let lower = byte | 0x20
        guard (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(lower) else {
            return nil
        }
        return lower - UInt8(ascii: "a") + 10
    }

    private static func isBlank(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
    }
}
