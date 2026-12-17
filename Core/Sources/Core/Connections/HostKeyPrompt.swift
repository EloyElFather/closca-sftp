// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// What `ssh` says when it asks whether to trust the key of a server it does not know.
///
/// Every line of the question is in one of the fields: what is shown to the person
/// is what `ssh` wrote, with nothing left out.
public struct HostKeyPrompt: Equatable, Sendable {
    /// The server as `ssh` names it, or `nil` if the first line is not the usual one.
    public let host: [UInt8]?

    /// The kind of key, such as `ED25519`.
    public let keyType: [UInt8]

    /// The fingerprint of the key: `SHA256:` and 43 characters of base64.
    public let fingerprint: [UInt8]

    /// The lines that the other fields do not already tell, as `ssh` wrote them.
    public let otherLines: [[UInt8]]

    /// The server as `ssh` names it, said once: `ssh` names a server it was given by its address as `X (X)`,
    /// and one it reaches through a jump as `X (<no hostip for proxy command>)` (measured).
    public var hostNamedOnce: [UInt8]? {
        host.map { host in
            if host.count > Self.noAddress.count, host.suffix(Self.noAddress.count).elementsEqual(Self.noAddress) {
                return Array(host.dropLast(Self.noAddress.count))
            }
            let name = host.prefix(max(0, (host.count - 3) / 2))
            guard !name.isEmpty, host.elementsEqual(name + Array(" (".utf8) + name + Array(")".utf8)) else {
                return host
            }
            return Array(name)
        }
    }

    // What ssh writes in the place of the address of a server it reaches through a command of its own.
    private static let noAddress = Array(" (<no hostip for proxy command>)".utf8)
}

extension HostKeyPrompt {
    private static let lineFeed = UInt8(ascii: "\n")
    private static let period = UInt8(ascii: ".")
    private static let choices = Array("(yes/no/[fingerprint])? ".utf8)
    private static let question = Array("Are you sure you want to continue connecting (yes/no/[fingerprint])? ".utf8)
    private static let hostPrefix = Array("The authenticity of host '".utf8)
    private static let hostSuffix = Array("' can't be established".utf8)
    private static let fingerprintMarker = Array(" key fingerprint is".utf8)
    private static let hashName = Array("SHA256:".utf8)
    private static let hashLength = 43

    /// Reads the question about a new host key, or returns `nil` if the text is not one.
    ///
    /// The text has to offer the fingerprint as an answer and to have exactly one
    /// fingerprint, on a line of its own.
    init?(text: [UInt8]) {
        guard text.count >= Self.choices.count, text.suffix(Self.choices.count).elementsEqual(Self.choices) else {
            return nil
        }
        let lines = text.split(separator: Self.lineFeed, omittingEmptySubsequences: false).map(Array.init)

        let keys = lines.indices.compactMap { index in
            Self.key(in: lines[index]).map { (index: index, key: $0) }
        }
        guard keys.count == 1, let found = keys.first else {
            return nil
        }

        var host: [UInt8]?
        var otherLines: [[UInt8]] = []
        for (index, line) in lines.enumerated() {
            if index == found.index {
                continue
            }
            if index == lines.startIndex, let name = Self.host(in: line) {
                host = name
                continue
            }
            if index == lines.endIndex - 1, line == Self.question {
                continue
            }
            otherLines.append(line)
        }

        self.host = host
        self.keyType = found.key.type
        self.fingerprint = found.key.fingerprint
        self.otherLines = otherLines
    }

    // The line is `<TYPE> key fingerprint is: SHA256:<43 characters>`. Older versions
    // of ssh wrote it without the colon and with a final period.
    private static func key(in line: [UInt8]) -> (type: [UInt8], fingerprint: [UInt8])? {
        guard let space = line.firstIndex(of: UInt8(ascii: " ")) else {
            return nil
        }
        let type = line[..<space]
        var rest = line[space...]
        guard !type.isEmpty, type.allSatisfy(isKeyTypeCharacter), rest.starts(with: fingerprintMarker) else {
            return nil
        }
        rest = rest.dropFirst(fingerprintMarker.count)
        if rest.first == UInt8(ascii: ":") {
            rest = rest.dropFirst()
        }
        guard rest.first == UInt8(ascii: " ") else {
            return nil
        }
        rest = rest.dropFirst()
        if rest.last == period {
            rest = rest.dropLast()
        }
        guard rest.count == hashName.count + hashLength,
              rest.starts(with: hashName),
              rest.dropFirst(hashName.count).allSatisfy(isBase64Character)
        else {
            return nil
        }
        return (Array(type), Array(rest))
    }

    // The line is `The authenticity of host '<host>' can't be established.`,
    // without the period when ssh goes on with the sentence on the next line.
    private static func host(in line: [UInt8]) -> [UInt8]? {
        guard line.starts(with: hostPrefix) else {
            return nil
        }
        var rest = line.dropFirst(hostPrefix.count)
        if rest.last == period {
            rest = rest.dropLast()
        }
        guard rest.count > hostSuffix.count, rest.suffix(hostSuffix.count).elementsEqual(hostSuffix) else {
            return nil
        }
        return Array(rest.dropLast(hostSuffix.count))
    }

    private static func isKeyTypeCharacter(_ byte: UInt8) -> Bool {
        isLetterOrDigit(byte) || byte == UInt8(ascii: "-")
    }

    private static func isBase64Character(_ byte: UInt8) -> Bool {
        isLetterOrDigit(byte) || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "/")
    }

    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
    }
}
