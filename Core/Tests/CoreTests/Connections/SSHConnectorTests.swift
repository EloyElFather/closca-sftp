// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("ssh connector", .timeLimit(.minutes(1)), .onOwnThreads)
struct SSHConnectorTests {
    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    private static let otherFingerprint = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

    // The question as OpenSSH 10.3 asked it of this Mac on 2 December 2026.
    private static let hostKeyQuestion = [
        "The authenticity of host '192.168.1.10 (192.168.1.10)' can't be established.",
        "ED25519 key fingerprint is: \(fingerprint)",
        "This key is not known by any other names.",
        "Are you sure you want to continue connecting (yes/no/[fingerprint])? ",
    ].joined(separator: "\n")

    private static let passwordQuestion = "root@192.168.1.10's password: "
    private static let askPassword = "ask \(FakeSSH.quoted(passwordQuestion))"
    private static let verificationFailed = "Host key verification failed."

    // What ssh does about a server it does not know: it asks, and goes on only if it is
    // answered with the fingerprint of the key it has in front.
    private static func hostKeyScript(expecting expected: String) -> String {
        """
        ask \(FakeSSH.quoted(hostKeyQuestion))
        case "$answer" in
            \(FakeSSH.quoted(expected))) ;;
            no|"") fail "\(verificationFailed)" ;;
            *) ask "Please type 'yes', 'no' or the fingerprint: "; fail "\(verificationFailed)" ;;
        esac
        serve
        """
    }

    // Answers with these bytes in the place of the greeting, and stays until the connection is dropped.
    private static func answering(_ bytes: [UInt8]) -> String {
        "printf '\(bytes.map { String(format: "\\%03o", $0) }.joined())'; exec cat > /dev/null"
    }

    // What the connector asked the application and the lines of ssh it handed to it.
    private final class Recorder: Sendable {
        private struct Seen {
            var requests: [PromptRequest] = []
            var lines: [[UInt8]] = []
            var resolved: [ResolvedHost] = []
            var jumps: [ResolvedHost?] = []
            var launchedWhenResolved: [Bool] = []
        }

        private let seen = OSAllocatedUnfairLock(initialState: Seen())

        func add(_ request: PromptRequest) {
            seen.withLock { $0.requests.append(request) }
        }

        func add(resolved: ResolvedHost, jump: ResolvedHost?, launched: Bool) {
            seen.withLock {
                $0.resolved.append(resolved)
                $0.jumps.append(jump)
                $0.launchedWhenResolved.append(launched)
            }
        }

        var resolved: [ResolvedHost] {
            seen.withLock { $0.resolved }
        }

        var jumps: [ResolvedHost?] {
            seen.withLock { $0.jumps }
        }

        var launchedWhenResolved: [Bool] {
            seen.withLock { $0.launchedWhenResolved }
        }

        func add(line: [UInt8]) {
            seen.withLock { $0.lines.append(line) }
        }

        var requests: [PromptRequest] {
            seen.withLock { $0.requests }
        }

        var lines: [[UInt8]] {
            seen.withLock { $0.lines }
        }
    }

    // A session is used by one thread at a time: the thread that connects hands it to the test.
    private final class Attempt: @unchecked Sendable {
        let result: Result<SFTPSession, any Error>

        init(_ result: Result<SFTPSession, any Error>) {
            self.result = result
        }
    }

    // How each end of ssh was told, and whether it was told on the thread that connected.
    private final class Exits: Sendable {
        private let seen = OSAllocatedUnfairLock<[(exit: ProcessExit, onConnectingThread: Bool)]>(initialState: [])
        let first = Latch<ProcessExit>()

        func add(_ exit: ProcessExit) {
            let onConnectingThread = Thread.current.threadDictionary[SSHConnectorTests.connectingThread] != nil
            seen.withLock { $0.append((exit, onConnectingThread)) }
            first.set(exit)
        }

        var count: Int {
            seen.withLock { $0.count }
        }

        var onConnectingThread: Bool {
            seen.withLock { $0.contains { $0.onConnectingThread } }
        }
    }

    // What the connector told about saved secrets.
    private final class Notes: Sendable {
        private let seen = OSAllocatedUnfairLock<[SecretNote]>(initialState: [])

        func add(_ note: SecretNote) {
            seen.withLock { $0.append(note) }
        }

        var all: [SecretNote] {
            seen.withLock { $0 }
        }
    }

    // Marks the threads that call connect.
    fileprivate static let connectingThread = "connecting"

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    // A target that cannot leave this Mac and that nothing listens at: were a test ever
    // to launch the real ssh by mistake, it would reach no server.
    private static func target() throws -> ConnectionTarget {
        try ConnectionTarget(parsing: "root@127.0.0.1:1")
    }

    // Connects on a thread of its own, so that a test can do something while it is connecting.
    private func startConnecting(
        using fake: FakeSSH,
        askpassURL: URL? = nil,
        requirement: HelperRequirement? = HelperRequirement.none,
        seal: BundleSeal? = nil,
        request: ConnectionRequest? = nil,
        configFile: String? = nil,
        secretStore: (any SecretStore)? = nil,
        canSendUnasked: Bool? = nil,
        notes: Notes = Notes(),
        recorder: Recorder = Recorder(),
        cancellation: ConnectionCancellation = ConnectionCancellation(),
        keygen: URL? = nil,
        onLine: @escaping @Sendable ([UInt8]) -> Void = { _ in },
        onExit: @escaping @Sendable (ProcessExit) -> Void = { _ in },
        reply: @escaping @Sendable (PromptRequest) -> PromptReply = { _ in .cancel },
        onResolved: @escaping @Sendable () -> Void = {}
    ) throws -> Latch<Attempt> {
        let connector = SSHConnector(
            askpassURL: try askpassURL ?? builtProduct("sftp-askpass"),
            sshURL: fake.url,
            configFile: configFile,
            knownHosts: fake.knownHosts,
            helperRequirement: requirement,
            seal: seal,
            secretStore: secretStore,
            canSendUnasked: canSendUnasked,
            keygenURL: keygen ?? KnownHostKeys.programURL,
            onPrompt: { request in
                recorder.add(request)
                return reply(request)
            },
            onErrorLine: { line in
                recorder.add(line: line)
                onLine(line)
            },
            onExit: onExit,
            onSecretNote: { notes.add($0) }
        )
        let request = try request ?? ConnectionRequest(target: Self.target())
        let attempt = Latch<Attempt>()
        Thread.detachNewThread {
            Thread.current.threadDictionary[Self.connectingThread] = true
            attempt.set(Attempt(Result {
                try connector.connect(to: request, cancellation: cancellation) { resolved, jump in
                    recorder.add(resolved: resolved, jump: jump, launched: fake.arguments != nil)
                    onResolved()
                }
            }))
        }
        return attempt
    }

    // Gives up after a while, so that a connection that never ends makes the test fail instead of hang.
    private func result(of attempt: Latch<Attempt>) throws -> Result<SFTPSession, any Error> {
        try #require(attempt.wait(until: Date().addingTimeInterval(30)), "the connection never ended").result
    }

    private func connect(
        using fake: FakeSSH,
        askpassURL: URL? = nil,
        requirement: HelperRequirement? = HelperRequirement.none,
        seal: BundleSeal? = nil,
        request: ConnectionRequest? = nil,
        configFile: String? = nil,
        secretStore: (any SecretStore)? = nil,
        canSendUnasked: Bool? = nil,
        notes: Notes = Notes(),
        recorder: Recorder = Recorder(),
        cancellation: ConnectionCancellation = ConnectionCancellation(),
        keygen: URL? = nil,
        reply: @escaping @Sendable (PromptRequest) -> PromptReply = { _ in .cancel }
    ) throws -> Result<SFTPSession, any Error> {
        try result(of: startConnecting(
            using: fake,
            askpassURL: askpassURL,
            requirement: requirement,
            seal: seal,
            request: request,
            configFile: configFile,
            secretStore: secretStore,
            canSendUnasked: canSendUnasked,
            notes: notes,
            recorder: recorder,
            cancellation: cancellation,
            keygen: keygen,
            reply: reply
        ))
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

    @Test("Connects when ssh asks nothing")
    func connectsWithoutQuestions() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let recorder = Recorder()

        let session = try connect(using: fake, recorder: recorder).get()
        defer { session.close() }

        #expect(try session.realPath(Self.bytes("/tmp")) == Self.bytes("/private/tmp"))
        #expect(recorder.requests.isEmpty)
        #expect(recorder.lines.isEmpty)
    }

    // What the connector resolves `root@127.0.0.1:1` to when no configuration changes anything.
    private static func plainResolved() throws -> ResolvedHost {
        ResolvedHost(
            account: try ServerAccount(user: "root", host: "127.0.0.1", port: 1),
            options: [], jump: nil, unapplied: [], configurationChoseAccount: false
        )
    }

    @Test("Launches ssh bound to what it resolved, with the arguments and the environment of an SFTP connection")
    func launchesSSHCommand() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let helper = try builtProduct("sftp-askpass")

        try connect(using: fake).get().close()

        let environment = try #require(fake.environment)
        #expect(fake.arguments == SSHCommand.arguments(for: try Self.plainResolved(), knownHosts: fake.knownHosts, askpassURL: helper))
        #expect(environment.contains("SSH_ASKPASS=\(helper.path)"))
        #expect(environment.contains("SSH_ASKPASS_REQUIRE=force"))
        #expect(environment.contains { $0.hasPrefix("SFTP_ASKPASS_SOCKET=/") })
        #expect(environment.contains("HOME=\(HomePaths.home)"))
        #expect(environment.contains("LC_CTYPE=UTF-8"))
        // Nothing of this program but the socket of the key agent: the rest is what the shell of the script adds.
        let names = Set(environment.map { String($0.prefix { $0 != "=" }) }).subtracting(["PWD", "SHLVL", "_"])
        let agent: Set = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] == nil ? [] : ["SSH_AUTH_SOCK"]
        #expect(names == Set([
            "HOME", "USER", "LOGNAME", "PATH", "SHELL", "SSH_ASKPASS", "SSH_ASKPASS_REQUIRE", "SFTP_ASKPASS_SOCKET", "LC_CTYPE",
        ]).union(agent))
    }

    @Test("Fails as not trusted when ssh runs a helper other than the one given")
    func failsOnOtherHelper() throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let other = try helpers.copy(signedAs: "sftp-askpass")
        let fake = try FakeSSH("SSH_ASKPASS=\(FakeSSH.quoted(other.path)); \(Self.askPassword); serve")
        defer { fake.remove() }
        let recorder = Recorder()

        let error = try failure(of: connect(using: fake, requirement: nil, recorder: recorder) { _ in .text(Self.bytes("secret")) })

        #expect(error.reason == .helperNotTrusted)
        #expect(recorder.requests.isEmpty)
        // The script never saw how the helper ended: ssh would have taken that for an empty password.
        #expect(fake.answers == nil)
    }

    @Test("Connects through the helper it was given, required by its code hash")
    func connectsThroughHelperByHash() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let recorder = Recorder()

        let session = try connect(using: fake, requirement: nil, recorder: recorder) { _ in .text(Self.bytes("secret")) }.get()
        defer { session.close() }

        #expect(recorder.requests.count == 1)
        #expect(fake.answers == ["0:secret"])
    }

    @Test("Fails as not trusted, launching nothing, when the hash of its helper cannot be read")
    func failsOnUnreadableHelper() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let recorder = Recorder()

        let error = try failure(of: connect(
            using: fake,
            askpassURL: try helpers.unsignedCopy(),
            requirement: nil,
            recorder: recorder
        ) { _ in .text(Self.bytes("secret")) })

        #expect(error == ConnectionError(reason: .helperNotTrusted, exit: nil, lines: []))
        #expect(fake.resolveArguments == nil)
        #expect(fake.arguments == nil)
        #expect(recorder.resolved.isEmpty)
        #expect(recorder.requests.isEmpty)
    }

    @Test("Reads the hash of its helper at each connection, so without a seal a helper replaced between two connections still connects")
    func readsHashAtEachConnection() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let helper = try helpers.place().appendingPathComponent("sftp-askpass")
        try FileManager.default.copyItem(at: try builtProduct("sftp-askpass"), to: helper)
        let connector = SSHConnector(
            askpassURL: helper,
            sshURL: fake.url,
            knownHosts: fake.knownHosts,
            helperRequirement: nil,
            onPrompt: { _ in .text(Self.bytes("secret")) },
            onErrorLine: { _ in }
        )
        let request = try ConnectionRequest(target: Self.target())

        try connector.connect(to: request).close()
        let replacement = try helpers.copy(signedAs: "sftp-askpass")
        try FileManager.default.removeItem(at: helper)
        try FileManager.default.copyItem(at: replacement, to: helper)
        try connector.connect(to: request).close()

        #expect(fake.answers == ["0:secret", "0:secret"])
    }

    @Test("Fails as not trusted, launching nothing, when its helper is replaced right after the connector is made")
    func failsOnHelperReplacedAfterMade() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let trial = try TrialBundle()
        defer { trial.remove() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let recorder = Recorder()
        let connector = SSHConnector(
            askpassURL: trial.helper,
            sshURL: fake.url,
            knownHosts: fake.knownHosts,
            helperRequirement: nil,
            seal: trial.seal,
            onPrompt: { request in
                recorder.add(request)
                return .text(Self.bytes("secret"))
            },
            onErrorLine: { _ in }
        )

        try trial.replaceHelper(with: try helpers.copy(signedAs: "sftp-askpass"))
        let error = try failure(of: Result { try connector.connect(to: ConnectionRequest(target: Self.target())) })

        #expect(error == ConnectionError(reason: .helperNotTrusted, exit: nil, lines: []))
        #expect(fake.resolveArguments == nil)
        #expect(fake.arguments == nil)
        #expect(recorder.requests.isEmpty)
    }

    @Test("Requires of its helper the hash its app sealed, not that of the file ssh is told to run")
    func requiresSealedHashOfHelper() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let trial = try TrialBundle()
        defer { trial.remove() }
        let recorder = Recorder()

        let error = try failure(of: connect(
            using: fake,
            askpassURL: trial.helper,
            requirement: nil,
            seal: BundleSeal(bundle: trial.app, codeHash: trial.codeHash, helperName: "other"),
            recorder: recorder
        ) { _ in .text(Self.bytes("secret")) })

        #expect(error.reason == .helperNotTrusted)
        #expect(fake.arguments != nil)
        #expect(recorder.requests.isEmpty)
        #expect(fake.answers == nil)
    }

    @Test("Fails as not trusted, launching nothing, when its app sealed no helper by that name")
    func failsOnUnsealedHelperName() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let trial = try TrialBundle()
        defer { trial.remove() }

        let error = try failure(of: connect(
            using: fake,
            askpassURL: trial.helper,
            requirement: nil,
            seal: BundleSeal(bundle: trial.app, codeHash: trial.codeHash, helperName: "absent")
        ) { _ in .text(Self.bytes("secret")) })

        #expect(error == ConnectionError(reason: .helperNotTrusted, exit: nil, lines: []))
        #expect(fake.resolveArguments == nil)
        #expect(fake.arguments == nil)
    }

    @Test("Requires of its helper, for the app, the code hash of its file, and finds no seal in a process that does not run from an app")
    func requiresHashForTheApp() throws {
        func connector(canSendUnasked: Bool?) throws -> SSHConnector {
            guard let canSendUnasked else {
                return SSHConnector(askpassURL: try builtProduct("sftp-askpass"), knownHosts: .forTests, onPrompt: { _ in .cancel }, onErrorLine: { _ in })
            }
            return SSHConnector(
                askpassURL: try builtProduct("sftp-askpass"), sshURL: SSHCommand.executableURL, knownHosts: .forTests, secretStore: nil,
                canSendUnasked: canSendUnasked, onPrompt: { _ in .cancel }, onErrorLine: { _ in }, onExit: { _ in }, onSecretNote: { _ in }
            )
        }

        let app = try connector(canSendUnasked: nil)
        let unasked = try connector(canSendUnasked: true)
        let asked = try connector(canSendUnasked: false)

        #expect(app.helperRequirement == nil)
        #expect(app.seal == nil)
        #expect(!app.canSendUnasked)
        #expect(unasked.helperRequirement == nil)
        #expect(unasked.seal == nil)
        #expect(unasked.canSendUnasked)
        #expect(asked.helperRequirement == nil)
        #expect(asked.seal == nil)
        #expect(!asked.canSendUnasked)
    }

    @Test("Sends saved secrets unasked only with a helper required, a protected process and a sealed app, unless a test says otherwise")
    func sendsUnaskedOnlyWhenRequiredProtectedAndSealed() throws {
        let required = try HelperRequirement.ofHelper(at: try builtProduct("sftp-askpass"))
        let sealed = BundleSeal(bundle: URL(fileURLWithPath: "/Applications/Trial.app"), codeHash: [UInt8](repeating: 7, count: 20), helperName: "sftp-askpass")

        func connector(_ requirement: HelperRequirement?, runtimeAllows: Bool, seal: BundleSeal?, canSendUnasked: Bool? = nil) throws -> SSHConnector {
            SSHConnector(
                askpassURL: try builtProduct("sftp-askpass"),
                knownHosts: .forTests,
                helperRequirement: requirement,
                seal: seal,
                canSendUnasked: canSendUnasked,
                runtimeAllows: runtimeAllows,
                onPrompt: { _ in .cancel },
                onErrorLine: { _ in }
            )
        }

        #expect(try connector(nil, runtimeAllows: true, seal: sealed).canSendUnasked)
        #expect(try connector(required, runtimeAllows: true, seal: sealed).canSendUnasked)
        #expect(!(try connector(nil, runtimeAllows: false, seal: sealed).canSendUnasked))
        #expect(!(try connector(nil, runtimeAllows: true, seal: nil).canSendUnasked))
        #expect(!(try connector(required, runtimeAllows: true, seal: nil).canSendUnasked))
        #expect(!(try connector(required, runtimeAllows: false, seal: sealed).canSendUnasked))
        #expect(!(try connector(HelperRequirement.none, runtimeAllows: true, seal: sealed).canSendUnasked))
        #expect(!(try connector(HelperRequirement.none, runtimeAllows: false, seal: nil).canSendUnasked))
        #expect(try connector(HelperRequirement.none, runtimeAllows: false, seal: nil, canSendUnasked: true).canSendUnasked)
        #expect(!(try connector(nil, runtimeAllows: true, seal: sealed, canSendUnasked: false).canSendUnasked))
    }

    @Test("Fails as not trusted, launching nothing, when the seal of its app does not hold")
    func failsOnBrokenSeal() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let trial = try TrialBundle()
        defer { trial.remove() }
        let recorder = Recorder()
        try Data("other\n".utf8).write(to: trial.resource)

        let error = try failure(of: connect(
            using: fake,
            askpassURL: trial.helper,
            requirement: nil,
            seal: trial.seal,
            recorder: recorder
        ) { _ in .text(Self.bytes("secret")) })

        #expect(error == ConnectionError(reason: .helperNotTrusted, exit: nil, lines: []))
        #expect(fake.resolveArguments == nil)
        #expect(fake.arguments == nil)
        #expect(recorder.resolved.isEmpty)
        #expect(recorder.requests.isEmpty)
    }

    @Test("Connects when the seal of its app holds")
    func connectsWithSealHolding() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let trial = try TrialBundle()
        defer { trial.remove() }
        let recorder = Recorder()

        let session = try connect(
            using: fake,
            askpassURL: trial.helper,
            requirement: nil,
            seal: trial.seal,
            recorder: recorder
        ) { _ in .text(Self.bytes("secret")) }.get()
        defer { session.close() }

        #expect(recorder.requests.count == 1)
        #expect(fake.answers == ["0:secret"])
    }

    // MARK: - Saved secrets

    private static let localPassword = "root@127.0.0.1's password: "
    private static let typedPassphrase = "Enter passphrase for key '/Users/u/.ssh/id': "

    private static func rootAccount() throws -> SecretAccount {
        .password(try ServerAccount(user: "root", host: "127.0.0.1", port: 1))
    }

    private static func presentedKey(_ fingerprint: String = fingerprint) throws -> PresentedHostKey {
        try PresentedHostKey(type: bytes("ssh-ed25519"), fingerprint: bytes(fingerprint))
    }

    // What ssh does before any question: it runs its known hosts command with the key the server presented.
    private static func tellKey(_ fingerprint: String = fingerprint) -> String {
        #""$SSH_ASKPASS" --role hostkey '[127.0.0.1]:1' ssh-ed25519 \#(fingerprint) > /dev/null"#
    }

    // Asks for the password, and goes on as a server that takes only this one would.
    private static func passwordScript(accepting password: String = "hunter2", before serving: String = "") -> String {
        """
        \(tellKey())
        ask \(FakeSSH.quoted(localPassword))
        [ "$answer" = \(FakeSSH.quoted(password)) ] || fail 'root@127.0.0.1: Permission denied (password).'
        \(serving)
        serve
        """
    }

    @Test("Enters with the saved password without asking, marked until the server greets, and then not")
    func entersWithSaved() throws {
        let fake = try FakeSSH(Self.passwordScript(before: FakeSSH.waitFor("go")))
        defer { fake.remove() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())
        let notes = Notes()
        let recorder = Recorder()

        let attempt = try startConnecting(using: fake, secretStore: store, canSendUnasked: true, notes: notes, recorder: recorder)
        try #require(waitUntil(seconds: 30) { fake.answers != nil })
        let markedWhileWaiting = store.saved(try Self.rootAccount())?.isPending
        try fake.touch("go")
        let session = try result(of: attempt).get()
        defer { session.close() }

        #expect(markedWhileWaiting == true)
        #expect(recorder.requests.isEmpty)
        #expect(fake.answers == ["0:hunter2"])
        #expect(store.saved(try Self.rootAccount())?.isPending == false)
        #expect(store.saved(try Self.rootAccount())?.hostKey == (try Self.presentedKey()))
        #expect(notes.all == [.usedSaved(try Self.rootAccount())])
    }

    @Test("Leaves the mark of a saved password sent to a connection that never got established, and the next one asks saying it did not work")
    func keepsMarkWhenNotEstablished() throws {
        let fake = try FakeSSH(Self.passwordScript(accepting: "another"))
        defer { fake.remove() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())
        let second = Recorder()

        let first = try failure(of: connect(using: fake, secretStore: store, canSendUnasked: true))
        let markedBetween = store.saved(try Self.rootAccount())?.isPending
        let next = try failure(of: connect(using: fake, secretStore: store, canSendUnasked: true, recorder: second) { _ in .cancel })

        #expect(first.reason == .permissionDenied)
        #expect(markedBetween == true)
        #expect(next.reason == .cancelled)
        #expect(fake.answers == ["0:hunter2"])
        #expect(second.requests == [PromptRequest(
            prompt: .password(account: Self.bytes("root@127.0.0.1")), attempt: 1, notice: .savedFailedLastTime,
            offersSaved: false, offersRemember: true, remembersByDefault: true
        )])
        #expect(store.saved(try Self.rootAccount())?.isPending == true)
    }

    @Test("Offers the saved password instead of sending it unasked when nothing saved may go unasked, and enters with it when chosen")
    func offersWhenNothingGoesUnasked() throws {
        let fake = try FakeSSH(Self.passwordScript())
        defer { fake.remove() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())
        let recorder = Recorder()

        let session = try connect(using: fake, secretStore: store, recorder: recorder) { request in
            request.offersSaved ? .useSaved : .cancel
        }.get()
        defer { session.close() }

        #expect(recorder.requests.map(\.offersSaved) == [true])
        #expect(fake.answers == ["0:hunter2"])
        #expect(store.saved(try Self.rootAccount())?.isPending == false)
    }

    @Test("Sends the saved password at the person's request in only the first of two connections that offered it at once")
    func savedChosenInTwoConnections() throws {
        let one = try FakeSSH(Self.passwordScript(before: FakeSSH.waitFor("go")))
        defer { one.remove() }
        let two = try FakeSSH(Self.passwordScript())
        defer { two.remove() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())
        let oneOffered = Latch<Bool>()
        let twoOffered = Latch<Bool>()
        let second = Recorder()

        let first = try startConnecting(using: one, secretStore: store, reply: { request in
            guard request.offersSaved else {
                return .cancel
            }
            oneOffered.set(true)
            _ = twoOffered.wait(until: Date().addingTimeInterval(30))
            return .useSaved
        })
        let secondError = try failure(of: connect(using: two, secretStore: store, recorder: second) { request in
            guard request.offersSaved else {
                return .cancel
            }
            twoOffered.set(true)
            _ = oneOffered.wait(until: Date().addingTimeInterval(30))
            _ = waitUntil(seconds: 30) { one.answers != nil }
            return .useSaved
        })
        let markedMeanwhile = store.saved(try Self.rootAccount())?.isPending
        try one.touch("go")
        let session = try result(of: first).get()
        defer { session.close() }

        #expect(one.answers == ["0:hunter2"])
        #expect(secondError.reason == .cancelled)
        #expect(second.requests.map(\.offersSaved) == [true, false])
        #expect(two.answers == nil)
        #expect(markedMeanwhile == true)
        #expect(store.saved(try Self.rootAccount())?.isPending == false)
    }

    @Test("Keeps what was typed to be remembered only once the server greets, with the key the server presented")
    func keepsRememberedOnceEstablished() throws {
        let fake = try FakeSSH(Self.passwordScript(accepting: "typed", before: FakeSSH.waitFor("go")))
        defer { fake.remove() }
        let store = MemorySecretStore()
        let notes = Notes()

        let attempt = try startConnecting(using: fake, secretStore: store, notes: notes, reply: { request in
            request.offersRemember ? .remember(Self.bytes("typed")) : .cancel
        })
        try #require(waitUntil(seconds: 30) { fake.answers != nil })
        let keptWhileWaiting = store.bytes(try Self.rootAccount())
        try fake.touch("go")
        let session = try result(of: attempt).get()
        defer { session.close() }

        #expect(keptWhileWaiting == nil)
        #expect(store.secret(try Self.rootAccount()) == "typed")
        #expect(store.saved(try Self.rootAccount())?.hostKey == (try Self.presentedKey()))
        #expect(notes.all == [.saved(try Self.rootAccount())])
    }

    @Test("Asks once when the server no longer takes the saved password, and the new one typed replaces it only once in")
    func replacesChangedPassword() throws {
        let fake = try FakeSSH("""
            \(Self.tellKey())
            ask \(FakeSSH.quoted(Self.localPassword))
            if [ "$answer" != new ]; then ask \(FakeSSH.quoted(Self.localPassword)); fi
            [ "$answer" = new ] || fail 'root@127.0.0.1: Permission denied (password).'
            \(FakeSSH.waitFor("go"))
            serve
            """)
        defer { fake.remove() }
        let store = MemorySecretStore()
        try store.put("old", key: try Self.presentedKey(), for: try Self.rootAccount())
        let recorder = Recorder()

        let attempt = try startConnecting(using: fake, secretStore: store, canSendUnasked: true, recorder: recorder, reply: { request in
            request.offersRemember && request.remembersByDefault ? .remember(Self.bytes("new")) : .cancel
        })
        try #require(waitUntil(seconds: 30) { fake.answers?.count == 2 })
        let whileWaiting = (store.secret(try Self.rootAccount()), store.saved(try Self.rootAccount())?.isPending)
        try fake.touch("go")
        let session = try result(of: attempt).get()
        defer { session.close() }

        #expect(fake.answers == ["0:old", "0:new"])
        #expect(recorder.requests == [PromptRequest(
            prompt: .password(account: Self.bytes("root@127.0.0.1")), attempt: 2, notice: .savedNotAccepted,
            offersSaved: false, offersRemember: true, remembersByDefault: true
        )])
        #expect(whileWaiting.0 == "old")
        #expect(whileWaiting.1 == true)
        #expect(store.secret(try Self.rootAccount()) == "new")
        #expect(store.saved(try Self.rootAccount())?.isPending == false)
    }

    @Test("Keeps nothing typed to be remembered, and leaves the mark, when the connection was ended on purpose though the server greeted")
    func keepsNothingWhenEndedOnPurpose() throws {
        let fake = try FakeSSH("""
            \(Self.tellKey())
            ask \(FakeSSH.quoted(Self.localPassword))
            ask \(FakeSSH.quoted(Self.typedPassphrase))
            ask \(FakeSSH.quoted(Self.hostKeyQuestion))
            serve
            """)
        defer { fake.remove() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())

        let error = try failure(of: connect(using: fake, secretStore: store, canSendUnasked: true) { request in
            if case .newHostKey = request.prompt {
                return .decline
            }
            return .remember(Self.bytes("typed"))
        })

        #expect(error.reason == .hostKeyRejected)
        #expect(fake.answers == ["0:hunter2", "0:typed", "0:no"])
        #expect(store.saved(try Self.rootAccount())?.isPending == true)
        #expect(store.bytes(.passphrase(keyPath: "/Users/u/.ssh/id")) == nil)
    }

    @Test("Keeps nothing typed to be remembered when the server refuses it")
    func keepsNothingRefused() throws {
        let fake = try FakeSSH(Self.passwordScript(accepting: "another"))
        defer { fake.remove() }
        let store = MemorySecretStore()

        let error = try failure(of: connect(using: fake, secretStore: store) { _ in .remember(Self.bytes("typed")) })

        #expect(error.reason == .permissionDenied)
        #expect(fake.answers == ["0:typed"])
        #expect(store.allBytes.isEmpty)
    }

    @Test("Lets a second connection to the same server see the mark of the first and ask, and once the first enters, a third goes in unasked")
    func twoConnectionsAtOnce() throws {
        let waiting = try FakeSSH(Self.passwordScript(before: FakeSSH.waitFor("go")))
        defer { waiting.remove() }
        let other = try FakeSSH(Self.passwordScript())
        defer { other.remove() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())
        let second = Recorder()
        let third = Recorder()

        let first = try startConnecting(using: waiting, secretStore: store, canSendUnasked: true)
        try #require(waitUntil(seconds: 30) { waiting.answers != nil })
        let secondError = try failure(of: connect(using: other, secretStore: store, canSendUnasked: true, recorder: second) { _ in .cancel })
        let answersOfSecond = other.answers
        try waiting.touch("go")
        let session = try result(of: first).get()
        defer { session.close() }
        let markedAfterFirst = store.saved(try Self.rootAccount())?.isPending
        try connect(using: other, secretStore: store, canSendUnasked: true, recorder: third).get().close()

        #expect(secondError.reason == .cancelled)
        #expect(second.requests.map(\.notice) == [.savedFailedLastTime])
        #expect(answersOfSecond == nil)
        #expect(waiting.answers == ["0:hunter2"])
        #expect(markedAfterFirst == false)
        #expect(third.requests.isEmpty)
        #expect(other.answers == ["0:hunter2"])
    }

    @Test("Offers the saved password to an ssh whose configuration has it ask for one only once, and enters with it when chosen")
    func offersToSSHThatAsksOnce() throws {
        let fake = try FakeSSH(Self.passwordScript())
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        try Data("Host 127.0.0.1\n  NumberOfPasswordPrompts 1\n".utf8).write(to: config)
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())
        let recorder = Recorder()

        let session = try connect(using: fake, configFile: config.path, secretStore: store, canSendUnasked: true, recorder: recorder) { request in
            request.offersSaved ? .useSaved : .cancel
        }.get()
        defer { session.close() }

        #expect(recorder.requests.map(\.offersSaved) == [true])
        #expect(recorder.requests.map(\.notice) == [nil])
        #expect(fake.answers == ["0:hunter2"])
    }

    @Test("Decides whether to send a saved password unasked for each ssh of a jump by what its own configuration says", arguments: [
        (true, [PromptRequest.Origin.jump]),
        (false, [.destination]),
    ])
    func decidesPasswordsForEachSSH(bastionAsksOnce: Bool, offeredAt: [PromptRequest.Origin]) throws {
        let fake = try FakeSSH("""
            if [ $role = jump ]; then
                \(Self.tellKey(Self.otherFingerprint))
                ask \(FakeSSH.quoted("bob@127.0.0.1's password: "))
                exit 0
            fi
            jump
            \(Self.passwordScript())
            """)
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        let once = "  NumberOfPasswordPrompts 1\n"
        try Data(("Host jumping\n  HostName 127.0.0.1\n  User bob\n  Port 2\n" + (bastionAsksOnce ? once : "")
            + "Host 127.0.0.1\n" + (bastionAsksOnce ? "" : once)).utf8).write(to: config)
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())
        let bastion = SecretAccount.password(try ServerAccount(user: "bob", host: "127.0.0.1", port: 2))
        try store.put("bob-secret", key: try Self.presentedKey(Self.otherFingerprint), for: bastion)
        let recorder = Recorder()

        let session = try connect(
            using: fake, request: try Self.requestThroughJump("jumping"), configFile: config.path, secretStore: store,
            canSendUnasked: true, recorder: recorder
        ) { request in request.offersSaved ? .useSaved : .cancel }.get()
        defer { session.close() }

        #expect(recorder.requests.map(\.origin) == offeredAt)
        #expect(recorder.requests.map(\.offersSaved) == [true])
        #expect(fake.answers == ["0:bob-secret", "0:hunter2"])
    }

    @Test("Sends the saved password of the bastion to the ssh of the jump, for the key that ssh told, and never to the main one")
    func sendsBastionPasswordToJump() throws {
        let fake = try FakeSSH("""
            if [ $role = jump ]; then
                \(Self.tellKey(Self.otherFingerprint))
                ask \(FakeSSH.quoted("bob@127.0.0.1's password: "))
                exit 0
            fi
            jump
            ask \(FakeSSH.quoted("bob@127.0.0.1's password: "))
            ask \(FakeSSH.quoted(Self.localPassword))
            serve
            """)
        defer { fake.remove() }
        let store = MemorySecretStore()
        let bastion = SecretAccount.password(try ServerAccount(user: "bob", host: "127.0.0.1", port: 2))
        try store.put("bob-secret", key: try Self.presentedKey(Self.otherFingerprint), for: bastion)
        let recorder = Recorder()

        let session = try connect(
            using: fake, request: try Self.requestThroughJump(), secretStore: store, canSendUnasked: true, recorder: recorder
        ) { _ in .text(Self.bytes("typed")) }.get()
        defer { session.close() }

        #expect(fake.answers == ["0:bob-secret", "0:typed", "0:typed"])
        #expect(recorder.requests.map(\.origin) == [.destination, .destination])
        #expect(recorder.requests.allSatisfy { $0.notice == nil && !$0.offersSaved && !$0.offersRemember })
        #expect(store.saved(bastion)?.isPending == false)
    }

    @Test("Leaves the secrets out of what ssh is launched with, of its lines, of the questions and of what it tells about them")
    func leavesSecretsOut() throws {
        let fake = try FakeSSH("""
            \(Self.tellKey())
            ask \(FakeSSH.quoted(Self.localPassword))
            ask \(FakeSSH.quoted(Self.typedPassphrase))
            fail 'root@127.0.0.1: Permission denied (password).'
            """)
        defer { fake.remove() }
        let store = MemorySecretStore()
        try store.put("hunter2-saved", key: try Self.presentedKey(), for: try Self.rootAccount())
        let notes = Notes()
        let recorder = Recorder()

        let error = try failure(of: connect(using: fake, secretStore: store, canSendUnasked: true, notes: notes, recorder: recorder) { _ in
            .remember(Self.bytes("hunter2-typed"))
        })

        let reported = ["\(error)", String(reflecting: error)]
            + error.lines.map { String(decoding: $0, as: UTF8.self) }
            + recorder.lines.map { String(decoding: $0, as: UTF8.self) }
            + recorder.requests.map { String(reflecting: $0) }
            + notes.all.map { String(reflecting: $0) }
            + (fake.arguments ?? [])
            + (fake.environment ?? [])
            + (fake.resolveArguments ?? [])
        #expect(fake.answers == ["0:hunter2-saved", "0:hunter2-typed"])
        #expect(recorder.requests.count == 1)
        #expect(!notes.all.isEmpty)
        #expect(!reported.contains { $0.contains("hunter2") })
    }

    @Test("Reads the configuration for what was asked before it launches ssh, and tells what it resolved to")
    func resolvesBeforeLaunching() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let recorder = Recorder()

        try connect(using: fake, recorder: recorder).get().close()

        #expect(recorder.resolved == [try Self.plainResolved()])
        #expect(recorder.launchedWhenResolved == [false])
        #expect(fake.resolveArguments == ["-G", "-l", "root", "-p", "1", "--", "127.0.0.1", "-F", "none", "-G", "--", "127.0.0.1"])
    }

    @Test("Gives ssh the options the configuration it is given sets, and says which ones are not applied")
    func bindsConfiguration() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        try Data("Host 127.0.0.1\n  IdentitiesOnly yes\n  Ciphers aes256-ctr\n  HostKeyAlias other\n".utf8).write(to: config)
        let recorder = Recorder()

        try connect(using: fake, configFile: config.path, recorder: recorder).get().close()

        let arguments = try #require(fake.arguments)
        #expect(arguments.prefix(2) == ["-F", "none"])
        #expect(arguments.contains(#"identitiesonly="yes""#))
        #expect(arguments.contains(#"ciphers="aes256-ctr""#))
        #expect(!arguments.contains { $0.lowercased().contains("hostkeyalias") })
        #expect(recorder.resolved.first?.unapplied == ["hostkeyalias"])
    }

    @Test("Refuses unknown servers without asking when the configuration says so, and asks, naming it, when it says anything else", arguments: [
        ("yes", "StrictHostKeyChecking=yes", [] as [String]),
        ("accept-new", "StrictHostKeyChecking=ask", ["stricthostkeychecking"]),
        ("no", "StrictHostKeyChecking=ask", ["stricthostkeychecking"]),
    ])
    func bindsStrictHostKeyChecking(value: String, option: String, unapplied: [String]) throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        try Data("Host 127.0.0.1\n  StrictHostKeyChecking \(value)\n  HashKnownHosts yes\n  RevokedHostKeys /tmp/revoked%%keys\n".utf8).write(to: config)
        let recorder = Recorder()

        try connect(using: fake, configFile: config.path, recorder: recorder).get().close()

        let arguments = try #require(fake.arguments)
        #expect(arguments.filter { $0.hasPrefix("StrictHostKeyChecking=") } == [option])
        #expect(arguments.contains(#"hashknownhosts="yes""#))
        #expect(arguments.contains(#"revokedhostkeys="/tmp/revoked%%keys""#))
        #expect(recorder.resolved.first?.unapplied == unapplied)
    }

    @Test("Tries no connection when the configuration sets what is not accepted, and says why without the value", arguments: [
        ("ConnectTimeout 99999", ResolveError.invalidValue(option: "connecttimeout"), PromptRequest.Origin.destination),
        ("ProxyCommand /usr/bin/touch /tmp/pwn-marker", .proxyCommand, .destination),
        ("ProxyJump a,b", .severalJumps, .destination),
        ("PreferredAuthentications pwn-marker;x", .invalidValue(option: "preferredauthentications"), .destination),
    ])
    func refusesConfiguration(line: String, reason: ResolveError, origin: PromptRequest.Origin) throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        try Data("Host *\n  \(line)\n".utf8).write(to: config)

        let error = try failure(of: connect(using: fake, configFile: config.path))

        #expect(error == ConnectionError(reason: .configurationRejected(reason), exit: nil, lines: [], origin: origin))
        #expect(fake.arguments == nil)
        #expect(!String(reflecting: error).contains("pwn-marker"))
    }

    // MARK: - A changed key

    private static let first = HostKeyFixtures.first
    private static let second = HostKeyFixtures.second

    // What ssh writes when the key of the server is not the one it knows: a server can have it written too.
    private static let changedText = #"echo "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @" >&2; fail "Host key verification failed.""#

    @Test("Tells a changed key when the server presented one the known hosts do not hold for it, while they hold another")
    func tellsChangedKey() throws {
        let fake = try FakeSSH("\(Self.tellKey(Self.first.fingerprint))\n\(Self.changedText)")
        defer { fake.remove() }
        try fake.writeKnownHosts(["[127.0.0.1]:1 \(Self.second.line)"])

        let error = try failure(of: connect(using: fake))

        #expect(error.reason == .hostKeyChanged)
        #expect(error.origin == .destination)
        #expect(error.presentedKey == (try Self.presentedKey(Self.first.fingerprint)))
        #expect(error.exit == .exited(255))
        #expect(error.lines.last == Self.bytes(Self.verificationFailed))
    }

    @Test("Takes what ssh writes about a changed key for a failure it does not tell apart, when the known hosts hold the key presented or none")
    func takesTextForNothing() throws {
        let known = try FakeSSH("\(Self.tellKey(Self.first.fingerprint))\n\(Self.changedText)")
        defer { known.remove() }
        try known.writeKnownHosts(["[127.0.0.1]:1 \(Self.second.line)", "[127.0.0.1]:1 \(Self.first.line)"])
        let silent = try FakeSSH(Self.changedText)
        defer { silent.remove() }
        try silent.writeKnownHosts(["[127.0.0.1]:1 \(Self.second.line)"])
        let elsewhere = try FakeSSH("\(Self.tellKey(Self.first.fingerprint))\n\(Self.changedText)")
        defer { elsewhere.remove() }
        try elsewhere.writeKnownHosts(["127.0.0.1 \(Self.second.line)", "[127.0.0.1]:10 \(Self.second.line)"])

        for fake in [known, silent, elsewhere] {
            let error = try failure(of: connect(using: fake))
            #expect(error.reason == .sshFailed)
            #expect(error.presentedKey == nil)
        }
    }

    @Test("Tells a changed key of the bastion as one at the jump, with the key the bastion presented")
    func tellsChangedKeyOfJump() throws {
        let fake = try FakeSSH("""
            if [ $role = jump ]; then
                \(Self.tellKey(Self.first.fingerprint))
                printf '%s\\n' 'Host key verification failed.' >&2
                exit 255
            fi
            jump; head -c 9 > /dev/null; fail 'Connection closed by UNKNOWN port 65535'
            """)
        defer { fake.remove() }
        try fake.writeKnownHosts(["[127.0.0.1]:2 \(Self.second.line)"])

        let error = try failure(of: connect(using: fake, request: try Self.requestThroughJump()))

        #expect(error.reason == .hostKeyChanged)
        #expect(error.origin == .jump)
        #expect(error.presentedKey == (try Self.presentedKey(Self.first.fingerprint)))
    }

    @Test("Asks ssh-keygen about the bastion first and the destination after, and only about an ssh that told a key")
    func asksKeygenInOrder() throws {
        let both = try FakeSSH("""
            if [ $role = jump ]; then \(Self.tellKey(Self.first.fingerprint)); exit 0; fi
            jump; \(Self.tellKey(Self.first.fingerprint)); head -c 9 > /dev/null; fail 'Connection closed.'
            """)
        defer { both.remove() }
        let jumpOnly = try FakeSSH("""
            if [ $role = jump ]; then \(Self.tellKey(Self.first.fingerprint)); exit 0; fi
            jump; head -c 9 > /dev/null; fail 'Connection closed.'
            """)
        defer { jumpOnly.remove() }
        let destinationOnly = try FakeSSH("""
            if [ $role = jump ]; then exit 0; fi
            jump; \(Self.tellKey(Self.first.fingerprint)); head -c 9 > /dev/null; fail 'Connection closed.'
            """)
        defer { destinationOnly.remove() }
        let none = try FakeSSH(#"if [ $role = jump ]; then exit 0; fi; jump; head -c 9 > /dev/null; fail 'Connection closed.'"#)
        defer { none.remove() }

        for fake in [both, jumpOnly, destinationOnly, none] {
            try fake.writeKnownHosts(["[127.0.0.1]:2 \(Self.first.line)", "[127.0.0.1]:1 \(Self.first.line)"])
            let error = try failure(of: connect(using: fake, request: try Self.requestThroughJump(), keygen: try fake.keygen()))
            #expect(error.reason == .sshFailed)
        }

        #expect(both.keygenNames == ["[127.0.0.1]:2", "[127.0.0.1]:1"])
        #expect(both.lines(of: "keygen.environment")?.contains("PATH=\(SSHEnvironment.path)") == true)
        #expect(both.lines(of: "keygen.environment")?.contains { $0.hasPrefix(SSHCommand.askpassSocketVariable + "=") } == false)
        #expect(jumpOnly.keygenNames == ["[127.0.0.1]:2"])
        #expect(destinationOnly.keygenNames == ["[127.0.0.1]:1"])
        #expect(none.keygenNames == nil)
    }

    @Test("Compares no keys for a connection ended on purpose, or for one that is not SFTP")
    func comparesNoKeysWhenNotClosed() throws {
        let cancelled = try FakeSSH("\(Self.tellKey(Self.first.fingerprint))\n\(Self.askPassword)\n\(Self.changedText)")
        defer { cancelled.remove() }
        let given = try FakeSSH("""
            \(Self.tellKey(Self.first.fingerprint))
            echo told > "$here/told"
            \(FakeSSH.waitFor("never"))
            \(Self.changedText)
            """)
        defer { given.remove() }
        let notSFTP = try FakeSSH("\(Self.tellKey(Self.first.fingerprint))\necho 'Welcome to my server'; serve")
        defer { notSFTP.remove() }
        for fake in [cancelled, given, notSFTP] {
            try fake.writeKnownHosts(["[127.0.0.1]:1 \(Self.second.line)"])
        }
        let cancellation = ConnectionCancellation()

        let atQuestion = try failure(of: connect(using: cancelled, keygen: try cancelled.keygen()) { _ in .cancel })
        let attempt = try startConnecting(using: given, cancellation: cancellation, keygen: try given.keygen())
        try #require(waitUntil(seconds: 30) { given.lines(of: "told") != nil })
        cancellation.cancel()
        let fromOutside = try failure(of: result(of: attempt))
        let garbled = try failure(of: connect(using: notSFTP, keygen: try notSFTP.keygen()))

        #expect(atQuestion.reason == .cancelled)
        #expect(fromOutside.reason == .cancelled)
        #expect(garbled.reason == .notSFTP)
        #expect(cancelled.keygenNames == nil)
        #expect(given.keygenNames == nil)
        #expect(notSFTP.keygenNames == nil)
    }

    @Test("Gives up comparing keys once ssh-keygen has had its time, and explains by what ssh wrote")
    func givesUpOnSlowKeygen() throws {
        let fake = try FakeSSH("\(Self.tellKey(Self.first.fingerprint))\n\(Self.changedText)")
        defer { fake.remove() }
        try fake.writeKnownHosts(["[127.0.0.1]:1 \(Self.second.line)"])
        let started = Date()

        let error = try failure(of: connect(using: fake, keygen: try fake.keygen(waiting: 30)))

        #expect(error.reason == .sshFailed)
        #expect(Date().timeIntervalSince(started) < 20)
        #expect(fake.keygenNames == ["[127.0.0.1]:1"])
    }

    // MARK: - Through a jump

    private static let jumpTarget = "bob@127.0.0.1:2"

    private static func requestThroughJump(_ jump: String = jumpTarget) throws -> ConnectionRequest {
        ConnectionRequest(target: try Self.target(), jump: try ConnectionTarget(parsing: jump))
    }

    // Names of the environment the script was launched with, without those its shell adds.
    private static func names(_ environment: [String]) -> Set<String> {
        Set(environment.map { String($0.prefix { $0 != "=" }) }).subtracting(["PWD", "SHLVL", "_"])
    }

    @Test("Goes through the jump of a site: reads it with the same configuration, and launches it as the main ssh, with the whole list and an environment made from nothing")
    func goesThroughJumpOfSite() throws {
        let fake = try FakeSSH(#"if [ $role = jump ]; then exit 0; fi; jump; serve"#)
        defer { fake.remove() }
        let helper = try builtProduct("sftp-askpass")
        let recorder = Recorder()

        let session = try connect(using: fake, request: try Self.requestThroughJump(), recorder: recorder).get()
        defer { session.close() }

        let destination = ResolvedHost(
            account: try ServerAccount(user: "root", host: "127.0.0.1", port: 1),
            options: [], jump: try ConnectionTarget(parsing: Self.jumpTarget), unapplied: [], configurationChoseAccount: false
        )
        let bastion = ResolvedHost(
            account: try ServerAccount(user: "bob", host: "127.0.0.1", port: 2),
            options: [], jump: nil, unapplied: [], configurationChoseAccount: false
        )
        #expect(try session.realPath(Self.bytes("/tmp")) == Self.bytes("/private/tmp"))
        #expect(recorder.resolved == [destination])
        #expect(recorder.jumps == [bastion])
        #expect(fake.resolveArguments == [
            "-G", "-l", "root", "-p", "1", "--", "127.0.0.1", "-F", "none", "-G", "--", "127.0.0.1",
            "-G", "-l", "bob", "-p", "2", "--", "127.0.0.1", "-F", "none", "-G", "--", "127.0.0.1",
        ])
        #expect(fake.arguments == SSHCommand.arguments(for: destination, knownHosts: fake.knownHosts, askpassURL: helper))
        #expect(fake.jumpArguments == SSHCommand.jumpArguments(
            bastion: bastion, destination: destination.account, knownHosts: fake.knownHosts, askpassURL: helper
        ))
        let environment = try #require(fake.environment)
        let jumpEnvironment = try #require(fake.jumpEnvironment)
        let agent: Set = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] == nil ? [] : ["SSH_AUTH_SOCK"]
        let usual = Set([
            "HOME", "USER", "LOGNAME", "PATH", "SHELL", "SSH_ASKPASS", "SSH_ASKPASS_REQUIRE", "SFTP_ASKPASS_SOCKET", "LC_CTYPE",
        ]).union(agent)
        #expect(environment.contains("SFTP_JUMP_HELPER=\(helper.path)"))
        #expect(Self.names(environment) == usual.union(["SFTP_JUMP_HELPER"]))
        #expect(Self.names(jumpEnvironment) == usual)
        #expect(Set(jumpEnvironment.filter { usual.contains(String($0.prefix { $0 != "=" })) })
            == Set(environment.filter { usual.contains(String($0.prefix { $0 != "=" })) }))
    }

    @Test("Takes the origin of each question from the ssh that asks it, whatever its text says")
    func tellsOriginOfQuestions() throws {
        let fake = try FakeSSH("""
            if [ $role = jump ]; then ask \(FakeSSH.quoted("root@destination's password: ")); exit 0; fi
            jump
            ask \(FakeSSH.quoted("root@bastion's password: "))
            serve
            """)
        defer { fake.remove() }
        let recorder = Recorder()

        let session = try connect(using: fake, request: try Self.requestThroughJump(), recorder: recorder) { _ in
            .text(Self.bytes("x"))
        }.get()
        defer { session.close() }

        #expect(recorder.requests == [
            PromptRequest(prompt: .password(account: Self.bytes("root@destination")), attempt: 1, origin: .jump),
            PromptRequest(prompt: .password(account: Self.bytes("root@bastion")), attempt: 1, origin: .destination),
        ])
        #expect(fake.answers == ["0:x", "0:x"])
    }

    @Test("Ends the jump with the connection when a question of the jump is cancelled, and says it was at the jump")
    func endsJumpOnCancel() throws {
        let fake = try FakeSSH(#"if [ $role = jump ]; then ask "root@b's password: "; exit 0; fi; jump; serve"#)
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake, request: try Self.requestThroughJump()) { _ in .cancel })

        let main = try #require(fake.waitForStart())
        let jump = try #require(fake.jumpIdentifier)
        #expect(error.reason == .cancelled)
        #expect(error.origin == .jump)
        #expect(FakeSSH.waitForEnd(of: main))
        #expect(FakeSSH.waitForEnd(of: jump))
        #expect(fake.answers == nil)
    }

    @Test("Puts a failure on the jump when the main ssh says last that the stream of the jump closed")
    func tellsFailureOfJump() throws {
        let fake = try FakeSSH("""
            if [ $role = jump ]; then printf '%s\\n' 'bob@127.0.0.1: Permission denied (publickey).' >&2; exit 255; fi
            jump; head -c 9 > /dev/null; fail 'Connection closed by UNKNOWN port 65535'
            """)
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake, request: try Self.requestThroughJump()))

        #expect(error.reason == .permissionDenied)
        #expect(error.origin == .jump)
    }

    @Test("Puts a failure on the destination when it is not the jump that failed")
    func tellsFailureOfDestination() throws {
        let fake = try FakeSSH(#"if [ $role = jump ]; then exit 0; fi; jump; head -c 9 > /dev/null; fail 'root@127.0.0.1: Permission denied (publickey).'"#)
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake, request: try Self.requestThroughJump()))

        #expect(error.reason == .permissionDenied)
        #expect(error.origin == .destination)
    }

    @Test("Takes the jump of the configuration when the site has none, and that of the site over it")
    func choosesJump() throws {
        let fake = try FakeSSH(#"if [ $role = jump ]; then exit 0; fi; jump; serve"#)
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        try Data("Host 127.0.0.1\n  ProxyJump carol@localhost:3\n".utf8).write(to: config)
        let ofConfiguration = Recorder()
        let ofSite = Recorder()

        try connect(using: fake, configFile: config.path, recorder: ofConfiguration).get().close()
        try connect(using: fake, request: try Self.requestThroughJump("bob@localhost:2"), configFile: config.path, recorder: ofSite).get().close()

        #expect(ofConfiguration.jumps.map { $0?.account } == [try ServerAccount(user: "carol", host: "localhost", port: 3)])
        #expect(ofSite.jumps.map { $0?.account } == [try ServerAccount(user: "bob", host: "localhost", port: 2)])
        #expect(fake.jumpArguments?.suffix(4) == ["-W", "[127.0.0.1]:1", "--", "localhost"])
    }

    @Test("Tries no connection through a jump that needs a jump of its own, and says it was at the jump", arguments: [
        "Host jumping\n  HostName 127.0.0.1\n  ProxyJump other\n",
        "Host jumping\n  HostName 127.0.0.1\n  ProxyJump a,b\n",
    ])
    func refusesJumpOfJump(configuration: String) throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        try Data(configuration.utf8).write(to: config)

        let error = try failure(of: connect(using: fake, request: try Self.requestThroughJump("jumping"), configFile: config.path))

        #expect(error == ConnectionError(reason: .configurationRejected(.severalJumps), exit: nil, lines: [], origin: .jump))
        #expect(fake.arguments == nil)
    }

    @Test("Tries no connection when the configuration of the jump sets what is not accepted, and says it was at the jump")
    func refusesConfigurationOfJump() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        try Data("Host jumping\n  HostName 127.0.0.1\n  ProxyCommand /usr/bin/touch /tmp/pwn-marker\n".utf8).write(to: config)

        let error = try failure(of: connect(using: fake, request: try Self.requestThroughJump("jumping"), configFile: config.path))

        #expect(error == ConnectionError(reason: .configurationRejected(.proxyCommand), exit: nil, lines: [], origin: .jump))
        #expect(fake.arguments == nil)
    }

    @Test("Tries no connection through a jump whose command does not fit in one message to the helper, and says it was at the jump")
    func refusesJumpTooLong() throws {
        let fake = try FakeSSH(#"if [ $role = jump ]; then exit 0; fi; jump; serve"#)
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        let keys = (0..<32).map { "  IdentityFile /tmp/\($0)/" + String(repeating: "k", count: 2_048) + "\n" }.joined()
        try Data(("Host jumping\n  HostName 127.0.0.1\n" + keys).utf8).write(to: config)

        let error = try failure(of: connect(using: fake, request: try Self.requestThroughJump("jumping"), configFile: config.path))

        #expect(error == ConnectionError(reason: .configurationRejected(.jumpTooLong), exit: nil, lines: [], origin: .jump))
        #expect(fake.arguments == nil)
        #expect(fake.jumpArguments == nil)
    }

    @Test("Says what ssh wrote when the configuration cannot be read, and launches nothing")
    func reportsUnreadableConfiguration() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let config = fake.url.deletingLastPathComponent().appendingPathComponent("config")
        try Data("Host *\n  NoSuchOption yes\n".utf8).write(to: config)

        let error = try failure(of: connect(using: fake, configFile: config.path))

        guard case .configurationRejected(.sshFailed(let lines)) = error.reason else {
            Issue.record("not a configuration that failed: \(error)")
            return
        }
        #expect(lines.contains { String(decoding: $0, as: UTF8.self).lowercased().contains("nosuchoption") })
        #expect(fake.arguments == nil)
    }

    @Test("Gives the key of the site to ssh, and only that one")
    func givesKeyOfSite() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let request = ConnectionRequest(target: try Self.target(), identityFile: "/tmp/keys/100%/id")

        try connect(using: fake, request: request).get().close()

        let arguments = try #require(fake.arguments)
        #expect(arguments.filter { $0.lowercased().hasPrefix("identityfile=") } == [#"identityfile="/tmp/keys/100%%/id""#])
        #expect(arguments.contains(#"identitiesonly="yes""#))
    }

    @Test("Gives up a connection while the configuration is read, and leaves nothing the configuration launched")
    func givesUpWhileResolving() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let folder = fake.url.deletingLastPathComponent()
        let sleeper = folder.appendingPathComponent("sleeper")
        try Data("#!/bin/sh\necho $$ > \(FakeSSH.quoted(folder.appendingPathComponent("sleeper.pid").path))\nexec /bin/sleep 30\n".utf8)
            .write(to: sleeper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sleeper.path)
        let config = folder.appendingPathComponent("config")
        try Data("Match exec \"\(sleeper.path)\"\n  Port 2222\n".utf8).write(to: config)
        let cancellation = ConnectionCancellation()
        let attempt = try startConnecting(using: fake, configFile: config.path, cancellation: cancellation)
        try #require(waitUntil { fake.lines(of: "sleeper.pid") != nil })
        let pid = try #require(fake.lines(of: "sleeper.pid")?.first.flatMap { Int32($0) })
        defer { kill(pid, SIGKILL) }

        cancellation.cancel()

        let error = try failure(of: result(of: attempt))
        #expect(error == ConnectionError(reason: .cancelled, exit: nil, lines: []))
        #expect(FakeSSH.waitForEnd(of: pid, seconds: 5))
        #expect(fake.arguments == nil)
    }

    @Test("Removes the askpass socket once it is connected")
    func removesSocketOnceConnected() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }

        let session = try connect(using: fake).get()
        defer { session.close() }

        let variable = "SFTP_ASKPASS_SOCKET="
        let line = try #require(fake.environment?.first { $0.hasPrefix(variable) })
        let socket = URL(fileURLWithPath: String(line.dropFirst(variable.count)))
        #expect(socket.lastPathComponent == "s")
        #expect(!exists(socket.path))
        #expect(!exists(socket.deletingLastPathComponent().path))
    }

    @Test("Sends the fingerprint the user accepted")
    func sendsAcceptedFingerprint() throws {
        let fake = try FakeSSH(Self.hostKeyScript(expecting: Self.fingerprint))
        defer { fake.remove() }
        let recorder = Recorder()

        let session = try connect(using: fake, recorder: recorder) { _ in .accept }.get()
        defer { session.close() }

        let question = SSHPrompt(text: Self.bytes(Self.hostKeyQuestion), hint: [])
        #expect(fake.answers == ["0:\(Self.fingerprint)"])
        #expect(recorder.requests == [PromptRequest(prompt: question, attempt: 1)])
        #expect(try session.realPath(Self.bytes("/tmp")) == Self.bytes("/private/tmp"))
    }

    @Test("Reports a host key the user refused")
    func reportsRefusedHostKey() throws {
        let fake = try FakeSSH(Self.hostKeyScript(expecting: Self.fingerprint))
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake) { _ in .decline })

        #expect(error.reason == .hostKeyRejected)
        #expect(error.exit == .exited(255))
        #expect(error.lines == [Self.bytes(Self.verificationFailed)])
        #expect(fake.answers == ["0:no"])
    }

    @Test("Hands over no session once the user has refused the host key, whatever ssh does")
    func handsOverNothingAfterRefusal() throws {
        let fake = try FakeSSH("ask \(FakeSSH.quoted(Self.hostKeyQuestion)); serve")
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake) { _ in .decline })

        #expect(error.reason == .hostKeyRejected)
        #expect(error.exit != nil)
        #expect(fake.answers == ["0:no"])
    }

    @Test("Drops the connection when ssh does not take the fingerprint")
    func dropsWhenFingerprintNotTaken() throws {
        let fake = try FakeSSH(Self.hostKeyScript(expecting: Self.otherFingerprint))
        defer { fake.remove() }
        let recorder = Recorder()

        let error = try failure(of: connect(using: fake, recorder: recorder) { _ in .accept })

        #expect(error.reason == .hostKeyNotAccepted)
        #expect(error.exit == .signaled(SIGTERM))
        #expect(recorder.requests.count == 1)
        #expect(fake.answers == ["0:\(Self.fingerprint)"])
    }

    @Test("Hands the password to ssh")
    func handsPassword() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let recorder = Recorder()

        let session = try connect(using: fake, recorder: recorder) { _ in .text(Self.bytes("hunter2")) }.get()
        defer { session.close() }

        #expect(fake.answers == ["0:hunter2"])
        #expect(recorder.requests.map(\.prompt) == [.password(account: Self.bytes("root@192.168.1.10"))])
    }

    @Test("Tells the application that a prompt is being repeated")
    func numbersRepeatedPrompt() throws {
        let fake = try FakeSSH("\(Self.askPassword); \(Self.askPassword); serve")
        defer { fake.remove() }
        let recorder = Recorder()

        let session = try connect(using: fake, recorder: recorder) { request in
            .text(Self.bytes("try \(request.attempt)"))
        }.get()
        defer { session.close() }

        #expect(recorder.requests.map(\.attempt) == [1, 2])
        #expect(fake.answers == ["0:try 1", "0:try 2"])
    }

    @Test("Sends nothing when the user cancels a password")
    func sendsNothingOnCancel() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake) { _ in .cancel })

        #expect(error.reason == .cancelled)
        #expect(error.exit == .signaled(SIGTERM))
        #expect(fake.answers == nil)
    }

    @Test("Answers the helper only once an ssh that will not end when asked to is gone")
    func waitsForStubbornSSH() throws {
        let fake = try FakeSSH("trap '' TERM; \(Self.askPassword); serve")
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake) { _ in .cancel })

        #expect(error.reason == .cancelled)
        #expect(error.exit == .signaled(SIGKILL))
        #expect(fake.answers == nil)
    }

    @Test("Launches nothing for a connection that was given up before it started")
    func launchesNothingOnceGivenUp() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let cancellation = ConnectionCancellation()
        cancellation.cancel()

        let error = try failure(of: connect(using: fake, cancellation: cancellation))

        #expect(error == ConnectionError(reason: .cancelled, exit: nil, lines: []))
        #expect(fake.arguments == nil)
    }

    @Test("Launches nothing for a connection given up once the configuration is read, and says it was cancelled")
    func launchesNothingWhenGivenUpAfterReading() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let cancellation = ConnectionCancellation()

        let error = try failure(of: result(of: startConnecting(
            using: fake,
            cancellation: cancellation,
            onResolved: { cancellation.cancel() }
        )))

        #expect(error == ConnectionError(reason: .cancelled, exit: nil, lines: []))
        #expect(fake.resolveArguments != nil)
        #expect(fake.arguments == nil)
    }

    @Test("Gives up a connection that is waiting for the server")
    func givesUpWhileWaiting() throws {
        let fake = try FakeSSH("exec sleep 30")
        defer { fake.remove() }
        let cancellation = ConnectionCancellation()
        let attempt = try startConnecting(using: fake, cancellation: cancellation)
        try #require(fake.waitForStart() != nil)

        cancellation.cancel()

        let error = try failure(of: result(of: attempt))
        #expect(error == ConnectionError(reason: .cancelled, exit: .signaled(SIGTERM), lines: []))
    }

    @Test("Gives up a connection with a question open, and returns only once ssh no longer exists")
    func givesUpAtQuestion() throws {
        let fake = try FakeSSH("trap '' TERM; \(Self.askPassword); serve")
        defer { fake.remove() }
        let recorder = Recorder()
        let cancellation = ConnectionCancellation()
        let typed = Latch<Bool>()
        defer { typed.set(true) }
        let attempt = try startConnecting(using: fake, recorder: recorder, cancellation: cancellation, reply: { _ in
            _ = typed.wait(until: Date().addingTimeInterval(30))
            return .text(Self.bytes("hunter2"))
        })
        let pid = try #require(fake.waitForStart())
        let deadline = Date().addingTimeInterval(10)
        while recorder.requests.isEmpty, Date() < deadline {
            usleep(10_000)
        }
        try #require(recorder.requests.count == 1)

        cancellation.cancel()
        let isRunning = FakeSSH.isRunning(pid)
        // The helper keeps the error output of ssh open until its question is answered.
        typed.set(true)

        let error = try failure(of: result(of: attempt))
        #expect(!isRunning)
        #expect(error.reason == .cancelled)
        #expect(error.exit == .signaled(SIGKILL))
        #expect(fake.answers == nil)
    }

    @Test("Ends the ssh of a session it has handed over when the connection is given up, and returns only once ssh no longer exists")
    func endsEstablishedSession() throws {
        let fake = try FakeSSH("trap '' TERM; serve")
        defer { fake.remove() }
        let cancellation = ConnectionCancellation()
        let session = try connect(using: fake, cancellation: cancellation).get()
        defer { session.close() }
        let pid = try #require(fake.waitForStart())
        #expect(try session.realPath(Self.bytes("/tmp")) == Self.bytes("/private/tmp"))

        cancellation.cancel()
        let isRunning = FakeSSH.isRunning(pid)

        #expect(!isRunning)
        #expect(throws: (any Error).self) { try session.realPath(Self.bytes("/tmp")) }
    }

    @Test("Hands over no session once the connection has been given up, whatever ssh does")
    func handsOverNoSessionOnceGivenUp() throws {
        // An ssh that will not end when asked to, and that greets when the test tells it to, by making a file.
        let wait = #"i=0; while [ ! -e "$here/go" ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i + 1)); done"#
        let fake = try FakeSSH("trap '' TERM; \(wait); serve")
        defer { fake.remove() }
        let cancellation = ConnectionCancellation()
        let attempt = try startConnecting(using: fake, cancellation: cancellation)
        try #require(fake.waitForStart() != nil)
        let givenUp = Latch<Bool>()
        Thread.detachNewThread {
            cancellation.cancel()
            givenUp.set(true)
        }
        try #require(waitUntil { cancellation.isCancelled })

        try Data().write(to: fake.url.deletingLastPathComponent().appendingPathComponent("go"))

        let error = try failure(of: result(of: attempt))
        #expect(error.reason == .cancelled)
        #expect(givenUp.wait(until: Date().addingTimeInterval(10)) == true)
    }

    @Test("Reports what was decided at a question even if the connection is given up after it")
    func prefersQuestionToGivingUp() throws {
        let fake = try FakeSSH(#"ask \#(FakeSSH.quoted(Self.hostKeyQuestion)); echo asked >&2; exec sleep 30"#)
        defer { fake.remove() }
        let cancellation = ConnectionCancellation()
        let attempt = try startConnecting(
            using: fake,
            cancellation: cancellation,
            onLine: { _ in cancellation.cancel() },
            reply: { _ in .decline }
        )

        let error = try failure(of: result(of: attempt))

        #expect(error.reason == .hostKeyRejected)
        #expect(error.exit == .signaled(SIGTERM))
        #expect(fake.answers == ["0:no"])
    }

    @Test("Drops the connection instead of sending an answer ssh would cut short")
    func dropsOnUnsendableAnswer() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake) { _ in .text(Self.bytes("hunter\n2")) })

        #expect(error.reason == .unsendableAnswer)
        #expect(fake.answers == nil)
    }

    @Test("Forwards the answer to a prompt it does not recognise")
    func forwardsUnknownPrompt() throws {
        let fake = try FakeSSH(#"ask "Enter PIN for ED25519-SK key /k: "; serve"#)
        defer { fake.remove() }
        let recorder = Recorder()

        let session = try connect(using: fake, recorder: recorder) { _ in .text(Self.bytes("1234")) }.get()
        defer { session.close() }

        #expect(recorder.requests.map(\.prompt) == [.unknown(text: Self.bytes("Enter PIN for ED25519-SK key /k: "))])
        #expect(fake.answers == ["0:1234"])
    }

    @Test("Tells once how ssh ended when it ends by itself after handing over the session, after its last line")
    func tellsEndOfEstablishedSSH() throws {
        // An ssh that serves until the test makes a file, and then ends with status 3. Its last
        // line comes a second later, from a child that keeps the error output, as a helper can;
        // the child is made to ignore the request to end that the group gets once the stream is over.
        let wait = #"i=0; while [ ! -e "$here/go" ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i + 1)); done"#
        let last = #"trap '' TERM; (sleep 1; echo "last words" >&2) >/dev/null </dev/null &"#
        let fake = try FakeSSH("serve <&0 & child=$!; \(wait); kill $child; wait $child; \(last) exit 3")
        defer { fake.remove() }
        let exits = Exits()
        let recorder = Recorder()
        let linesWhenTold = Latch<[[UInt8]]>()
        let session = try result(of: startConnecting(using: fake, recorder: recorder, onExit: { exit in
            linesWhenTold.set(recorder.lines)
            exits.add(exit)
        })).get()
        defer { session.close() }
        #expect(try session.realPath(Self.bytes("/tmp")) == Self.bytes("/private/tmp"))
        #expect(exits.count == 0)

        try Data().write(to: fake.url.deletingLastPathComponent().appendingPathComponent("go"))

        #expect(exits.first.wait(until: Date().addingTimeInterval(5)) == .exited(3))
        #expect(linesWhenTold.wait(until: Date())?.last == Self.bytes("last words"))
        Thread.sleep(forTimeInterval: 0.5)
        #expect(exits.count == 1)
        #expect(!exits.onConnectingThread)
    }

    @Test("Tells once how ssh ended when the established connection is given up")
    func tellsEndOfGivenUpSSH() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let exits = Exits()
        let cancellation = ConnectionCancellation()
        let session = try result(of: startConnecting(using: fake, cancellation: cancellation, onExit: exits.add)).get()
        defer { session.close() }

        cancellation.cancel()

        #expect(exits.first.wait(until: Date().addingTimeInterval(5)) == .signaled(SIGTERM))
        Thread.sleep(forTimeInterval: 0.5)
        #expect(exits.count == 1)
        #expect(!exits.onConnectingThread)
    }

    @Test("Tells nothing about how ssh ended when the connection was never established", arguments: [
        #"fail "root@192.168.1.10: Permission denied (publickey).""#,
        #"echo "Welcome to my server"; serve"#,
        "exit 0",
    ])
    func tellsNothingWithoutSession(body: String) throws {
        let fake = try FakeSSH(body)
        defer { fake.remove() }
        let exits = Exits()

        _ = try failure(of: result(of: startConnecting(using: fake, onExit: exits.add)))

        #expect(exits.first.wait(until: Date().addingTimeInterval(1)) == nil)
    }

    @Test("Tells nothing about how ssh ended when the connection was dropped at a question, though ssh greeted")
    func tellsNothingAfterDroppedQuestion() throws {
        let fake = try FakeSSH("ask \(FakeSSH.quoted(Self.hostKeyQuestion)); serve")
        defer { fake.remove() }
        let exits = Exits()

        let error = try failure(of: result(of: startConnecting(using: fake, onExit: exits.add) { _ in .decline }))

        #expect(error.reason == .hostKeyRejected)
        #expect(exits.first.wait(until: Date().addingTimeInterval(1)) == nil)
    }

    @Test("Explains a failure before the greeting")
    func explainsEarlyFailure() throws {
        let line = "root@192.168.1.10: Permission denied (publickey)."
        let fake = try FakeSSH(#"fail "\#(line)""#)
        defer { fake.remove() }
        let recorder = Recorder()

        let error = try failure(of: connect(using: fake, recorder: recorder))

        #expect(error.reason == .permissionDenied)
        #expect(error.exit == .exited(255))
        #expect(error.lines == [Self.bytes(line)])
        #expect(recorder.lines == [Self.bytes(line)])
    }

    @Test("Explains by what ssh wrote why it ended after taking the first packet", arguments: [
        (#"fail "subsystem request failed on channel 0""#, ConnectionError.Reason.noSFTPSubsystem, 255),
        (#"fail "ssh: connect to host 192.168.1.10 port 22: Connection refused""#, .unreachable, 255),
        (#"echo "@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @" >&2; fail "Host key verification failed.""#, .sshFailed, 255),
        ("exit 3", .sshFailed, 3),
    ] as [(String, ConnectionError.Reason, Int32)])
    func explainsFailureAfterFirstPacket(body: String, reason: ConnectionError.Reason, status: Int32) throws {
        let fake = try FakeSSH("head -c 9 > /dev/null; \(body)")
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake))

        #expect(error.reason == reason)
        #expect(error.exit == .exited(status))
    }

    @Test("Gives an ssh that has stopped talking the time to end, and tells how it ended")
    func givesSSHTimeToEnd() throws {
        // An ssh that stops talking and, told to end, takes a moment to do it.
        let fake = try FakeSSH("""
            trap 'kill $child; sleep 0.3; exit 7' TERM
            head -c 9 > /dev/null
            sleep 30 > /dev/null 2>&1 & child=$!
            exec 1>&-
            wait
            """)
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake))

        #expect(error == ConnectionError(reason: .sshFailed, exit: .exited(7), lines: []))
    }

    @Test("Explains a server that prints text before the greeting")
    func explainsTextBeforeGreeting() throws {
        let fake = try FakeSSH(#"echo "Welcome to my server"; serve"#)
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake))

        #expect(error.reason == .notSFTP)
        #expect(error.exit != nil)
        #expect(error.lines.isEmpty)
    }

    @Test("Asks nothing more once the greeting has failed")
    func asksNothingAfterFailedGreeting() throws {
        let fake = try FakeSSH(#"trap '' TERM; echo "Welcome to my server"; sleep 0.5; ask "late: ""#)
        defer { fake.remove() }
        let recorder = Recorder()

        let error = try failure(of: connect(using: fake, recorder: recorder) { _ in .text(Self.bytes("typed")) })

        #expect(error.reason == .notSFTP)
        #expect(recorder.requests.isEmpty)
        // Its helper finds nobody to ask, and ends it before it sees the helper fail.
        #expect(fake.answers == nil)
    }

    @Test("Explains a greeting that is not one of SFTP", arguments: [
        [0, 0, 0, 0],
        [0, 0, 0, 1, 99],
        [0, 0, 0, 16, 2],
        [0, 0, 0, 17, 101, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    ] as [[UInt8]])
    func explainsBrokenGreeting(greeting: [UInt8]) throws {
        let fake = try FakeSSH(Self.answering(greeting))
        defer { fake.remove() }

        let error = try failure(of: connect(using: fake))

        #expect(error.reason == .notSFTP)
        #expect(error.exit != nil)
    }

    @Test("Passes on the error of a server that speaks another version of SFTP")
    func passesOnOtherVersion() throws {
        let fake = try FakeSSH(Self.answering([0, 0, 0, 5, 2, 0, 0, 0, 4]))
        defer { fake.remove() }

        #expect(throws: SFTPError.unsupportedVersion(4)) {
            try connect(using: fake).get().close()
        }
    }

    @Test("Refuses to start without its helper", arguments: ["missing", "folder", "plain file", "not a file"])
    func refusesWithoutHelper(kind: String) throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-helper-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plainFile = folder.appendingPathComponent("plain")
        try Data("#!/bin/sh\n".utf8).write(to: plainFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plainFile.path)
        let helper: URL
        switch kind {
        case "folder":
            helper = folder
        case "plain file":
            helper = plainFile
        case "not a file":
            helper = try #require(URL(string: "https://example.com/bin/sh"))
        default:
            helper = folder.appendingPathComponent("missing")
        }

        let error = try failure(of: connect(using: fake, askpassURL: helper))

        #expect(error == ConnectionError(reason: .helperMissing, exit: nil, lines: []))
        #expect(fake.arguments == nil)
    }

    @Test("Passes on the error of an ssh that cannot be launched")
    func passesOnLaunchFailure() throws {
        let fake = try FakeSSH("serve")
        fake.remove()

        let result = try connect(using: fake)

        #expect(throws: CocoaError.self) {
            try result.get().close()
        }
    }

    @Test("Leaves the password out of everything it reports")
    func leavesPasswordOut() throws {
        let fake = try FakeSSH(#"\#(Self.askPassword); fail "Permission denied""#)
        defer { fake.remove() }
        let recorder = Recorder()

        let error = try failure(of: connect(using: fake, recorder: recorder) { _ in .text(Self.bytes("hunter2")) })

        let reported = ["\(error)", String(reflecting: error)]
            + error.lines.map { String(decoding: $0, as: UTF8.self) }
            + recorder.lines.map { String(decoding: $0, as: UTF8.self) }
            + (fake.arguments ?? [])
            + (fake.environment ?? [])
        #expect(error.reason == .permissionDenied)
        #expect(fake.answers == ["0:hunter2"])
        #expect(!reported.contains { $0.contains("hunter2") })
    }

    @Test("Keeps a bounded amount of what ssh writes, and hands all of it to the application")
    func keepsBoundedLines() throws {
        let fake = try FakeSSH(#"head -c 1000000 /dev/zero | tr '\0' x >&2; echo >&2; fail "Permission denied""#)
        defer { fake.remove() }
        let recorder = Recorder()

        let error = try failure(of: connect(using: fake, recorder: recorder))

        #expect(error.reason == .permissionDenied)
        #expect(error.lines.last == Self.bytes("Permission denied"))
        #expect(error.lines.count >= 2)
        #expect(error.lines.reduce(0) { $0 + $1.count } <= 64 * 1024)
        #expect(recorder.lines.reduce(0) { $0 + $1.count } == 1_000_000 + "Permission denied".utf8.count)
    }
}
