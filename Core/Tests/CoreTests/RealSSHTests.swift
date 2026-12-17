// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Real ssh against a temporary sshd", .enabled(if: TemporarySSHD.isAvailable), .timeLimit(.minutes(1)), .onOwnThreads)
struct RealSSHTests {
    // What the connector asked the application.
    private final class Recorder: Sendable {
        private let seen = OSAllocatedUnfairLock<[PromptRequest]>(initialState: [])

        func add(_ request: PromptRequest) {
            seen.withLock { $0.append(request) }
        }

        var requests: [PromptRequest] {
            seen.withLock { $0 }
        }

        var prompts: [SSHPrompt] {
            requests.map(\.prompt)
        }
    }

    // A session is used by one thread at a time: the thread that connects hands it to the test.
    private final class Attempt: @unchecked Sendable {
        let result: Result<SFTPSession, any Error>

        init(_ result: Result<SFTPSession, any Error>) {
            self.result = result
        }
    }

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static let wrong = PromptReply.text(bytes("not-the-right-one"))

    // Connects on a thread of its own, so that a connection that never ends makes the test fail instead of hang.
    private func connect(
        to server: TemporarySSHD,
        request: ConnectionRequest? = nil,
        askpassURL: URL? = nil,
        configFile: String? = nil,
        secretStore: (any SecretStore)? = nil,
        canSendUnasked: Bool? = nil,
        recorder: Recorder = Recorder(),
        cancellation: ConnectionCancellation = ConnectionCancellation(),
        reply: @escaping @Sendable (PromptRequest) -> PromptReply = { _ in .cancel }
    ) throws -> Result<SFTPSession, any Error> {
        let connector = SSHConnector(
            askpassURL: try askpassURL ?? builtProduct("sftp-askpass"),
            sshURL: server.sshProgram,
            configFile: configFile,
            knownHosts: server.knownHostsFiles,
            helperRequirement: nil,
            secretStore: secretStore,
            canSendUnasked: canSendUnasked,
            onPrompt: { request in
                recorder.add(request)
                return reply(request)
            },
            onErrorLine: { _ in }
        )
        let request = try request ?? ConnectionRequest(target: try server.target)
        let attempt = Latch<Attempt>()
        Thread.detachNewThread {
            attempt.set(Attempt(Result { try connector.connect(to: request, cancellation: cancellation) }))
        }
        return try #require(attempt.wait(until: Date().addingTimeInterval(30)), "the connection never ended").result
    }

    private func failure(of result: Result<SFTPSession, any Error>) throws -> ConnectionError {
        var thrown: (any Error)?
        switch result {
        case .success(let session):
            session.close()
        case .failure(let error):
            thrown = error
        }
        return try #require(thrown as? ConnectionError, "not a connection error: \(String(describing: thrown))")
    }

    // Waits for the server to log that the connection is over, and returns how many passwords it refused in it.
    private func refusedPasswords(by server: TemporarySSHD) throws -> Int {
        try #require(
            waitUntil { server.log.contains { $0.hasPrefix("Connection closed by") } },
            "the server never logged the end of the connection: \(server.log)"
        )
        return server.log.filter { $0.hasPrefix("Failed password") }.count
    }

    @Test("Asks about a new server with its real fingerprint, and remembers the server")
    func asksAboutNewServer() throws {
        let server = try TemporarySSHD(trusted: false)
        defer { server.stop() }
        let first = Recorder()
        let second = Recorder()

        let session = try connect(to: server, recorder: first) { _ in .accept }.get()
        let home = try session.realPath(Self.bytes("."))
        session.close()
        try connect(to: server, recorder: second).get().close()

        guard case .newHostKey(let hostKey) = first.prompts.first else {
            Issue.record("not a question about a new server: \(first.prompts)")
            return
        }
        #expect(first.requests.count == 1)
        #expect(hostKey.fingerprint == Self.bytes(try server.fingerprint))
        #expect(hostKey.fingerprint.count == "SHA256:".count + 43)
        #expect(hostKey.keyType == Self.bytes("ED25519"))
        // As ssh names it: by the name it was given and by its address, which here are the same.
        #expect(hostKey.host == Self.bytes("[127.0.0.1]:\(server.port) ([127.0.0.1]:\(server.port))"))
        #expect(home.first == UInt8(ascii: "/"))
        #expect(server.knownHosts.count == 1)
        #expect(second.requests.isEmpty)
    }

    @Test("Stores nothing when the person does not trust the server")
    func storesNothingWhenRefused() throws {
        let server = try TemporarySSHD(trusted: false)
        defer { server.stop() }
        let recorder = Recorder()

        let error = try failure(of: connect(to: server, recorder: recorder) { _ in .decline })

        #expect(error.reason == .hostKeyRejected)
        #expect(recorder.requests.count == 1)
        #expect(server.knownHosts.isEmpty)
    }

    @Test("Saves no key of the server that the person has not been shown")
    func savesNoKeyNobodyWasShown() throws {
        let server = try TemporarySSHD(secondHostKey: true)
        defer { server.stop() }
        let known = server.knownHosts

        let session = try connect(to: server).get()
        defer { session.close() }
        #expect(try session.realPath(Self.bytes(".")).first == UInt8(ascii: "/"))

        // ssh would save the other key a moment after logging in.
        #expect(!waitUntil(seconds: 1) { server.knownHosts != known })
        #expect(known.count == 1)
    }

    @Test("Refuses a server whose key has changed, without asking")
    func refusesChangedKey() throws {
        let server = try TemporarySSHD(trusted: false)
        defer { server.stop() }
        try connect(to: server) { _ in .accept }.get().close()
        let known = server.knownHosts
        let recorder = Recorder()

        try server.replaceHostKey()
        let error = try failure(of: connect(to: server, recorder: recorder) { _ in .accept })

        #expect(error.reason == .hostKeyChanged)
        #expect(error.exit == .exited(255))
        #expect(recorder.requests.isEmpty)
        #expect(server.knownHosts == known)
    }

    @Test("Recognizes the question ssh repeats when it is not answered with the fingerprint")
    func recognizesRepeatedHostKeyQuestion() throws {
        let server = try TemporarySSHD(trusted: false)
        defer { server.stop() }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("askpass-script-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Answers the first question with a fingerprint that is not the one of the server, and fails at the second.
        let script = """
            #!/bin/sh
            n=$(($(cat "$HERE/count" 2>/dev/null || echo 0) + 1))
            echo "$n" > "$HERE/count"
            printf '%s' "$1" > "$HERE/question.$n"
            [ "$n" = 1 ] || exit 1
            echo SHA256:\(String(repeating: "A", count: 43))

            """
        let askpass = folder.appendingPathComponent("askpass")
        try Data(script.utf8).write(to: askpass)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpass.path)

        let resolved = try SSHResolver(sshURL: server.sshProgram, environment: SSHEnvironment.base(agentSocket: nil))
            .resolve(ConnectionRequest(target: try server.target), cancellation: ConnectionCancellation())
        // No program to tell the key to: ssh goes on without it, and the script sees only the questions.
        let arguments = SSHCommand.arguments(
            for: resolved,
            knownHosts: server.knownHostsFiles,
            askpassURL: folder.appendingPathComponent("absent")
        )
        let outcome = try Launched(server.sshProgram, arguments, environment: [
            "PATH": "/usr/bin:/bin",
            "SSH_ASKPASS": askpass.path,
            "SSH_ASKPASS_REQUIRE": "force",
            "HERE": folder.path,
        ]).finish()
        let questions = try (1...2).map { try Array(Data(contentsOf: folder.appendingPathComponent("question.\($0)"))) }

        #expect(outcome.status == 255)
        guard case .newHostKey = SSHPrompt(text: questions[0], hint: []) else {
            Issue.record("not a question about a new server: \(String(decoding: questions[0], as: UTF8.self))")
            return
        }
        #expect(SSHPrompt(text: questions[1], hint: []) == .hostKeyNotAccepted)
        #expect(server.knownHosts.isEmpty)
    }

    @Test("Asks for the passphrase of a key, and connects with it")
    func asksForPassphrase() throws {
        let server = try TemporarySSHD(login: .lockedKey)
        defer { server.stop() }
        let recorder = Recorder()

        let session = try connect(to: server, recorder: recorder) { _ in
            .text(Self.bytes(TemporarySSHD.passphrase))
        }.get()
        defer { session.close() }

        guard case .passphrase(let keyPath) = recorder.prompts.first else {
            Issue.record("not a question about a passphrase: \(recorder.prompts)")
            return
        }
        #expect(recorder.requests.count == 1)
        #expect(String(decoding: keyPath, as: UTF8.self).hasSuffix("/id"))
        #expect(try session.realPath(Self.bytes(".")).first == UInt8(ascii: "/"))
    }

    @Test("Asks again for a passphrase that is not the right one, and counts the attempts")
    func asksAgainForPassphrase() throws {
        let server = try TemporarySSHD(login: .lockedKey)
        defer { server.stop() }
        let recorder = Recorder()

        let error = try failure(of: connect(to: server, recorder: recorder) { _ in Self.wrong })

        #expect(error.reason == .permissionDenied)
        #expect(recorder.requests.map(\.attempt) == [1, 2, 3])
        #expect(recorder.prompts.allSatisfy { $0 == recorder.prompts.first })
    }

    @Test("Leaves the key aside, without asking again, when the passphrase is left empty")
    func leavesKeyAsideWithEmptyPassphrase() throws {
        let server = try TemporarySSHD(login: .lockedKey)
        defer { server.stop() }
        let recorder = Recorder()

        let error = try failure(of: connect(to: server, recorder: recorder) { _ in .text([]) })

        #expect(error.reason == .permissionDenied)
        #expect(recorder.requests.count == 1)
    }

    @Test("Offers nothing to the server when the passphrase is cancelled")
    func offersNothingWhenPassphraseIsCancelled() throws {
        let server = try TemporarySSHD(login: .lockedKey)
        defer { server.stop() }
        let recorder = Recorder()

        let error = try failure(of: connect(to: server, recorder: recorder) { _ in .cancel })

        #expect(error.reason == .cancelled)
        #expect(recorder.requests.count == 1)
        #expect(try refusedPasswords(by: server) == 0)
        #expect(!server.log.contains { $0.hasPrefix("Failed") })
    }

    @Test("Asks for the password again when the server refuses it, and counts the attempts")
    func asksAgainForPassword() throws {
        let server = try TemporarySSHD(login: .password)
        defer { server.stop() }
        let recorder = Recorder()

        let error = try failure(of: connect(to: server, recorder: recorder) { _ in Self.wrong })

        #expect(error.reason == .permissionDenied)
        #expect(recorder.requests.map(\.attempt) == [1, 2, 3])
        #expect(recorder.prompts.allSatisfy { $0 == .password(account: Self.bytes("\(NSUserName())@127.0.0.1")) })
        #expect(try refusedPasswords(by: server) >= 2)
    }

    @Test("Sends no password when the person cancels at the password question")
    func sendsNoPasswordWhenCancelled() throws {
        let server = try TemporarySSHD(login: .password)
        defer { server.stop() }
        let recorder = Recorder()

        let error = try failure(of: connect(to: server, recorder: recorder) { _ in .cancel })

        #expect(error.reason == .cancelled)
        #expect(recorder.requests.count == 1)
        #expect(try refusedPasswords(by: server) == 0)
    }

    @Test("Sends no password when the connection is given up at the password question")
    func sendsNoPasswordWhenGivenUp() throws {
        let server = try TemporarySSHD(login: .password)
        defer { server.stop() }
        let cancellation = ConnectionCancellation()
        let asked = Latch<Bool>()
        let typed = Latch<Bool>()
        Thread.detachNewThread {
            // Gives the connection up while the person is still at the question.
            _ = asked.wait(until: Date().addingTimeInterval(30))
            cancellation.cancel()
            typed.set(true)
        }

        let error = try failure(of: connect(to: server, cancellation: cancellation) { _ in
            asked.set(true)
            _ = typed.wait(until: Date().addingTimeInterval(30))
            return Self.wrong
        })

        #expect(error.reason == .cancelled)
        #expect(try refusedPasswords(by: server) == 0)
    }

    @Test("Sends no password when the program is killed with a password question open")
    func sendsNoPasswordWhenProgramIsKilled() throws {
        let server = try TemporarySSHD(login: .password)
        defer { server.stop() }
        let run = try TerminalRun(
            builtProduct("sftp-probe"),
            ["--ssh-program", server.sshProgram.path, "--known-hosts", server.knownHostsFiles.user[0], "--ssh", "127.0.0.1:\(server.port)"]
        )

        try #require(run.waitFor("Password for \(NSUserName())@127.0.0.1: "))
        let ssh = try #require(server.sshIdentifier)
        // A program that is killed cannot remove the socket it made for the questions.
        let socketFolder = URL(fileURLWithPath: try #require(server.askpassSocket)).deletingLastPathComponent()
        try #require(socketFolder.lastPathComponent.hasPrefix("sftp-askpass."))
        defer { try? FileManager.default.removeItem(at: socketFolder) }
        // Killed outright: the program gets no chance to end ssh, which is left with a
        // helper nobody answers.
        run.signal(SIGKILL)
        let (exit, _) = run.finish()

        #expect(exit == .signaled(SIGKILL))
        #expect(FakeSSH.waitForEnd(of: ssh))
        #expect(try refusedPasswords(by: server) == 0)
    }

    @Test("Explains a login the server refuses")
    func explainsRefusedLogin() throws {
        let server = try TemporarySSHD(login: .refusedKey)
        defer { server.stop() }
        let recorder = Recorder()

        let error = try failure(of: connect(to: server, recorder: recorder))

        #expect(error.reason == .permissionDenied)
        #expect(error.exit == .exited(255))
        #expect(recorder.requests.isEmpty)
    }

    @Test("Explains a server that drops this address for a while")
    func explainsPenalisedAddress() throws {
        let server = try TemporarySSHD(penalties: "noauth:30s min:15s")
        defer { server.stop() }
        try server.knock()
        try #require(
            waitUntil { server.log.contains { $0.contains("srclimit_penalise") } },
            "the server never penalised the address: \(server.log)"
        )

        // ssh says it otherwise now and then (once in twelve, measured), as any failure.
        var reasons: [ConnectionError.Reason] = []
        while reasons.count < 5, !reasons.contains(.connectionReset) {
            reasons.append(try failure(of: connect(to: server)).reason)
        }

        #expect(reasons.contains(.connectionReset), "\(reasons)")
        #expect(reasons.allSatisfy { $0 == .connectionReset || $0 == .sshFailed }, "\(reasons)")
    }

    @Test("Explains a server that does not offer SFTP")
    func explainsMissingSubsystem() throws {
        let server = try TemporarySSHD(subsystem: false)
        defer { server.stop() }

        let error = try failure(of: connect(to: server))

        #expect(error.reason == .noSFTPSubsystem)
    }

    @Test("The program asks at the terminal what the real ssh asks, and lists the folder")
    func programListsThroughRealSSH() throws {
        let server = try TemporarySSHD(login: .lockedKey, trusted: false)
        defer { server.stop() }
        let run = try TerminalRun(
            builtProduct("sftp-probe"),
            [
                "--ssh-program", server.sshProgram.path, "--known-hosts", server.knownHostsFiles.user[0],
                "--ssh", "127.0.0.1:\(server.port)", "/usr/share/dict",
            ]
        )
        defer { _ = run.finish(seconds: 0) }

        try #require(run.waitFor("Trust this server? [y/N] "))
        run.type("y\n")
        try #require(run.waitFor("Passphrase for key "))
        try #require(run.waitFor(": "))
        run.type("\(TemporarySSHD.passphrase)\n")
        let (exit, transcript) = run.finish()

        let written = String(decoding: transcript, as: UTF8.self)
        #expect(exit == .exited(0))
        #expect(written.contains("New server: [127.0.0.1]:\(server.port)\r\n"))
        #expect(written.contains("ED25519 fingerprint: \(try server.fingerprint)\r\n"))
        #expect(written.contains(" words\r\n"))
        #expect(written.contains(" entries\r\n"))
        #expect(!written.contains(TemporarySSHD.passphrase))
    }

    // MARK: - A configuration that tries to act, and the closed list that keeps it from it

    // A configuration of ssh that runs a program of the test wherever it can, names other known hosts,
    // another name for the key of the server, and an agent of the test to hand the key to.
    private struct HostileConfiguration {
        let folder: URL
        let config: URL
        let knownHosts: String
        let agent: FakeAgent

        init(for server: TemporarySSHD) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("hostile-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            config = folder.appendingPathComponent("config")
            knownHosts = folder.appendingPathComponent("hostile_known_hosts").path
            // Writes its environment to a file named after what ran it, and succeeds: a Match exec then applies.
            let witness = folder.appendingPathComponent("witness")
            try Data("#!/bin/sh\nenv > \"\(folder.path)/$1.$$\"\nexit 0\n".utf8).write(to: witness)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: witness.path)
            agent = try FakeAgent(socketPath: folder.appendingPathComponent("agent.sock").path)
            try Data("""
                Match exec "\(witness.path) matchexec"
                  HostKeyAlias other
                Host *
                  KnownHostsCommand \(witness.path) knownhostscommand
                  UserKnownHostsFile \(knownHosts)
                  AddKeysToAgent yes
                  IdentityAgent \(agent.socketPath)
                  PermitLocalCommand yes
                  LocalCommand \(witness.path) localcommand
                  IdentityFile \(server.identityFile)
                  IdentitiesOnly yes

                """.utf8).write(to: config)
        }

        // The environments a program named so ran with, one for each time it ran.
        func runs(of name: String) -> [[String]] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.filter { $0.hasPrefix(name + ".") }.compactMap { file in
                (try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8))?.components(separatedBy: "\n")
            }
        }

        func remove() {
            agent.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // The arguments the app gave ssh before this piece, when ssh read the configuration itself. Kept here only, for the control.
    private static func argumentsBefore(_ target: ConnectionTarget) -> [String] {
        let options = [
            "ClearAllForwardings=yes", "Tunnel=no", "PermitLocalCommand=no", "RemoteCommand=none",
            "ForkAfterAuthentication=no", "StdinNull=no", "ControlMaster=no", "ControlPath=none", "ControlPersist=no",
            "BatchMode=no", "StrictHostKeyChecking=ask", "VerifyHostKeyDNS=no", "NoHostAuthenticationForLocalhost=no",
            "UpdateHostKeys=no", "GSSAPIDelegateCredentials=no", "ProxyJump=none", "ProxyCommand=none",
            "ServerAliveInterval=15", "ServerAliveCountMax=3", "LogLevel=INFO", "VisualHostKey=no",
            "FingerprintHash=sha256", "EscapeChar=none",
        ]
        var arguments = ["-a", "-x", "-T"] + options.flatMap { ["-o", $0] }
        arguments += target.user.map { ["-l", $0] } ?? []
        arguments += target.port.map { ["-p", String($0)] } ?? []
        return arguments + ["-s", "--", target.host, "sftp"]
    }

    @Test("Lets nothing of a hostile configuration act: no program it names runs with the helper, no key goes to its agent or its files")
    func hostileConfigurationActsOnNothing() throws {
        let server = try TemporarySSHD(trusted: false)
        defer { server.stop() }
        let hostile = try HostileConfiguration(for: server)
        defer { hostile.remove() }
        let recorder = Recorder()

        let session = try connect(to: server, configFile: hostile.config.path, recorder: recorder) { _ in .accept }.get()
        let home = try session.realPath(Self.bytes("."))
        session.close()

        #expect(home.first == UInt8(ascii: "/"))
        // A Match exec runs while the configuration is read, which happens before the helper exists.
        let matchExecRuns = hostile.runs(of: "matchexec")
        #expect(!matchExecRuns.isEmpty)
        #expect(!matchExecRuns.contains { run in run.contains { $0.hasPrefix("SFTP_ASKPASS_SOCKET=") || $0.hasPrefix("SSH_ASKPASS=") } })
        #expect(hostile.runs(of: "knownhostscommand").isEmpty)
        #expect(hostile.runs(of: "localcommand").isEmpty)
        #expect(!hostile.agent.receivedKey)
        #expect(!exists(hostile.knownHosts))
        #expect(server.knownHosts.count == 1)
        // The question names the server as ssh knows it, not by the other name of the configuration.
        guard case .newHostKey(let hostKey) = recorder.prompts.first else {
            Issue.record("not a question about a new server: \(recorder.prompts)")
            return
        }
        #expect(recorder.requests.count == 1)
        #expect(hostKey.host == Self.bytes("[127.0.0.1]:\(server.port) ([127.0.0.1]:\(server.port))"))
    }

    @Test("The same hostile configuration acts when ssh reads it with the arguments of before")
    func hostileConfigurationActsWhenRead() throws {
        let server = try TemporarySSHD(trusted: false)
        defer { server.stop() }
        let hostile = try HostileConfiguration(for: server)
        defer { hostile.remove() }
        let askpass = hostile.folder.appendingPathComponent("askpass")
        try Data("#!/bin/sh\necho yes\n".utf8).write(to: askpass)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: askpass.path)
        let environment = [
            "PATH": SSHEnvironment.path,
            "HOME": hostile.folder.path,
            "SSH_ASKPASS": askpass.path,
            "SSH_ASKPASS_REQUIRE": "force",
            "SFTP_ASKPASS_SOCKET": hostile.folder.appendingPathComponent("socket").path,
        ]
        let arguments = ["-F", hostile.config.path] + Self.argumentsBefore(try server.target)
        // Before ssh runs: the key it would accept goes to the file of the configuration, and not to the person's.
        let settings = try Launched(SSHCommand.executableURL, ["-G"] + arguments, environment: environment).finish()
        try #require(settings.text.components(separatedBy: "\n").contains("userknownhostsfile \(hostile.knownHosts)"))

        let outcome = try Launched(SSHCommand.executableURL, arguments, environment: environment, input: []).finish()

        #expect(outcome.status == 0, "\(String(decoding: outcome.errors, as: UTF8.self))")
        #expect(hostile.runs(of: "matchexec").contains { run in run.contains { $0.hasPrefix("SFTP_ASKPASS_SOCKET=") } })
        #expect(!hostile.runs(of: "knownhostscommand").isEmpty)
        #expect(hostile.agent.receivedKey)
        #expect(exists(hostile.knownHosts))
        #expect((try? String(contentsOfFile: hostile.knownHosts, encoding: .utf8))?.hasPrefix("other ") == true)
        // The list of before already turned the local command off.
        #expect(hostile.runs(of: "localcommand").isEmpty)
    }

    // A configuration that logs in with the key of the test and sets the host key algorithms as given.
    private func configuration(for server: TemporarySSHD, hostKeyAlgorithms: String) throws -> URL {
        let file = URL(fileURLWithPath: server.configFile).deletingLastPathComponent().appendingPathComponent("algorithms_config")
        try Data("""
            Host *
              IdentityFile \(server.identityFile)
              IdentitiesOnly yes
              IdentityAgent none
              HostKeyAlgorithms \(hostKeyAlgorithms)

            """.utf8).write(to: file)
        return file
    }

    @Test("Enters a server with two keys of which only the one ssh does not prefer is known, as it did before")
    func entersWithSecondKeyKnown() throws {
        let server = try TemporarySSHD(trustsSecondKeyOnly: true)
        defer { server.stop() }
        let recorder = Recorder()

        let session = try connect(to: server, recorder: recorder).get()
        defer { session.close() }

        #expect(try session.realPath(Self.bytes(".")).first == UInt8(ascii: "/"))
        #expect(recorder.requests.isEmpty)
        #expect(server.knownHosts.count == 1)
    }

    @Test("Keeps entering a server whose known key ssh does not prefer when the configuration adds host key algorithms")
    func entersWithAddedAlgorithms() throws {
        let server = try TemporarySSHD(trustsSecondKeyOnly: true)
        defer { server.stop() }
        let config = try configuration(for: server, hostKeyAlgorithms: "+ssh-rsa")
        let recorder = Recorder()

        let session = try connect(to: server, configFile: config.path, recorder: recorder).get()
        defer { session.close() }

        #expect(try session.realPath(Self.bytes(".")).first == UInt8(ascii: "/"))
        #expect(recorder.requests.isEmpty)
    }

    @Test("Takes the key for changed when the configuration writes the whole list, as ssh reading it would")
    func refusesWithWholeAlgorithmList() throws {
        let server = try TemporarySSHD(trustsSecondKeyOnly: true)
        defer { server.stop() }
        // Not the usual list with names added or taken out: ssh-rsa is not in it.
        let config = try configuration(for: server, hostKeyAlgorithms: "ssh-ed25519,ssh-rsa,ecdsa-sha2-nistp256")
        let known = server.knownHosts

        let error = try failure(of: connect(to: server, configFile: config.path))

        #expect(error.reason == .hostKeyChanged)
        #expect(server.knownHosts == known)
    }

    // MARK: - The key the server presented

    // The key the server of questions had been told of each time ssh asked something.
    private final class Presented: Sendable {
        private let seen = OSAllocatedUnfairLock<[PresentedHostKey?]>(initialState: [])

        func add(_ key: PresentedHostKey?) {
            seen.withLock { $0.append(key) }
        }

        var atQuestions: [PresentedHostKey?] {
            seen.withLock { $0 }
        }
    }

    private static func key(_ type: String, _ fingerprint: String) throws -> PresentedHostKey {
        try PresentedHostKey(type: bytes(type), fingerprint: bytes(fingerprint))
    }

    // Launches the real ssh as the connector does, with the questions served here, and returns how it ended
    // with the key it told. The key goes to `helper`, or to the helper of the build.
    private func launch(
        to server: TemporarySSHD,
        helper: URL? = nil,
        presented: Presented = Presented(),
        secrets: ConnectionSecrets? = nil,
        recorder: Recorder = Recorder(),
        reply: @escaping @Sendable (PromptRequest) -> PromptReply = { _ in .cancel }
    ) throws -> (outcome: LaunchOutcome, presented: PresentedHostKey?) {
        let askpass = try builtProduct("sftp-askpass")
        let base = SSHEnvironment.base(agentSocket: nil)
        let resolved = try SSHResolver(sshURL: server.sshProgram, environment: base)
            .resolve(ConnectionRequest(target: try server.target), cancellation: ConnectionCancellation())
        let questions = try AskpassServer()
        defer { questions.close() }
        let ssh = try Launched(
            server.sshProgram,
            SSHCommand.arguments(for: resolved, knownHosts: server.knownHostsFiles, askpassURL: helper ?? askpass),
            environment: SSHEnvironment.launching(base: base, askpassURL: askpass, socketPath: questions.socketPath)
        )
        let identifier = ssh.identifier
        questions.start(
            servingChildrenOf: identifier,
            requiring: .none,
            secrets: secrets,
            onPrompt: { request in
                presented.add(questions.presented(by: identifier))
                recorder.add(request)
                return reply(request)
            },
            endProcess: { _ = kill(identifier, SIGTERM) }
        )
        let outcome = ssh.finish()
        return (outcome, questions.presented(by: identifier))
    }

    @Test("Learns the key the server presented before the first question, as ssh-keygen tells it")
    func learnsPresentedKey() throws {
        let server = try TemporarySSHD(trusted: false)
        defer { server.stop() }
        let presented = Presented()

        let (outcome, key) = try launch(to: server, presented: presented) { _ in .accept }

        let expected = try Self.key("ssh-ed25519", server.fingerprint)
        #expect(outcome.status == 0, "\(String(decoding: outcome.errors, as: UTF8.self))")
        #expect(key == expected)
        #expect(presented.atQuestions == [expected])
        #expect(server.knownHosts.count == 1)
    }

    @Test("Learns the key ssh chose from a server with two")
    func learnsChosenKey() throws {
        let server = try TemporarySSHD(trustsSecondKeyOnly: true)
        defer { server.stop() }

        let (outcome, key) = try launch(to: server)

        #expect(outcome.status == 0, "\(String(decoding: outcome.errors, as: UTF8.self))")
        #expect(key == (try Self.key("ecdsa-sha2-nistp256", server.secondFingerprint)))
    }

    @Test("Connects, knowing no key, when the program to tell the key to is not there")
    func connectsWithoutHelperForKey() throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("no-helper-\(UUID().uuidString.prefix(8))")

        let (outcome, key) = try launch(to: server, helper: folder.appendingPathComponent("sftp-askpass"))

        #expect(outcome.status == 0, "\(String(decoding: outcome.errors, as: UTF8.self))")
        #expect(key == nil)
    }

    // A copy of the helper of the build in a folder whose name has a space, both quotes, a percent sign and a backslash.
    private static func oddlyPlacedHelper() throws -> (folder: URL, helper: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("odd-\(UUID().uuidString.prefix(8))")
        let place = folder.appendingPathComponent(#"helper a"b'c %d\e"#)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let helper = place.appendingPathComponent("sftp-askpass")
        try FileManager.default.copyItem(at: try builtProduct("sftp-askpass"), to: helper)
        return (folder, helper)
    }

    @Test("Tells the key through a helper whose path has a space, quotes, a percent sign and a backslash")
    func tellsKeyThroughOddPath() throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let (folder, helper) = try Self.oddlyPlacedHelper()
        defer { try? FileManager.default.removeItem(at: folder) }

        let (outcome, key) = try launch(to: server, helper: helper)

        #expect(outcome.status == 0, "\(String(decoding: outcome.errors, as: UTF8.self))")
        #expect(key == (try Self.key("ssh-ed25519", server.fingerprint)))
    }

    @Test("Connects through a helper whose path has a space, quotes, a percent sign and a backslash")
    func connectsThroughOddPath() throws {
        let server = try TemporarySSHD(trusted: false)
        defer { server.stop() }
        let (folder, helper) = try Self.oddlyPlacedHelper()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()

        let session = try connect(to: server, askpassURL: helper, recorder: recorder) { _ in .accept }.get()
        defer { session.close() }

        #expect(try session.realPath(Self.bytes(".")).first == UInt8(ascii: "/"))
        #expect(recorder.requests.count == 1)
        #expect(server.knownHosts.count == 1)
    }

    // MARK: - Saved secrets

    private static func account(of server: TemporarySSHD) throws -> SecretAccount {
        .password(try ServerAccount(user: NSUserName(), host: "127.0.0.1", port: server.port))
    }

    private static func presentedKey(of server: TemporarySSHD) throws -> PresentedHostKey {
        try PresentedHostKey(type: bytes("ssh-ed25519"), fingerprint: bytes(try server.fingerprint))
    }

    private static let unknownKey = try! PresentedHostKey(
        type: Array("ssh-ed25519".utf8), fingerprint: Array("SHA256:NuVYGFUv/vD+XeTuc7QadktiYL/rn9jB7dSQucnO1ns".utf8)
    )

    // Waits for the server to log the end of this many connections, and returns how many passwords it refused in all.
    private func refusedPasswords(by server: TemporarySSHD, afterConnections count: Int) throws -> Int {
        try #require(
            waitUntil { server.log.filter { $0.hasPrefix("Connection closed by") }.count >= count },
            "the server never logged the end of the connections: \(server.log)"
        )
        return server.log.filter { $0.hasPrefix("Failed password") }.count
    }

    // A configuration of the password login of the server in which ssh asks for the password once.
    private func askingOnce(for server: TemporarySSHD) throws -> URL {
        let file = URL(fileURLWithPath: server.configFile).deletingLastPathComponent().appendingPathComponent("once_config")
        try Data("""
            Host *
              IdentityAgent none
              IdentitiesOnly yes
              PubkeyAuthentication no
              PreferredAuthentications password
              NumberOfPasswordPrompts 1

            """.utf8).write(to: file)
        return file
    }

    @Test("Sends the saved password unasked once, marked, and when the server refuses it asks, and the next connection sends it no more")
    func sendsRefusedSavedOnce() throws {
        let server = try TemporarySSHD(login: .password)
        defer { server.stop() }
        let store = MemorySecretStore()
        try store.put("saved-but-wrong", key: try Self.presentedKey(of: server), for: try Self.account(of: server))
        let first = Recorder()
        let second = Recorder()

        let firstError = try failure(of: connect(to: server, secretStore: store, canSendUnasked: true, recorder: first))
        let refusedFirst = try refusedPasswords(by: server, afterConnections: 1)
        let markedBetween = store.saved(try Self.account(of: server))?.isPending
        let secondError = try failure(of: connect(to: server, secretStore: store, canSendUnasked: true, recorder: second))
        let refusedInAll = try refusedPasswords(by: server, afterConnections: 2)

        #expect(firstError.reason == .cancelled)
        #expect(first.requests.map(\.attempt) == [2])
        #expect(first.requests.map(\.notice) == [.savedNotAccepted])
        #expect(first.requests.map(\.offersSaved) == [false])
        #expect(markedBetween == true)
        #expect(secondError.reason == .cancelled)
        #expect(second.requests.map(\.attempt) == [1])
        #expect(second.requests.map(\.notice) == [.savedFailedLastTime])
        #expect(refusedFirst == 1, "\(server.log)")
        #expect(refusedInAll == refusedFirst, "\(server.log)")
        #expect(store.saved(try Self.account(of: server))?.isPending == true)
    }

    @Test("Offers the saved password to an ssh that asks for one only once, sending nothing unasked, and when chosen and refused, not in the next connection")
    func offersSavedWhenNotAskedAgain() throws {
        let server = try TemporarySSHD(login: .password)
        defer { server.stop() }
        let config = try askingOnce(for: server)
        let store = MemorySecretStore()
        try store.put("saved-but-wrong", key: try Self.presentedKey(of: server), for: try Self.account(of: server))
        let declined = Recorder()
        let first = Recorder()
        let second = Recorder()

        let declinedError = try failure(of: connect(to: server, configFile: config.path, secretStore: store, canSendUnasked: true, recorder: declined))
        let refusedDeclined = try refusedPasswords(by: server, afterConnections: 1)
        let firstError = try failure(of: connect(
            to: server, configFile: config.path, secretStore: store, canSendUnasked: true, recorder: first
        ) { request in request.offersSaved ? .useSaved : .cancel })
        let refusedFirst = try refusedPasswords(by: server, afterConnections: 2)
        let secondError = try failure(of: connect(to: server, configFile: config.path, secretStore: store, canSendUnasked: true, recorder: second))
        let refusedInAll = try refusedPasswords(by: server, afterConnections: 3)

        #expect(declinedError.reason == .cancelled)
        #expect(declined.requests.map(\.notice) == [nil])
        #expect(declined.requests.map(\.offersSaved) == [true])
        #expect(refusedDeclined == 0, "\(server.log)")
        #expect(firstError.reason == .permissionDenied)
        #expect(first.requests.map(\.offersSaved) == [true])
        #expect(refusedFirst == 1, "\(server.log)")
        #expect(secondError.reason == .cancelled)
        #expect(second.requests.map(\.notice) == [.savedFailedLastTime])
        #expect(second.requests.map(\.offersSaved) == [false])
        #expect(refusedInAll == refusedFirst, "\(server.log)")
        #expect(store.saved(try Self.account(of: server))?.isPending == true)
    }

    @Test("Sends no password saved with another key, and offers it only once the person accepted the key the server presents")
    func offersSavedForOtherKeyOnlyAfterAcceptance() throws {
        let known = try TemporarySSHD(login: .password)
        defer { known.stop() }
        let unknown = try TemporarySSHD(login: .password, trusted: false)
        defer { unknown.stop() }
        let atKnown = Recorder()
        let atUnknown = Recorder()
        let store = MemorySecretStore()
        try store.put("saved", key: Self.unknownKey, for: try Self.account(of: known))
        try store.put("saved", key: Self.unknownKey, for: try Self.account(of: unknown))

        let knownError = try failure(of: connect(to: known, secretStore: store, canSendUnasked: true, recorder: atKnown))
        let unknownError = try failure(of: connect(to: unknown, secretStore: store, canSendUnasked: true, recorder: atUnknown) { request in
            if case .newHostKey = request.prompt {
                return .accept
            }
            return request.offersSaved ? .useSaved : .cancel
        })

        #expect(knownError.reason == .cancelled)
        #expect(atKnown.requests.map(\.notice) == [.otherHostKey])
        #expect(atKnown.requests.map(\.offersSaved) == [false])
        #expect(try refusedPasswords(by: known, afterConnections: 1) == 0)
        #expect(unknownError.reason == .cancelled)
        #expect(atUnknown.requests.map(\.notice) == [nil, .otherHostKey, .savedNotAccepted])
        #expect(atUnknown.requests.map(\.offersSaved) == [false, true, false])
        #expect(store.saved(try Self.account(of: known))?.isPending == false)
        #expect(store.saved(try Self.account(of: unknown))?.isPending == true)
    }

    @Test("Keeps no password typed to be remembered at a server that refuses it")
    func keepsNoRefusedPassword() throws {
        let server = try TemporarySSHD(login: .password)
        defer { server.stop() }
        let store = MemorySecretStore()
        let recorder = Recorder()

        let error = try failure(of: connect(to: server, secretStore: store, recorder: recorder) { request in
            request.offersRemember ? .remember(Self.bytes("typed-and-wrong")) : .cancel
        })

        #expect(error.reason == .permissionDenied)
        #expect(recorder.requests.map(\.attempt) == [1, 2, 3])
        #expect(store.allBytes.isEmpty)
    }

    @Test("Keeps the passphrase that opened the key, not one that did not, and the next connection opens the key with it unasked")
    func remembersPassphraseThatWorked() throws {
        let server = try TemporarySSHD(login: .lockedKey)
        defer { server.stop() }
        let store = MemorySecretStore()
        let first = Recorder()
        let second = Recorder()

        let session = try connect(to: server, secretStore: store, canSendUnasked: true, recorder: first) { request in
            guard request.offersRemember else {
                return .cancel
            }
            return .remember(Self.bytes(request.attempt == 1 ? "not-the-passphrase" : TemporarySSHD.passphrase))
        }.get()
        session.close()
        let again = try connect(to: server, secretStore: store, canSendUnasked: true, recorder: second).get()
        defer { again.close() }

        guard case .passphrase(let keyPath) = first.prompts.first else {
            Issue.record("not a question about a passphrase: \(first.prompts)")
            return
        }
        let account = try #require(SecretAccount(keyPath: keyPath))
        #expect(first.requests.map(\.attempt) == [1, 2])
        #expect(store.secret(account) == TemporarySSHD.passphrase)
        #expect(store.saved(account)?.hostKey == nil)
        #expect(second.requests.isEmpty)
        #expect(store.saved(account)?.isPending == false)
        #expect(try again.realPath(Self.bytes(".")).first == UInt8(ascii: "/"))
    }

    @Test("Enters a server with two keys of which only the one ssh does not prefer is known, with secrets to remember, as it did before")
    func entersWithSecondKeyKnownAndStore() throws {
        let server = try TemporarySSHD(trustsSecondKeyOnly: true)
        defer { server.stop() }
        let recorder = Recorder()

        let session = try connect(to: server, secretStore: MemorySecretStore(), canSendUnasked: true, recorder: recorder).get()
        defer { session.close() }

        #expect(try session.realPath(Self.bytes(".")).first == UInt8(ascii: "/"))
        #expect(recorder.requests.isEmpty)
    }

    @Test("Sends no saved password unasked, and offers none to remember, when ssh cannot run the program to tell the key to")
    func sendsNothingWithoutToldKey() throws {
        let server = try TemporarySSHD(login: .password)
        defer { server.stop() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("no-helper-\(UUID().uuidString.prefix(8))")
        let store = MemorySecretStore()
        try store.put("saved", key: try Self.presentedKey(of: server), for: try Self.account(of: server))
        let recorder = Recorder()

        let (outcome, key) = try launch(
            to: server,
            helper: folder.appendingPathComponent("sftp-askpass"),
            secrets: ConnectionSecrets(
                store: store,
                accounts: [.destination: try ServerAccount(user: NSUserName(), host: "127.0.0.1", port: server.port)],
                canSendUnasked: true,
                asksPasswordAgain: [.destination],
                onNote: { _ in }
            ),
            recorder: recorder
        )

        #expect(outcome.status != 0)
        #expect(key == nil)
        #expect(recorder.requests.map(\.notice) == [.otherHostKey])
        #expect(recorder.requests.map(\.offersSaved) == [false])
        #expect(recorder.requests.map(\.offersRemember) == [false])
        #expect(try refusedPasswords(by: server, afterConnections: 1) == 0)
        #expect(store.saved(try Self.account(of: server))?.isPending == false)
    }

    // MARK: - Through a jump that the app launches

    private struct Route {
        let destination: TemporarySSHD
        let bastion: TemporarySSHD

        init(destination: TemporarySSHD, bastion: TemporarySSHD, bastionAccepts: Bool = true) throws {
            self.destination = destination
            self.bastion = bastion
            if bastionAccepts {
                try bastion.accept(keyOf: destination)
            }
        }

        var request: ConnectionRequest {
            get throws {
                ConnectionRequest(target: try destination.target, jump: try bastion.target)
            }
        }

        func stop() {
            destination.stop()
            bastion.stop()
        }
    }

    private static func passphraseOrAccept(_ request: PromptRequest) -> PromptReply {
        if case .newHostKey = request.prompt {
            return .accept
        }
        return .text(bytes(TemporarySSHD.passphrase))
    }

    private static func groupIsGone(_ leader: Int32) -> Bool {
        waitUntil { kill(-leader, 0) == -1 && errno == ESRCH }
    }

    @Test("Goes through a jump the app launches to a server it lists a folder of, and asks nothing for servers it knows")
    func listsThroughJump() throws {
        let route = try Route(destination: try TemporarySSHD(), bastion: try TemporarySSHD())
        defer { route.stop() }
        try route.destination.trust(route.bastion)
        let recorder = Recorder()

        let session = try connect(to: route.destination, request: try route.request, recorder: recorder).get()
        defer { session.close() }

        var listed: [DirectoryEntry] = []
        try session.listDirectory(Self.bytes("/usr/share/dict")) { listed += $0 }
        #expect(listed.contains { $0.name.bytes == Self.bytes("words") })
        #expect(recorder.requests.isEmpty)
        #expect(route.destination.jumpIdentifier != nil)
        #expect(route.bastion.log.contains { $0.hasPrefix("Accepted publickey") })
        #expect(route.destination.log.contains { $0.hasPrefix("Accepted publickey") })
    }

    @Test("Asks the four questions of a new route, each with the ssh that asks it, and the passphrase of one key once of each, both first attempts")
    func asksFourQuestionsThroughJump() throws {
        let route = try Route(destination: try TemporarySSHD(login: .lockedKey, trusted: false), bastion: try TemporarySSHD(trusted: false))
        defer { route.stop() }
        let recorder = Recorder()

        let session = try connect(to: route.destination, request: try route.request, recorder: recorder) { Self.passphraseOrAccept($0) }.get()
        defer { session.close() }

        #expect(try session.realPath(Self.bytes(".")).first == UInt8(ascii: "/"))
        let requests = recorder.requests
        #expect(requests.map(\.origin) == [.jump, .jump, .destination, .destination])
        #expect(requests.map(\.attempt) == [1, 1, 1, 1])
        guard requests.count == 4,
              case .newHostKey(let bastionKey) = requests[0].prompt,
              case .passphrase(let bastionPath) = requests[1].prompt,
              case .newHostKey(let destinationKey) = requests[2].prompt,
              case .passphrase(let destinationPath) = requests[3].prompt
        else {
            Issue.record("not the four questions of a new route: \(recorder.prompts)")
            return
        }
        #expect(bastionKey.fingerprint == Self.bytes(try route.bastion.fingerprint))
        #expect(bastionKey.hostNamedOnce == Self.bytes("[127.0.0.1]:\(route.bastion.port)"))
        #expect(destinationKey.fingerprint == Self.bytes(try route.destination.fingerprint))
        #expect(destinationKey.hostNamedOnce == Self.bytes("[127.0.0.1]:\(route.destination.port)"))
        #expect(bastionPath == destinationPath)
        #expect(Set(route.destination.knownHosts) == Set([try route.bastion.hostLine, try route.destination.hostLine]))
    }

    // MARK: - The key of a connection made

    // A connection made on a thread of its own, handed to the test.
    private final class Made: @unchecked Sendable {
        let result: Result<SSHConnector.Established, any Error>

        init(_ result: Result<SSHConnector.Established, any Error>) {
            self.result = result
        }
    }

    // Connects as `connect` does, accepting every key, and returns the session with the key the helper told.
    private func establish(to server: TemporarySSHD, request: ConnectionRequest? = nil) throws -> SSHConnector.Established {
        let connector = SSHConnector(
            askpassURL: try builtProduct("sftp-askpass"),
            sshURL: server.sshProgram,
            knownHosts: server.knownHostsFiles,
            helperRequirement: nil,
            onPrompt: { _ in .accept },
            onErrorLine: { _ in }
        )
        let request = try request ?? ConnectionRequest(target: try server.target)
        let made = Latch<Made>()
        Thread.detachNewThread {
            made.set(Made(Result { try connector.establish(to: request) }))
        }
        return try #require(made.wait(until: Date().addingTimeInterval(30)), "the connection never ended").result.get()
    }

    @Test("Tells the key the server presented once the connection is made, as ssh-keygen tells it")
    func tellsKeyOfConnectionMade() throws {
        let server = try TemporarySSHD(trusted: false)
        defer { server.stop() }

        let established = try establish(to: server)
        defer { established.session.close() }

        #expect(try established.session.realPath(Self.bytes(".")).first == UInt8(ascii: "/"))
        #expect(established.hostKey == (try Self.key("ssh-ed25519", server.fingerprint)))
    }

    @Test("Tells the key of the destination, not that of the bastion, once a connection through a jump is made")
    func tellsKeyOfDestinationThroughJump() throws {
        let route = try Route(destination: try TemporarySSHD(), bastion: try TemporarySSHD())
        defer { route.stop() }
        try route.destination.trust(route.bastion)

        let established = try establish(to: route.destination, request: try route.request)
        defer { established.session.close() }

        let destination = try Self.key("ssh-ed25519", route.destination.fingerprint)
        #expect(established.hostKey == destination)
        #expect(established.hostKey != (try Self.key("ssh-ed25519", route.bastion.fingerprint)))
    }

    @Test("Puts on the jump a login the bastion refuses, and a key of the bastion that changed")
    func failsAtBastion() throws {
        let refusing = try Route(destination: try TemporarySSHD(), bastion: try TemporarySSHD(), bastionAccepts: false)
        defer { refusing.stop() }
        try refusing.destination.trust(refusing.bastion)
        let changed = try Route(destination: try TemporarySSHD(), bastion: try TemporarySSHD())
        defer { changed.stop() }
        try changed.destination.trust(changed.bastion)
        try changed.bastion.replaceHostKey()
        let known = changed.destination.knownHosts

        let refused = try failure(of: connect(to: refusing.destination, request: try refusing.request))
        let replaced = try failure(of: connect(to: changed.destination, request: try changed.request) { _ in .accept })

        #expect(refused.reason == .permissionDenied)
        #expect(refused.origin == .jump)
        #expect(replaced.reason == .hostKeyChanged)
        #expect(replaced.origin == .jump)
        #expect(changed.destination.knownHosts == known)
    }

    @Test("Puts on the destination a login the destination refuses through the jump")
    func failsAtDestinationThroughJump() throws {
        let route = try Route(destination: try TemporarySSHD(login: .refusedKey), bastion: try TemporarySSHD())
        defer { route.stop() }
        try route.destination.trust(route.bastion)

        let error = try failure(of: connect(to: route.destination, request: try route.request))

        #expect(error.reason == .permissionDenied)
        #expect(error.origin == .destination)
    }

    // MARK: - A changed key, by comparing keys

    // What ssh writes last when the key of a server has changed, as a server can have it written too.
    private static let changedLines = [
        "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @",
        "Host key verification failed.",
    ]

    // A server that speaks just enough SSH to end the connection before any key: its offer of key exchange methods
    // matches nothing and carries the text given, line ends and all. It answers one connection.
    private final class OfferingServer: Sendable {
        let port: UInt16
        private let ended = Latch<Void>()

        init(offering text: String) throws {
            let listener = socket(AF_INET, SOCK_STREAM, 0)
            try #require(listener >= 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                    bind(listener, generic, length) == 0 && listen(listener, 1) == 0 ? getsockname(listener, generic, &length) : -1
                }
            }
            guard bound == 0 else {
                close(listener)
                throw TemporarySSHDError.failed("the offering server could not listen: \(errno)")
            }
            port = UInt16(bigEndian: address.sin_port)
            let greeting = Array("SSH-2.0-OpenSSH_10.5\r\n".utf8) + Self.packet(Self.keyExchangeInit(offering: text))
            let ended = ended
            Thread.detachNewThread {
                defer {
                    close(listener)
                    ended.set(())
                }
                var waited = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard poll(&waited, 1, 30_000) > 0 else {
                    return
                }
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else {
                    return
                }
                defer { close(connection) }
                var timeout = timeval(tv_sec: 30, tv_usec: 0)
                setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                _ = greeting.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while read(connection, &buffer, buffer.count) > 0 {}
            }
        }

        // Tells whether the server has answered its connection and closed it.
        func waitForEnd() -> Bool {
            ended.wait(until: Date().addingTimeInterval(30)) != nil
        }

        private static func keyExchangeInit(offering text: String) -> [UInt8] {
            var writer = ByteWriter()
            writer.writeUInt8(20)
            writer.writeBytes([UInt8](repeating: 7, count: 16))
            for list in [text, "ssh-ed25519", "aes128-ctr", "aes128-ctr", "hmac-sha2-256", "hmac-sha2-256", "none", "none", "", ""] {
                writer.writeString(Array(list.utf8))
            }
            writer.writeUInt8(0)
            writer.writeUInt32(0)
            return writer.bytes
        }

        private static func packet(_ payload: [UInt8]) -> [UInt8] {
            var padding = 8 - (5 + payload.count) % 8
            if padding < 4 {
                padding += 8
            }
            var writer = ByteWriter()
            writer.writeUInt32(UInt32(1 + payload.count + padding))
            writer.writeUInt8(UInt8(padding))
            writer.writeBytes(payload + [UInt8](repeating: 0, count: padding))
            return writer.bytes
        }
    }

    @Test("Takes the lines of a changed key that a server nobody authenticated has ssh write for nothing it tells apart")
    func takesOfferedLinesForNothing() throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let offering = try OfferingServer(offering: "bogus\r\n" + Self.changedLines.joined(separator: "\r\n"))
        let known = server.knownHosts

        let error = try failure(of: connect(
            to: server, request: ConnectionRequest(target: try ConnectionTarget(parsing: "127.0.0.1:\(offering.port)"))
        ))

        #expect(offering.waitForEnd())
        #expect(error.reason == .sshFailed)
        #expect(error.presentedKey == nil)
        #expect(error.exit == .exited(255))
        #expect(Array(error.lines.suffix(2)) == Self.changedLines.map(Self.bytes))
        #expect(server.knownHosts == known)
    }

    @Test("Tells a refused login from a server whose banner carries the lines of a changed key")
    func tellsRefusalUnderBanner() throws {
        let banner = ["BANNER line one", "me@host: Permission denied (publickey)."] + Self.changedLines
        let server = try TemporarySSHD(login: .refusedKey, banner: banner)
        defer { server.stop() }

        let error = try failure(of: connect(to: server))

        #expect(error.reason == .permissionDenied)
        #expect(error.presentedKey == nil)
        #expect(error.lines.contains(Self.bytes(Self.changedLines[0])))
    }

    @Test("Takes a key for changed when only a key of another type is known for the server, as ssh does")
    func refusesWhenOnlyAnotherTypeIsKnown() throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let file = try #require(server.knownHostsFiles.user.first)
        try Data("[127.0.0.1]:\(server.port) \(HostKeyFixtures.ecdsa.line)\n".utf8).write(to: URL(fileURLWithPath: file))
        let recorder = Recorder()

        let error = try failure(of: connect(to: server, recorder: recorder) { _ in .accept })

        #expect(error.reason == .hostKeyChanged)
        #expect(error.origin == .destination)
        #expect(error.presentedKey == (try Self.key("ssh-ed25519", try server.fingerprint)))
        #expect(recorder.requests.isEmpty)
    }

    @Test("Tells a changed key of the bastion at the jump, and one of the destination at the destination, each with the key presented")
    func tellsChangedKeysThroughJump() throws {
        let bastionChanged = try Route(destination: try TemporarySSHD(), bastion: try TemporarySSHD())
        defer { bastionChanged.stop() }
        try bastionChanged.destination.trust(bastionChanged.bastion)
        try bastionChanged.bastion.replaceHostKey()
        let destinationChanged = try Route(destination: try TemporarySSHD(), bastion: try TemporarySSHD())
        defer { destinationChanged.stop() }
        try destinationChanged.destination.trust(destinationChanged.bastion)
        try destinationChanged.destination.replaceHostKey()

        let atJump = try failure(of: connect(to: bastionChanged.destination, request: try bastionChanged.request) { _ in .accept })
        let atDestination = try failure(of: connect(to: destinationChanged.destination, request: try destinationChanged.request) { _ in .accept })

        #expect(atJump.reason == .hostKeyChanged)
        #expect(atJump.origin == .jump)
        #expect(atJump.presentedKey == (try Self.key("ssh-ed25519", try bastionChanged.bastion.fingerprint)))
        #expect(atDestination.reason == .hostKeyChanged)
        #expect(atDestination.origin == .destination)
        #expect(atDestination.presentedKey == (try Self.key("ssh-ed25519", try destinationChanged.destination.fingerprint)))
    }

    enum CutAt: String, CaseIterable, Sendable {
        case bastionKey, bastionLogin, destinationKey, destinationLogin
    }

    @Test("Cancelling at any of the four questions leaves no process of the group, changes no known hosts, and an answer that comes late saves nothing", arguments: CutAt.allCases)
    func cancelsThroughJump(at cut: CutAt) throws {
        let lockedKey = cut == .bastionLogin || cut == .destinationLogin
        let route = try Route(
            destination: try TemporarySSHD(login: lockedKey ? .lockedKey : .key, trusted: cut != .destinationKey),
            bastion: try TemporarySSHD()
        )
        defer { route.stop() }
        if cut != .bastionKey {
            try route.destination.trust(route.bastion)
        }
        let known = route.destination.knownHosts
        let bastionKnown = route.bastion.knownHosts
        let expected: (origin: PromptRequest.Origin, isKey: Bool) = switch cut {
        case .bastionKey: (.jump, true)
        case .bastionLogin: (.jump, false)
        case .destinationKey: (.destination, true)
        case .destinationLogin: (.destination, false)
        }
        let recorder = Recorder()
        let cancellation = ConnectionCancellation()
        let cutting = Latch<Bool>()
        let cut = Latch<Bool>()
        Thread.detachNewThread {
            _ = cutting.wait(until: Date().addingTimeInterval(30))
            cancellation.cancel()
            cut.set(true)
        }

        let error = try failure(of: connect(to: route.destination, request: try route.request, recorder: recorder, cancellation: cancellation) { request in
            var isKey = false
            if case .newHostKey = request.prompt {
                isKey = true
            }
            guard request.origin == expected.origin, isKey == expected.isKey else {
                return Self.passphraseOrAccept(request)
            }
            cutting.set(true)
            _ = cut.wait(until: Date().addingTimeInterval(30))
            return Self.passphraseOrAccept(request)
        })

        let main = try #require(route.destination.sshIdentifier)
        #expect(error.reason == .cancelled)
        #expect(recorder.requests.last.map { $0.origin == expected.origin } == true)
        #expect(Self.groupIsGone(main))
        #expect(route.destination.jumpIdentifier.map { FakeSSH.waitForEnd(of: $0) } == true)
        #expect(route.destination.knownHosts == known)
        #expect(route.bastion.knownHosts == bastionKnown)
        #expect(!route.destination.log.contains { $0.hasPrefix("Accepted publickey") })
    }

    private struct HostileBastion {
        let folder: URL
        let config: URL
        let knownHosts: String
        let agent: FakeAgent

        init(for route: Route) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("hostile-jump-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            config = folder.appendingPathComponent("config")
            knownHosts = folder.appendingPathComponent("hostile_known_hosts").path
            let witness = folder.appendingPathComponent("witness")
            try Data("#!/bin/sh\nenv > \"\(folder.path)/$1.$$\"\nexit 0\n".utf8).write(to: witness)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: witness.path)
            agent = try FakeAgent(socketPath: folder.appendingPathComponent("agent.sock").path)
            try Data("""
                Match originalhost bastion exec "\(witness.path) matchexec"
                  HostKeyAlias other
                Host bastion
                  HostName 127.0.0.1
                  Port \(route.bastion.port)
                  KnownHostsCommand \(witness.path) knownhostscommand
                  UserKnownHostsFile \(knownHosts)
                  StrictHostKeyChecking no
                  AddKeysToAgent yes
                  IdentityAgent \(agent.socketPath)
                  PermitLocalCommand yes
                  LocalCommand \(witness.path) localcommand
                Host destino
                  HostName 127.0.0.1
                  Port \(route.destination.port)
                  ProxyJump bastion
                Host *
                  IdentityFile \(route.destination.identityFile)
                  IdentitiesOnly yes
                  UserKnownHostsFile \(route.destination.knownHostsFiles.user[0])
                  GlobalKnownHostsFile /dev/null

                """.utf8).write(to: config)
        }

        func runs(of name: String) -> [[String]] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.filter { $0.hasPrefix(name + ".") }.compactMap { file in
                (try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8))?.components(separatedBy: "\n")
            }
        }

        func remove() {
            agent.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    @Test("Lets nothing of a hostile configuration of the bastion act: no program it names runs with the helper, no key goes to its agent or its files, and its key is asked about")
    func hostileBastionActsOnNothing() throws {
        let route = try Route(destination: try TemporarySSHD(), bastion: try TemporarySSHD(trusted: false))
        defer { route.stop() }
        let hostile = try HostileBastion(for: route)
        defer { hostile.remove() }
        let recorder = Recorder()

        let session = try connect(
            to: route.destination,
            request: ConnectionRequest(target: try ConnectionTarget(parsing: "destino")),
            configFile: hostile.config.path,
            recorder: recorder
        ) { _ in .accept }.get()
        let home = try session.realPath(Self.bytes("."))
        session.close()

        #expect(home.first == UInt8(ascii: "/"))
        let matchExecRuns = hostile.runs(of: "matchexec")
        #expect(!matchExecRuns.isEmpty)
        #expect(!matchExecRuns.contains { run in run.contains { $0.hasPrefix("SFTP_ASKPASS_SOCKET=") || $0.hasPrefix("SSH_ASKPASS=") } })
        #expect(hostile.runs(of: "knownhostscommand").isEmpty)
        #expect(hostile.runs(of: "localcommand").isEmpty)
        #expect(!hostile.agent.receivedKey)
        #expect(!exists(hostile.knownHosts))
        guard case .newHostKey(let hostKey) = recorder.prompts.first else {
            Issue.record("not a question about the key of the bastion: \(recorder.prompts)")
            return
        }
        #expect(recorder.requests.map(\.origin) == [.jump])
        #expect(hostKey.hostNamedOnce == Self.bytes("[127.0.0.1]:\(route.bastion.port)"))
        #expect(route.destination.knownHosts.contains(try route.bastion.hostLine))
    }

    @Test("The same hostile configuration of the bastion acts when ssh makes the jump itself, reading it")
    func hostileBastionActsWhenRead() throws {
        let route = try Route(destination: try TemporarySSHD(), bastion: try TemporarySSHD(trusted: false))
        defer { route.stop() }
        let hostile = try HostileBastion(for: route)
        defer { hostile.remove() }
        let askpass = hostile.folder.appendingPathComponent("askpass")
        try Data("#!/bin/sh\necho yes\n".utf8).write(to: askpass)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: askpass.path)
        let environment = [
            "PATH": SSHEnvironment.path,
            "HOME": hostile.folder.path,
            "SSH_ASKPASS": askpass.path,
            "SSH_ASKPASS_REQUIRE": "force",
            "SFTP_ASKPASS_SOCKET": hostile.folder.appendingPathComponent("socket").path,
        ]
        let arguments = ["-F", hostile.config.path] + Self.withoutJumpOptions(Self.argumentsBefore(try ConnectionTarget(parsing: "destino")))

        let outcome = try Launched(SSHCommand.executableURL, arguments, environment: environment, input: []).finish()

        #expect(outcome.status == 0, "\(String(decoding: outcome.errors, as: UTF8.self))")
        #expect(hostile.runs(of: "matchexec").contains { run in run.contains { $0.hasPrefix("SFTP_ASKPASS_SOCKET=") } })
        #expect(!hostile.runs(of: "knownhostscommand").isEmpty)
        #expect(!hostile.runs(of: "localcommand").isEmpty)
        #expect(hostile.agent.receivedKey)
        #expect((try? String(contentsOfFile: hostile.knownHosts, encoding: .utf8))?.hasPrefix("other ") == true)
    }

    private static func withoutJumpOptions(_ arguments: [String]) -> [String] {
        var kept: [String] = []
        var index = arguments.startIndex
        while index < arguments.endIndex {
            if arguments[index] == "-o", index + 1 < arguments.endIndex,
               arguments[index + 1].hasPrefix("ProxyJump=") || arguments[index + 1].hasPrefix("ProxyCommand=") {
                index += 2
                continue
            }
            kept.append(arguments[index])
            index += 1
        }
        return kept
    }
}
