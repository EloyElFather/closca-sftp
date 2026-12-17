// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The files `ssh` looks up the keys of servers in: the app gives the usual ones, a test its own.
public struct KnownHostsFiles: Equatable, Sendable {
    /// The files of the person, where `ssh` saves a key the person accepted.
    public var user: [String]

    /// The files of the system, which `ssh` only reads.
    public var global: [String]

    /// Creates the list of files; an empty list is none.
    public init(user: [String], global: [String]) {
        self.user = user
        self.global = global
    }

    /// The files `ssh` uses when nothing says otherwise.
    public static let standard = KnownHostsFiles(
        user: ["~/.ssh/known_hosts", "~/.ssh/known_hosts2"],
        global: ["/etc/ssh/ssh_known_hosts", "/etc/ssh/ssh_known_hosts2"]
    )
}

/// The `ssh` command that carries an SFTP session.
///
/// `ssh` reads no configuration: what the configuration of the person says is read once
/// before (`SSHResolver`) and given here, checked, with what is turned off here in front.
public enum SSHCommand {
    /// The OpenSSH client that comes with macOS.
    public static let executableURL = URL(fileURLWithPath: "/usr/bin/ssh")

    /// The environment variable that tells the askpass helper where the application listens.
    public static let askpassSocketVariable = "SFTP_ASKPASS_SOCKET"

    /// The first argument of the helper in a role other than a question: one argument alone is always a question.
    public static let roleOption = "--role"

    /// The role of the helper that `ssh` runs with the key the server presented, as its `KnownHostsCommand`.
    public static let hostKeyRole = "hostkey"

    /// The role of the helper that the main `ssh` runs to reach the destination, and that becomes the `ssh` of the jump.
    public static let jumpRole = "jump"

    /// The environment variable that holds the path of the helper, for the command of a jump.
    public static let jumpHelperVariable = "SFTP_JUMP_HELPER"

    /// The command the main `ssh` has a shell run to reach the destination through a jump: always this text.
    ///
    /// No data goes through the shell: the helper asks the app for the arguments of the `ssh` of the jump.
    /// The shell puts the path in place of the variable between the quotes, so any path does.
    static let proxyCommand = #""$SFTP_JUMP_HELPER" --role jump"#

    // Each one is passed as `-o option`. The list is closed: a test compares it whole.
    // The command of a jump, `none` unless the connection goes through one, goes before `ProxyJump=none`: ssh takes
    // the first of the two kinds it reads, and an older one could leave out a command read after it.
    private static func optionsBeforeProxy(strictHostKeyChecking: Bool) -> [String] { [
        // No tunnels and no port forwardings.
        "ClearAllForwardings=yes", "Tunnel=no",
        // No commands taken from the configuration, on this Mac or on the server.
        "PermitLocalCommand=no", "RemoteCommand=none",
        // ssh stays in the foreground and keeps reading what is sent to it.
        "ForkAfterAuthentication=no", "StdinNull=no",
        // No shared connections of the user's, neither used nor created.
        "ControlMaster=no", "ControlPath=none", "ControlPersist=no",
        // ssh is allowed to ask.
        "BatchMode=no",
        // A new server is asked about, unless the configuration says to refuse it; a server whose key has changed is refused.
        "StrictHostKeyChecking=" + (strictHostKeyChecking ? "yes" : "ask"),
        // Either of these would accept a new server without asking.
        "VerifyHostKeyDNS=no", "NoHostAuthenticationForLocalhost=no",
        // No key is saved that the person has not been shown: a server can announce others once logged in.
        "UpdateHostKeys=no",
        // The Kerberos credentials of the user are not handed to the server.
        "GSSAPIDelegateCredentials=no",
    ] }

    private static let optionsAfterProxy = [
        // No jump made by ssh: the second ssh that makes it would not get these options. The app makes it.
        "ProxyJump=none",
        // A connection that has died is noticed within 45 seconds, instead of when TCP gives up.
        "ServerAliveInterval=15", "ServerAliveCountMax=3",
        // ssh always says why it failed.
        "LogLevel=INFO",
        // The question about a new server always has the same shape.
        "VisualHostKey=no", "FingerprintHash=sha256",
        // No byte of the stream is special.
        "EscapeChar=none",
        // The key of the person, once its passphrase is typed, is handed to no agent.
        "AddKeysToAgent=no",
        // The key of the server is looked up by the name given, and only by it.
        "CheckHostIP=no", "CanonicalizeHostname=no",
    ]

    /// Returns the arguments that make `ssh` connect to the resolved host and start its SFTP subsystem.
    ///
    /// `ssh` reads no configuration: it gets only the closed list, the helper to tell the key of the server to,
    /// the files of known hosts given, the options bound from the configuration and the account. Each option
    /// of the command line that comes first wins, so none bound from the configuration can undo one of the list.
    /// Through a jump, it reaches the destination through the helper, which becomes the `ssh` of the jump.
    public static func arguments(for resolved: ResolvedHost, knownHosts: KnownHostsFiles, askpassURL: URL) -> [String] {
        var arguments = bound(resolved, proxyCommand: resolved.jump == nil ? "none" : proxyCommand, knownHosts: knownHosts, askpassURL: askpassURL)
        let account = resolved.account
        // Nothing after the double dash is read as an option, whatever the host looks like.
        arguments += ["-l", account.user, "-p", String(account.port), "-s", "--", account.host, "sftp"]
        return arguments
    }

    /// Returns the arguments of the `ssh` that makes the jump: the same protections as the main one, what the bastion
    /// resolved to, and its input and output forwarded to the destination, whose host and port were already checked.
    public static func jumpArguments(bastion: ResolvedHost, destination: ServerAccount, knownHosts: KnownHostsFiles, askpassURL: URL) -> [String] {
        var jump = bound(bastion, proxyCommand: "none", knownHosts: knownHosts, askpassURL: askpassURL)
        let through = bastion.account
        // Between brackets whatever the host is, as ssh writes it for its own jumps: an IPv6 address stays whole.
        jump += ["-l", through.user, "-p", String(through.port), "-W", "[\(destination.host)]:\(destination.port)", "--", through.host]
        return jump
    }

    // Everything before the account: no configuration, the closed list, the helper, the known hosts and what was bound.
    private static func bound(_ resolved: ResolvedHost, proxyCommand: String, knownHosts: KnownHostsFiles, askpassURL: URL) -> [String] {
        // No configuration, no agent forwarding, no X11 forwarding and no terminal.
        var arguments = ["-F", "none", "-a", "-x", "-T"]
        let before = optionsBeforeProxy(strictHostKeyChecking: resolved.strictHostKeyChecking)
        for option in before + ["ProxyCommand=" + proxyCommand] + optionsAfterProxy {
            arguments += ["-o", option]
        }
        // The helper writes nothing, so it decides no key: it tells the application which one the server presented.
        arguments += ["-o", "KnownHostsCommand=" + hostKeyCommand(askpassURL)]
        arguments += ["-o", "UserKnownHostsFile=" + files(knownHosts.user, expandsTokens: true)]
        arguments += ["-o", "GlobalKnownHostsFile=" + files(knownHosts.global, expandsTokens: false)]
        for option in resolved.options {
            arguments += ["-o", option.key + "=" + quoted(option.value)]
        }
        return arguments
    }

    /// Returns the command `ssh` runs with the name of the server, the type of its key and its fingerprint.
    ///
    /// The program goes written out, between quotes: `ssh` expands neither a variable nor a `%` in it (measured),
    /// and runs it without a shell, each argument whole.
    static func hostKeyCommand(_ askpassURL: URL) -> String {
        [quoted(askpassURL.path), roleOption, hostKeyRole, "%H", "%t", "%f"].joined(separator: " ")
    }

    /// Returns the value between double quotes, with `\` and `"` escaped, as `ssh` reads it back from a `-o`.
    static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // Literal paths: ssh reads a `%` in a file of user known hosts as the start of a token (measured), not in a global one.
    private static func files(_ paths: [String], expandsTokens: Bool) -> String {
        guard !paths.isEmpty else {
            return "none"
        }
        return paths
            .map { quoted(expandsTokens ? $0.replacingOccurrences(of: "%", with: "%%") : $0) }
            .joined(separator: " ")
    }
}
