// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// A real `sshd` for a test to connect to with the real `ssh`.
///
/// It runs as this user, listens on 127.0.0.1 only and keeps everything in a folder of
/// its own, which `stop()` removes. The keys are made for the test, and neither the
/// server nor the `ssh` that connects to it reads or writes the configuration, the keys,
/// the agent or the known hosts of the person.
final class TemporarySSHD {
    /// How the server lets this user in.
    enum Login {
        /// With a key that needs no passphrase.
        case key

        /// With a key that needs `passphrase`.
        case lockedKey

        /// In no way: the only key `ssh` has is not one the server accepts.
        case refusedKey

        /// With a password, and no password is the right one.
        case password
    }

    /// The passphrase of the key of a `lockedKey` login.
    static let passphrase = "trial-passphrase"

    /// Tells whether this Mac has the programs this needs.
    static let isAvailable = [sshd, ssh, keygen].allSatisfy { FileManager.default.isExecutableFile(atPath: $0) }

    /// The port the server listens on.
    private(set) var port: UInt16 = 0

    /// A script to launch in the place of `ssh`: the real one, with the configuration of this test only.
    ///
    /// The app reads the configuration with it (`-G`) and then launches it with `-F none`, which
    /// wins over the `-F` of the script. Whatever the app gives, the script puts the known hosts of
    /// the test first, and with `-o` the first one wins: no test can reach those of the person.
    let sshProgram: URL

    /// The configuration of `ssh` this server goes with.
    var configFile: String {
        path("ssh_config")
    }

    /// The key this user logs in with.
    var identityFile: String {
        path("id")
    }

    /// The files of known hosts of the test.
    var knownHostsFiles: KnownHostsFiles {
        KnownHostsFiles(user: [path("known_hosts")], global: ["/dev/null"])
    }

    private static let sshd = "/usr/sbin/sshd"
    private static let ssh = "/usr/bin/ssh"
    private static let keygen = "/usr/bin/ssh-keygen"
    private static let hostKeys = ["host_a", "host_b"]

    private let folder: URL
    private let subsystem: Bool
    private let login: Login
    private let hasSecondHostKey: Bool
    private let trustsSecondKeyOnly: Bool
    private var hostKey = hostKeys[0]
    // Left out for a server too old to know the option.
    private var disablesPenalties = true
    private let penalties: String?
    private let banner: [String]?
    private var process: Process?

    /// Makes the keys and starts the server.
    ///
    /// - Parameters:
    ///   - subsystem: Whether the server offers SFTP.
    ///   - login: How the server lets this user in.
    ///   - trusted: Whether the key of the server is already among the known hosts of the test.
    ///   - secondHostKey: Whether the server has a second key, of another kind, which nobody has been shown.
    ///   - trustsSecondKeyOnly: Whether the known hosts hold the second key, the one ssh does not prefer, and not the first.
    ///   - penalties: The `PerSourcePenalties` of the server; without them, it penalises nobody.
    ///   - banner: The lines the server sends before the login, which `ssh` writes to its error output.
    /// - Throws: `TemporarySSHDError` if a key cannot be made or the server does not start.
    init(
        subsystem: Bool = true,
        login: Login = .key,
        trusted: Bool = true,
        secondHostKey: Bool = false,
        trustsSecondKeyOnly: Bool = false,
        penalties: String? = nil,
        banner: [String]? = nil
    ) throws {
        self.subsystem = subsystem
        self.penalties = penalties
        self.banner = banner
        self.login = login
        hasSecondHostKey = secondHostKey || trustsSecondKeyOnly
        self.trustsSecondKeyOnly = trustsSecondKeyOnly
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshd-\(UUID().uuidString.prefix(8))")
        sshProgram = folder.appendingPathComponent("ssh")
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            try makeKeys()
            try startOnFreePort()
            try writeClientFiles(trusted: trusted)
        } catch {
            stop()
            throw error
        }
    }

    /// Where `ssh` is told to connect: this server, as the user who runs the tests.
    var target: ConnectionTarget {
        get throws {
            try ConnectionTarget(parsing: "127.0.0.1:\(port)")
        }
    }

    /// The fingerprint of the key the server has now, as `ssh` shows it.
    var fingerprint: String {
        get throws {
            try fingerprint(of: hostKey)
        }
    }

    /// The fingerprint of the second key of the server, the one of another kind, as `ssh` shows it.
    var secondFingerprint: String {
        get throws {
            try fingerprint(of: "host_second")
        }
    }

    private func fingerprint(of key: String) throws -> String {
        // The line is "256 SHA256:... comment (ED25519)".
        let line = try Self.run(Self.keygen, ["-l", "-E", "sha256", "-f", path(key + ".pub")])
        return try line.split(separator: " ").dropFirst().first.map(String.init)
            .orThrow(TemporarySSHDError.failed("no fingerprint in: \(line)"))
    }

    /// The lines `ssh` has saved about servers it trusts, or none if it has saved nothing.
    var knownHosts: [String] {
        lines(of: "known_hosts")
    }

    /// The lines the server has logged.
    var log: [String] {
        lines(of: "sshd.log")
    }

    /// The identifier of the last main `ssh` launched with `sshProgram`, or `nil` if none was.
    var sshIdentifier: Int32? {
        lines(of: "ssh.pid").first.flatMap { Int32($0) }
    }

    /// The identifier of the last `ssh` of a jump launched with `sshProgram`, or `nil` if none was.
    var jumpIdentifier: Int32? {
        lines(of: "jump.pid").first.flatMap { Int32($0) }
    }

    /// The line of `known_hosts` for the key this server has now.
    var hostLine: String {
        get throws {
            // "ssh-ed25519 AAAA... comment": the known hosts take the first two words.
            let key = try lines(of: hostKey + ".pub").first.orThrow(TemporarySSHDError.failed("no public key"))
            return "[127.0.0.1]:\(port) " + key.split(separator: " ").prefix(2).joined(separator: " ")
        }
    }

    /// Adds the key of another server to the known hosts of this one, which its `sshProgram` uses for every server.
    ///
    /// - Throws: `TemporarySSHDError` if the key cannot be read, or the error of writing the file.
    func trust(_ other: TemporarySSHD) throws {
        try write(knownHosts + [try other.hostLine], to: "known_hosts")
    }

    /// Lets in, too, the user of another server with the key it logs in with.
    ///
    /// - Throws: The error of reading or writing a file.
    func accept(keyOf other: TemporarySSHD) throws {
        let key = try String(contentsOfFile: other.identityFile + ".pub", encoding: .utf8)
        try write(lines(of: "authorized_keys") + [key.trimmingCharacters(in: .whitespacesAndNewlines)], to: "authorized_keys")
    }

    /// The socket the last `ssh` launched with `sshProgram` was told to ask its questions at, or `nil` if none was.
    var askpassSocket: String? {
        lines(of: "ssh.socket").first
    }

    /// Records an issue in the running test if `sshProgram` was ever given a path in the home of the account.
    func checkLaunches() {
        HomePaths.check(lines(of: "ssh.launches"), launchedBy: "The ssh of the temporary sshd")
    }

    /// Restarts the server on the same port with another key, as a server that is not the same one would have.
    ///
    /// - Throws: `TemporarySSHDError` if the server does not start again.
    func replaceHostKey() throws {
        end()
        hostKey = Self.hostKeys[1]
        try start()
    }

    /// Ends the server and removes everything it kept, after checking how `ssh` was launched when asked to.
    func stop(checkingLaunches: Bool = true) {
        if checkingLaunches {
            checkLaunches()
        }
        end()
        try? FileManager.default.removeItem(at: folder)
    }

    private func path(_ name: String) -> String {
        folder.appendingPathComponent(name).path
    }

    private func lines(of name: String) -> [String] {
        guard let contents = try? Data(contentsOf: folder.appendingPathComponent(name)) else {
            return []
        }
        return String(decoding: contents, as: UTF8.self)
            .components(separatedBy: "\n")
            .map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
            .filter { !$0.isEmpty }
    }

    private func makeKeys() throws {
        for name in Self.hostKeys + ["id", "id_other"] {
            let passphrase = name == "id" && login == .lockedKey ? Self.passphrase : ""
            _ = try Self.run(Self.keygen, ["-q", "-t", "ed25519", "-N", passphrase, "-C", "trial", "-f", path(name)])
        }
        if hasSecondHostKey {
            _ = try Self.run(Self.keygen, ["-q", "-t", "ecdsa", "-N", "", "-C", "trial", "-f", path("host_second")])
        }
        // The server accepts the other key when it is to refuse the one ssh has.
        let accepted = login == .refusedKey ? "id_other.pub" : "id.pub"
        try FileManager.default.copyItem(atPath: path(accepted), toPath: path("authorized_keys"))
    }

    private func writeClientFiles(trusted: Bool) throws {
        var configuration = [
            "Host *",
            "  UserKnownHostsFile \(path("known_hosts"))",
            "  GlobalKnownHostsFile /dev/null",
            "  IdentityAgent none",
            "  IdentitiesOnly yes",
        ]
        if hasSecondHostKey {
            // What ssh does by itself for a person who keeps the known hosts in the usual file.
            configuration.append("  UpdateHostKeys yes")
        }
        if login == .password {
            configuration += ["  PubkeyAuthentication no", "  PreferredAuthentications password"]
        } else {
            configuration.append("  IdentityFile \(path("id"))")
        }
        try write(configuration, to: "ssh_config")

        if trusted {
            // "ssh-ed25519 AAAA... comment": the known hosts take the first two words.
            let trustedKey = trustsSecondKeyOnly ? "host_second" : hostKey
            let key = lines(of: trustedKey + ".pub").first?.split(separator: " ").prefix(2).joined(separator: " ") ?? ""
            try write(["[127.0.0.1]:\(port) \(key)"], to: "known_hosts")
        }

        // exec, so that the process the test launched is ssh itself: its helper has to be a child of it.
        let ssh = [
            Self.ssh, "-F", FakeSSH.quoted(path("ssh_config")),
            "-o", FakeSSH.quoted("UserKnownHostsFile=" + SSHCommand.quoted(path("known_hosts"))),
            "-o", "GlobalKnownHostsFile=/dev/null",
        ].joined(separator: " ")
        try write([
            "#!/bin/sh",
            "case \" $* \" in *\" -G \"*) exec \(ssh) \"$@\";; esac",
            "printf '%s\\n' \"$@\" >> \(FakeSSH.quoted(path("ssh.launches")))",
            "case \" $* \" in *\" -W \"*) echo $$ > \(FakeSSH.quoted(path("jump.pid"))); exec \(ssh) \"$@\";; esac",
            "echo $$ > \(FakeSSH.quoted(path("ssh.pid")))",
            "printf '%s\\n' \"$SFTP_ASKPASS_SOCKET\" > \(FakeSSH.quoted(path("ssh.socket")))",
            "exec \(ssh) \"$@\"",
        ], to: "ssh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sshProgram.path)
    }

    private func write(_ lines: [String], to name: String) throws {
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: folder.appendingPathComponent(name))
    }

    private func startOnFreePort() throws {
        var lastError: any Error = TemporarySSHDError.failed("no port was tried")
        for _ in 0..<5 {
            do {
                port = try Self.freePort()
                try start()
                return
            } catch {
                // Somebody else may have taken the port in between: another one is tried.
                lastError = error
            }
        }
        throw lastError
    }

    private func start() throws {
        do {
            try launch()
        } catch where penalties == nil && disablesPenalties && log.contains(where: { $0.contains("PerSourcePenalties") }) {
            disablesPenalties = false
            try launch()
        }
    }

    private func launch() throws {
        var configuration = [
            "ListenAddress 127.0.0.1",
            "Port \(port)",
            "HostKey \(path(hostKey))",
        ] + (hasSecondHostKey ? ["HostKey \(path("host_second"))"] : []) + [
            "PidFile none",
            "AuthorizedKeysFile \(path("authorized_keys"))",
            "StrictModes no",
            "UsePAM no",
            "PasswordAuthentication \(login == .password ? "yes" : "no")",
            "KbdInteractiveAuthentication no",
        ]
        if subsystem {
            // Inside the server itself, so that no shell of the person runs its startup files.
            configuration.append("Subsystem sftp internal-sftp")
        }
        if let banner {
            try write(banner, to: "banner")
            configuration.append("Banner \(path("banner"))")
        }
        if let penalties {
            configuration.append("PerSourcePenalties \(penalties)")
        } else if disablesPenalties {
            // A server refuses for a while an address that keeps failing to log in, which
            // is what many of these tests do from the same address.
            configuration.append("PerSourcePenalties no")
        }
        try write(configuration, to: "sshd_config")

        let logURL = folder.appendingPathComponent("sshd.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            try Data().write(to: logURL)
        }
        let logFile = try FileHandle(forWritingTo: logURL)
        defer { try? logFile.close() }
        try logFile.seekToEnd()
        let linesBefore = log.count

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.sshd)
        process.arguments = ["-D", "-e", "-f", path("sshd_config")]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = logFile
        try process.run()
        self.process = process

        let listening = "Server listening on 127.0.0.1 port \(port)."
        let started = waitUntil { !process.isRunning || log.dropFirst(linesBefore).contains(listening) }
        guard started, process.isRunning else {
            end()
            throw TemporarySSHDError.failed("sshd did not start: \(log.dropFirst(linesBefore).joined(separator: " | "))")
        }
    }

    private func end() {
        guard let process else {
            return
        }
        self.process = nil
        if process.isRunning {
            process.terminate()
        }
        process.waitUntilExit()
    }

    /// Opens a connection to the server and closes it before saying anything, as a scanner does.
    ///
    /// - Throws: `TemporarySSHDError` if the connection cannot be made.
    func knock() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw TemporarySSHDError.failed("socket: \(errno)")
        }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            throw TemporarySSHDError.failed("connect: \(errno)")
        }
    }

    // Asks the system for a port nobody uses, and lets go of it for the server to take.
    private static func freePort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw TemporarySSHDError.failed("socket: \(errno)")
        }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(descriptor, generic, length) == 0 ? getsockname(descriptor, generic, &length) : -1
            }
        }
        guard result == 0 else {
            throw TemporarySSHDError.failed("bind: \(errno)")
        }
        return UInt16(bigEndian: address.sin_port)
    }

    // Runs a tool to its end and returns what it wrote.
    private static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let outcome = try Launched(URL(fileURLWithPath: tool), arguments, environment: [:]).finish()
        guard outcome.status == 0 else {
            throw TemporarySSHDError.failed("\(tool) failed: \(String(decoding: outcome.errors, as: UTF8.self))")
        }
        return outcome.text
    }
}

/// Why there is no temporary server.
enum TemporarySSHDError: Error {
    case failed(String)
}

private extension Optional {
    func orThrow(_ error: @autoclosure () -> any Error) throws -> Wrapped {
        guard let self else {
            throw error()
        }
        return self
    }
}
