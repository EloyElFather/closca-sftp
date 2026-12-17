// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// What a person asks to connect to: the target chosen, and what a saved site sets on its own.
public struct ConnectionRequest: Equatable, Sendable {
    /// Where to connect, as chosen: a host, an alias of the `ssh` configuration or a typed place.
    public var target: ConnectionTarget

    /// The key of the site, as a literal path of this Mac, or `nil` to leave the keys to the configuration.
    public var identityFile: String?

    /// The server of the site to go through on the way, or `nil` for none.
    public var jump: ConnectionTarget?

    /// Creates a request.
    public init(target: ConnectionTarget, identityFile: String? = nil, jump: ConnectionTarget? = nil) {
        self.target = target
        self.identityFile = identityFile
        self.jump = jump
    }
}

/// An option of the closed list, checked against its rule, to be given to `ssh` as `-o key="value"`.
public struct BoundOption: Equatable, Sendable {
    /// The name of the option, as `ssh -G` writes it.
    public let key: String

    /// The value, as `ssh` reads it back from between double quotes.
    public let value: String
}

/// What `ssh` will connect to and with which options, once the configuration has been read and checked.
///
/// It is all the real `ssh` gets: that one reads no configuration, so what the app says it does is what `ssh` does.
public struct ResolvedHost: Equatable, Sendable {
    /// The user, host and port `ssh` is given.
    public let account: ServerAccount

    /// The options the configuration changed that passed their rules, in the order of the closed list.
    public let options: [BoundOption]

    /// The server to go through on the way: that of the site, or that of the configuration.
    public let jump: ConnectionTarget?

    /// The names of the options the configuration changed that are not applied, sorted and without repeats.
    public let unapplied: [String]

    /// Whether the configuration chose a user or a port the target left to `ssh`.
    let configurationChoseAccount: Bool

    /// Whether `ssh` refuses a server whose key it does not know, without asking: the configuration says
    /// `StrictHostKeyChecking yes`. Otherwise it asks, whatever the configuration says.
    let strictHostKeyChecking: Bool

    init(
        account: ServerAccount,
        options: [BoundOption],
        jump: ConnectionTarget?,
        unapplied: [String],
        configurationChoseAccount: Bool,
        strictHostKeyChecking: Bool = false
    ) {
        self.account = account
        self.options = options
        self.jump = jump
        self.unapplied = unapplied
        self.configurationChoseAccount = configurationChoseAccount
        self.strictHostKeyChecking = strictHostKeyChecking
    }

    /// Tells whether `ssh` asks again for a password the server refused: it tries three times unless the configuration
    /// sets `NumberOfPasswordPrompts`, and only with two or more is a saved password that fails seen.
    var asksPasswordAgain: Bool {
        guard let prompts = options.first(where: { $0.key == "numberofpasswordprompts" }) else {
            return true
        }
        return (Int(prompts.value) ?? 0) >= 2
    }

    /// Tells whether `ssh` goes to another account than the target says: another host, or a user or port it did not choose.
    public func differs(from target: ConnectionTarget) -> Bool {
        // `ssh -G` writes the host in lowercase.
        account.host.lowercased() != target.host.lowercased()
            || target.user.map { $0 != account.user } ?? false
            || target.port.map { $0 != account.port } ?? false
            || configurationChoseAccount
    }
}

/// Why the configuration of `ssh` gives nothing to connect with. None of them carries a value it refused.
public enum ResolveError: Error, Equatable, Sendable {
    /// `ssh -G` failed, which a configuration with an error does: the lines it wrote say where.
    case sshFailed(lines: [[UInt8]])

    /// `ssh -G` wrote more than is ever read.
    case outputTooLarge

    /// What `ssh -G` wrote does not have its shape.
    case outputMalformed

    /// A value the configuration sets does not pass the rule of its option.
    case invalidValue(option: String)

    /// The configuration sets a `ProxyCommand`, which would run a command of its own.
    case proxyCommand

    /// The configuration asks for more than one jump, or the jump needs a jump of its own.
    case severalJumps

    /// What the configuration gives the jump makes its command longer than one message to the helper can carry.
    case jumpTooLong

    /// The connection was given up while the configuration was being read.
    case cancelled
}
