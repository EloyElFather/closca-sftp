// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The closed list of options the configuration of `ssh` may set, and the rule each value has to pass.
///
/// What `ssh -G` writes for the place asked is compared with what it writes without any
/// configuration: only what the configuration changed counts. Of that, only the options of the
/// list are given to the real `ssh`, each one checked by its rule; the names of the rest are told.
/// A value that does not pass its rule is never fixed or cut: the connection is not tried.
enum BoundOptions {
    /// The options the configuration may set, in the order they are given to `ssh`; `stricthostkeychecking` changes
    /// the fixed list instead.
    static let keys = [
        "hostname", "user", "port",
        "identityfile", "certificatefile", "identitiesonly", "identityagent",
        "pubkeyauthentication", "passwordauthentication", "kbdinteractiveauthentication",
        "preferredauthentications", "numberofpasswordprompts",
        "ciphers", "macs", "kexalgorithms", "hostkeyalgorithms", "pubkeyacceptedalgorithms", "casignaturealgorithms",
        "compression", "addressfamily", "connecttimeout", "connectionattempts",
        "stricthostkeychecking", "hashknownhosts", "revokedhostkeys",
        "proxyjump", "proxycommand",
    ]

    /// The most bytes a value has.
    static let maxValueLength = 4096

    /// The most key files, or certificate files, the configuration gives.
    static let maxKeyFiles = 32

    // What `/etc/ssh/ssh_config.d/100-macos.conf` has ssh send, which a person without a configuration of their own gets.
    private static let variablesOfMacOS = [Array("LANG".utf8), Array("LC_*".utf8)]

    /// Returns what the real `ssh` is to connect to and with, from what `ssh -G` wrote with the configuration and without it.
    ///
    /// - Parameters:
    ///   - configured: The output of `ssh -G` for what was asked.
    ///   - baseline: The output of `ssh -F none -G` for the host it resolved to.
    ///   - request: What was asked: its key and its jump go in place of those of the configuration.
    /// - Throws: `ResolveError.outputMalformed` if a line that must be there once is not,
    ///   `invalidValue` if a value does not pass its rule, `proxyCommand` or `severalJumps`.
    static func bind(
        configured: [(key: String, value: [UInt8])],
        baseline: [(key: String, value: [UInt8])],
        request: ConnectionRequest
    ) throws -> ResolvedHost {
        let configured = Lines(configured)
        let baseline = Lines(baseline)

        let host = try single("hostname", in: configured)
        let user = try single("user", in: configured)
        let port = try single("port", in: configured)
        let account = try ServerAccount(
            user: try destination("user", user) { try ConnectionTarget(user: $0, host: "localhost", port: nil).user ?? "" },
            host: try destination("hostname", host) { try ConnectionTarget(user: nil, host: $0, port: nil).host },
            port: try destination("port", port) { try portNumber($0) }
        )
        // A user or a port the target left to ssh, which the configuration set to something else.
        let configurationChoseAccount = (request.target.user == nil && configured["user"] != baseline["user"])
            || (request.target.port == nil && configured["port"] != baseline["port"])

        var options: [BoundOption] = []
        var jump = request.jump
        var strictHostKeyChecking = false
        // Options of the list whose value is not applied: they are named like those out of it.
        var notApplied: Set<String> = []
        for key in keys.dropFirst(3) {
            if key == "identityfile", let path = request.identityFile {
                options.append(try siteKey(path))
                continue
            }
            if key == "certificatefile", request.identityFile != nil {
                // Only the key of the site is offered: a certificate of the configuration goes with another key.
                continue
            }
            if key == "identitiesonly", request.identityFile != nil {
                options.append(BoundOption(key: key, value: "yes"))
                continue
            }
            if key == "proxyjump", request.jump != nil {
                continue
            }
            let values = configured[key]
            guard values != baseline[key] else {
                continue
            }
            if key == "identityfile" || key == "certificatefile" {
                guard !values.isEmpty else {
                    throw ResolveError.outputMalformed
                }
                guard values.count <= maxKeyFiles else {
                    throw ResolveError.invalidValue(option: key)
                }
                for value in values {
                    let text = try checked(key, value)
                    guard !text.isEmpty else {
                        throw ResolveError.invalidValue(option: key)
                    }
                    options.append(BoundOption(key: key, value: text))
                }
                continue
            }
            if key == "proxycommand" {
                // `ssh -G` leaves the line out for `none`; the line itself is taken as it comes.
                guard values == [Array("none".utf8)] else {
                    throw ResolveError.proxyCommand
                }
                continue
            }
            guard values.count == 1 else {
                throw ResolveError.outputMalformed
            }
            let value = try checked(key, values[0])
            if key == "proxyjump" {
                jump = try jumpTarget(value)
                continue
            }
            if key == "stricthostkeychecking" {
                // `ssh -G` writes `true` for `yes`: only that is bound, in the place of asking. Any other value asks.
                if value == "true" {
                    strictHostKeyChecking = true
                } else {
                    notApplied.insert(key)
                }
                continue
            }
            guard passes(key, value) else {
                throw ResolveError.invalidValue(option: key)
            }
            options.append(BoundOption(key: key, value: passed(key, value, baseline: baseline)))
        }

        // `host` is the name asked, which is not an option: an alias always differs from the host it resolves to.
        let listed = Set(keys + ["host"])
        let unapplied = Set(configured.keys).union(baseline.keys).filter { key in
            guard !listed.contains(key), configured[key] != baseline[key] else {
                return false
            }
            // What macOS has ssh send for everybody is not named: no variable is sent in any case.
            return !(key == "sendenv" && configured[key] == variablesOfMacOS)
        }
        return ResolvedHost(
            account: account,
            options: options,
            jump: jump,
            unapplied: unapplied.union(notApplied).sorted(),
            configurationChoseAccount: configurationChoseAccount,
            strictHostKeyChecking: strictHostKeyChecking
        )
    }

    // MARK: - The rules

    // The value of a line that must be there once.
    private static func single(_ key: String, in lines: Lines) throws -> [UInt8] {
        let values = lines[key]
        guard values.count == 1 else {
            throw ResolveError.outputMalformed
        }
        return values[0]
    }

    // Checks a part of the destination with the rules of `ConnectionTarget`.
    private static func destination<Value>(_ key: String, _ bytes: [UInt8], _ make: (String) throws -> Value) throws -> Value {
        let text = try checked(key, bytes)
        do {
            return try make(text)
        } catch {
            throw ResolveError.invalidValue(option: key)
        }
    }

    // The rule every value passes: text, with no control character, and not too long.
    private static func checked(_ key: String, _ bytes: [UInt8]) throws -> String {
        let text = String(decoding: bytes, as: UTF8.self)
        // Bytes that are not UTF-8 come back changed from decoding.
        guard bytes.count <= maxValueLength,
              !bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }),
              text.utf8.elementsEqual(bytes)
        else {
            throw ResolveError.invalidValue(option: key)
        }
        return text
    }

    private static func portNumber(_ text: String) throws -> UInt16 {
        guard let port = number(text, in: 1...65535) else {
            throw ResolveError.invalidValue(option: "port")
        }
        return UInt16(port)
    }

    // A number written only with digits, within the range.
    private static func number(_ text: String, in range: ClosedRange<Int>) -> Int? {
        let digits = Array(text.utf8)
        // A few digits more than any range here: enough to refuse, and the sum cannot overflow.
        guard !digits.isEmpty, digits.count <= 9, digits.allSatisfy(isDigit) else {
            return nil
        }
        let value = digits.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
        return range.contains(value) ? value : nil
    }

    // The rule of each option that is given to ssh.
    private static func passes(_ key: String, _ value: String) -> Bool {
        switch key {
        case "identitiesonly", "compression", "passwordauthentication", "kbdinteractiveauthentication", "hashknownhosts":
            value == "yes" || value == "no"
        case "pubkeyauthentication":
            // What `ssh -G` writes: never `yes` or `no` for this one.
            ["true", "false", "unbound", "host-bound"].contains(value)
        case "identityagent":
            // Expanded already, as `revokedhostkeys`: a `${` left in it would be expanded again, and no way of writing it stops that.
            (value == "none" || value == "SSH_AUTH_SOCK" || value.hasPrefix("/") || value.hasPrefix("~/")) && !value.contains("${")
        case "revokedhostkeys":
            !value.isEmpty && !value.contains("${")
        case "ciphers", "macs", "kexalgorithms", "hostkeyalgorithms", "pubkeyacceptedalgorithms", "casignaturealgorithms":
            !value.isEmpty && value.utf8.allSatisfy { isLetter($0) || isDigit($0) || Array("@.-_+,".utf8).contains($0) }
        case "addressfamily":
            ["any", "inet", "inet6"].contains(value)
        case "connecttimeout":
            number(value, in: 0...3600) != nil
        case "connectionattempts":
            number(value, in: 1...100) != nil
        case "numberofpasswordprompts":
            number(value, in: 0...10) != nil
        case "preferredauthentications":
            value.split(separator: ",", omittingEmptySubsequences: false).allSatisfy { name in
                !name.isEmpty && name.utf8.allSatisfy { isLetter($0) || $0 == UInt8(ascii: "-") }
            }
        default:
            false
        }
    }

    // What is given to ssh for a value that passed its rule.
    private static func passed(_ key: String, _ value: String, baseline: Lines) -> String {
        switch key {
        case "hostkeyalgorithms":
            hostKeyAlgorithms(value, baseline: baseline["hostkeyalgorithms"])
        case "identityagent", "revokedhostkeys":
            // `ssh -G` writes them expanded, and ssh expands what it is given again (measured): a `%` goes doubled.
            value.replacingOccurrences(of: "%", with: "%%")
        default:
            value
        }
    }

    // The key of the site is a literal path: `ssh` would read a `%` in it as the start of a token, and a `${` as the
    // start of a variable, which no way of writing it stops.
    private static func siteKey(_ path: String) throws -> BoundOption {
        let text = try checked("identityfile", Array(path.utf8))
        guard !text.isEmpty, !text.contains("${") else {
            throw ResolveError.invalidValue(option: "identityfile")
        }
        return BoundOption(key: "identityfile", value: text.replacingOccurrences(of: "%", with: "%%"))
    }

    private static func jumpTarget(_ value: String) throws -> ConnectionTarget {
        guard !value.contains(",") else {
            throw ResolveError.severalJumps
        }
        do {
            return try ConnectionTarget(parsing: value)
        } catch {
            throw ResolveError.invalidValue(option: "proxyjump")
        }
    }

    // Written so that ssh keeps preferring the kind of key it already knows of the server, which it
    // does only when the option is not set or starts with `+` or `-`. Any other list goes whole, which
    // is also what ssh does reading that configuration.
    private static func hostKeyAlgorithms(_ value: String, baseline: [[UInt8]]) -> String {
        guard baseline.count == 1 else {
            return value
        }
        let baselineText = String(decoding: baseline[0], as: UTF8.self)
        let given = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let usual = baselineText.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        // Only what changed gets here, so the lists are not the same.
        // `+names` adds them at the end, as ssh does, and drops a name it already has.
        if Array(given.prefix(usual.count)) == usual {
            let added = given.dropFirst(usual.count)
            if Set(added).isDisjoint(with: usual), Set(added).count == added.count {
                return "+" + added.joined(separator: ",")
            }
        }
        // `-names` takes them out and keeps the order of the rest.
        if usual.filter(given.contains) == given {
            return "-" + usual.filter { !given.contains($0) }.joined(separator: ",")
        }
        return value
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
    }

    /// The lines of an output of `ssh -G`, by key.
    private struct Lines {
        private var byKey: [String: [[UInt8]]] = [:]

        init(_ pairs: [(key: String, value: [UInt8])]) {
            for pair in pairs {
                byKey[pair.key, default: []].append(pair.value)
            }
        }

        var keys: Dictionary<String, [[UInt8]]>.Keys {
            byKey.keys
        }

        subscript(key: String) -> [[UInt8]] {
            byKey[key] ?? []
        }
    }
}
