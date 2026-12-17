// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Connection model", .timeLimit(.minutes(2)))
@MainActor
struct ConnectionModelTests {
    private static let target = "root@127.0.0.1:1"
    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    private static let hostKeyQuestion = [
        "The authenticity of host '127.0.0.1 (127.0.0.1)' can't be established.",
        "ED25519 key fingerprint is: \(fingerprint)",
        "This key is not known by any other names.",
        "Are you sure you want to continue connecting (yes/no/[fingerprint])? ",
    ].joined(separator: "\n")
    private static let askPassword = "ask \(FakeSSH.quoted("root@127.0.0.1's password: "))"
    private static let askPassphrase = "ask \(FakeSSH.quoted("Enter passphrase for key '/Users/u/.ssh/id_ed25519': "))"

    private struct Parts {
        let model: ConnectionModel
        let pane: PaneModel
        let worker: Worker
    }

    private static func parts(
        _ fake: FakeSSH,
        sshURL: URL? = nil,
        secrets: (any SecretStore)? = nil,
        canSendUnasked: Bool? = nil,
        logInterval: TimeInterval = 0.1
    ) throws -> Parts {
        let worker = Worker(name: "connection-test")
        let pane = PaneModel(worker: worker)
        let model = ConnectionModel(
            askpassURL: try builtProduct("sftp-askpass"),
            sshURL: sshURL ?? fake.url,
            knownHosts: fake.knownHosts,
            secrets: secrets,
            canSendUnasked: canSendUnasked,
            pane: pane,
            logInterval: logInterval
        )
        return Parts(model: model, pane: pane, worker: worker)
    }

    // What `root@127.0.0.1:1` resolves to when no configuration changes anything.
    private static func plainArguments(_ fake: FakeSSH) throws -> [String] {
        let resolved = ResolvedHost(
            account: try ServerAccount(user: "root", host: "127.0.0.1", port: 1),
            options: [], jump: nil, unapplied: [], configurationChoseAccount: false
        )
        return SSHCommand.arguments(for: resolved, knownHosts: fake.knownHosts, askpassURL: try builtProduct("sftp-askpass"))
    }

    private static var accountName: String {
        String(cString: getpwuid(getuid())!.pointee.pw_name)
    }

    private static func eventually(seconds: TimeInterval = 30, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private static func question(of model: ConnectionModel) -> PromptQuestion? {
        guard case .asking(_, let question) = model.state else {
            return nil
        }
        return question
    }

    private static func isAsked(
        _ model: ConnectionModel,
        where isWanted: (PromptQuestion) -> Bool = { _ in true }
    ) async -> Bool {
        if await eventually({ question(of: model).map(isWanted) ?? false }) {
            return true
        }
        // Without this the test would wait for ever for a connection that is waiting for an answer.
        await model.disconnect()
        return false
    }

    private static func failure(of model: ConnectionModel) -> ConnectionFailure? {
        switch model.state {
        case .failed(_, let failure), .lost(_, let failure):
            failure
        default:
            nil
        }
    }

    private static func isLost(_ model: ConnectionModel) -> Bool {
        if case .lost = model.state {
            return true
        }
        return false
    }

    // As the server tells it: URL would take /private off the front of a path in the temporary folder.
    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else {
            return path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @Test("Launches nothing for text that is not a place to connect to, and says why")
    func refusesInvalidTarget() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        await parts.model.connect(typed: "-oProxyCommand=x")

        #expect(parts.model.targetError != nil)
        #expect(parts.model.state == .disconnected)
        #expect(parts.model.log.lines.isEmpty)
        #expect(!parts.model.canReconnect)
        #expect(fake.arguments == nil)

        await parts.model.connect(typed: Self.target)
        #expect(parts.model.targetError == nil)
        #expect(parts.model.state == .connected(target: Self.target))
        await parts.model.disconnect()
    }

    @Test("Gives the command that removes the saved key of the last place connected to")
    func givesKeyRemovalCommand() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        #expect(parts.model.keyRemovalCommand == nil)

        await parts.model.connect(typed: Self.target)
        await parts.model.disconnect()

        #expect(parts.model.keyRemovalCommand == "ssh-keygen -R '[127.0.0.1]:1'")
    }

    @Test("Names the server in the command that removes its saved key as ssh was given it, not as it was typed", arguments: [
        ("root@raspi:1", "[127.0.0.1]:1"),
        ("root@raspi:22", "127.0.0.1"),
    ])
    func givesKeyRemovalCommandOfResolvedHost(typed: String, name: String) async throws {
        let resolving = #"if [ "$2" = none ]; then \#(FakeSSH.resolvesPlainly); else exec /usr/bin/ssh -F none -o HostName=127.0.0.1 "$@"; fi"#
        let fake = try FakeSSH("serve", resolving: resolving)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        await parts.model.connect(typed: typed)
        await parts.model.disconnect()

        #expect(parts.model.keyRemovalCommand == "ssh-keygen -R '\(name)'")
    }

    @Test("Connects without questions, lists the home directory of the server, and logs the command first")
    func connects() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        await parts.model.connect(typed: Self.target)

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(parts.pane.isAttached)
        #expect(parts.pane.pathText == Self.realPath(FileManager.default.currentDirectoryPath))
        #expect(!parts.pane.items.isEmpty)
        // The files of known hosts go between quotes, so the shell takes the word whole.
        let arguments = try Self.plainArguments(fake).map { $0.contains("\"") ? "'\($0)'" : $0 }
        #expect(parts.model.log.lines.first?.text == ([fake.url.path] + arguments).joined(separator: " "))
        #expect(parts.model.log.lines.first?.source == .command)
        #expect(parts.model.log.lines.dropFirst().first?.text == "Resolved root@127.0.0.1:1 to root@127.0.0.1:1")
        #expect(parts.model.log.lines.dropFirst(2).first?.text.hasPrefix("SFTP version 3") == true)
        #expect(parts.model.resolvedDestination == nil)
        #expect(parts.model.log.lines.contains { $0.source == .event && $0.text.hasPrefix("SFTP version 3") })
        #expect(parts.model.log.lines.contains { $0.source == .event && $0.text.contains(#""limits@openssh.com"="1""#) })
        #expect(parts.model.canReconnect)

        await parts.model.disconnect()
    }

    @Test("Asks for a password and connects with the answer, which shows nowhere")
    func asksForPassword() async throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        #expect(Self.question(of: parts.model)?.kind == .password(account: "root@127.0.0.1", keySetAside: false))
        parts.model.answer(.text("hunter2"))
        #expect(parts.model.state == .connecting(target: Self.target))
        await connecting.value

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(fake.answers == ["0:hunter2"])
        var dumped = ""
        dump(parts.model, to: &dumped)
        #expect(!dumped.contains("hunter2"))
        #expect(!parts.model.log.lines.contains { $0.text.contains("hunter2") })

        await parts.model.disconnect()
    }

    @Test("Fails as rejected when the key of a new server is not trusted")
    func rejectsHostKey() async throws {
        let fake = try FakeSSH("""
            ask \(FakeSSH.quoted(Self.hostKeyQuestion))
            [ "$answer" = \(FakeSSH.quoted(Self.fingerprint)) ] || fail "Host key verification failed."
            serve
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        #expect(Self.question(of: parts.model)?.kind == .newHostKey(
            host: "127.0.0.1",
            keyType: "ED25519",
            fingerprint: Self.fingerprint,
            otherLines: ["This key is not known by any other names."]
        ))
        parts.model.answer(.decline)
        await connecting.value

        #expect(Self.failure(of: parts.model)?.reason == .hostKeyRejected)
        #expect(!parts.pane.isAttached)
        #expect(parts.model.log.lines.last?.source == .event)
    }

    @Test("Says the key was set aside when a password is asked right after an empty passphrase")
    func tellsKeySetAside() async throws {
        let fake = try FakeSSH("\(Self.askPassphrase); \(Self.askPassword); serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        let first = try #require(Self.question(of: parts.model))
        #expect(first.kind == .passphrase(keyPath: "/Users/u/.ssh/id_ed25519"))
        parts.model.answer(.text(""))
        #expect(await Self.isAsked(parts.model) { $0.id != first.id })
        #expect(Self.question(of: parts.model)?.kind == .password(account: "root@127.0.0.1", keySetAside: true))
        parts.model.answer(.text("x"))
        await connecting.value

        #expect(parts.model.state == .connected(target: Self.target))
        await parts.model.disconnect()
    }

    @Test("Gives an answer only to the question it was meant for")
    func answersOnlyItsQuestion() async throws {
        let fake = try FakeSSH("\(Self.askPassphrase); \(Self.askPassword); serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        let first = try #require(Self.question(of: parts.model))
        parts.model.answer(.text("first"), to: first.id)
        #expect(await Self.isAsked(parts.model) { $0.id != first.id })
        let second = try #require(Self.question(of: parts.model))
        parts.model.answer(.text("meant for the first"), to: first.id)
        #expect(parts.model.state == .asking(target: Self.target, question: second))
        parts.model.answer(.text("second"), to: second.id)
        await connecting.value

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(fake.answers == ["0:first", "0:second"])
        await parts.model.disconnect()
    }

    @Test("Numbers the questions of a connection apart from those of the one before, whose answers do nothing")
    func numbersQuestionsAcrossConnections() async throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let first = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        let old = try #require(Self.question(of: parts.model))
        parts.model.answer(.cancel, to: old.id)
        await first.value
        #expect(parts.model.state == .disconnected)

        let second = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        let new = try #require(Self.question(of: parts.model))
        #expect(new.id != old.id)
        parts.model.answer(.text("typed for the first connection"), to: old.id)
        #expect(parts.model.state == .asking(target: Self.target, question: new))
        parts.model.answer(.text("second"), to: new.id)
        await second.value

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(fake.answers == ["0:second"])
        await parts.model.disconnect()
    }

    @Test("Takes the question off the screen when the connection fails under it, and a late answer does nothing")
    func retiresQuestionOnFailure() async throws {
        let fake = try FakeSSH("""
            "$SSH_ASKPASS" \(FakeSSH.quoted("root@127.0.0.1's password: ")) > "$here/late" &
            echo $! > "$here/helper"
            \(FakeSSH.waitFor("go"))
            fail "boom"
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        try fake.touch("go")
        await connecting.value

        #expect(Self.failure(of: parts.model)?.details.contains("boom") == true)
        parts.model.answer(.text("late"))
        #expect(Self.failure(of: parts.model)?.details.contains("boom") == true)
        let helper = try #require(fake.lines(of: "helper")?.first.flatMap { Int32($0) })
        #expect(await Self.eventually { !FakeSSH.isRunning(helper) })
        #expect(fake.lines(of: "late") == [])
    }

    @Test("Shows a notice of ssh in the log and in the window without asking anything")
    func showsNotice() async throws {
        let fake = try FakeSSH("ask 'Welcome to the server' none; serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        await parts.model.connect(typed: Self.target)

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(await Self.eventually { parts.model.notice != nil })
        #expect(parts.model.notice?.lines == ["Welcome to the server"])
        #expect(parts.model.log.lines.contains { $0.source == .ssh && $0.text == "Welcome to the server" })

        await parts.model.disconnect()
    }

    @Test("Gives up a connection that is being established, and returns once its ssh is gone, with no error")
    func disconnectsWhileConnecting() async throws {
        let fake = try FakeSSH("exec sleep 20")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.eventually { fake.lines(of: "pid") != nil })
        let pid = try #require(fake.waitForStart())
        await parts.model.disconnect()

        #expect(!FakeSSH.isRunning(pid))
        await connecting.value
        #expect(parts.model.state == .disconnected)
        #expect(!parts.pane.isAttached)
    }

    @Test("Keeps one connection when asked to connect twice in a row, or while connected")
    func keepsOneConnection() async throws {
        let fake = try FakeSSH("""
            echo $$ >> "$here/pids"
            if [ ! -e "$here/first" ]; then : > "$here/first"; exec sleep 20; fi
            serve
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let first = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.eventually { fake.lines(of: "pids")?.count == 1 })
        let second = Task { await parts.model.connect(typed: Self.target) }
        await first.value
        await second.value

        #expect(parts.model.state == .connected(target: Self.target))
        let pids = try #require(fake.lines(of: "pids")).compactMap { Int32($0) }
        #expect(pids.count == 2)
        #expect(!FakeSSH.isRunning(pids[0]))
        #expect(FakeSSH.isRunning(pids[1]))

        await parts.model.connect(typed: Self.target)

        #expect(parts.model.state == .connected(target: Self.target))
        let after = try #require(fake.lines(of: "pids")).compactMap { Int32($0) }
        #expect(after.count == 3)
        #expect(!FakeSSH.isRunning(after[1]))
        #expect(parts.pane.isAttached)

        await parts.model.disconnect()
        #expect(!FakeSSH.isRunning(after[2]))
    }

    @Test("Launches the next ssh only once the one before is gone, even one that is slow to end")
    func waitsForPreviousSSH() async throws {
        let fake = try FakeSSH("""
            for p in $(cat "$here/pids" 2>/dev/null); do kill -0 "$p" 2>/dev/null && echo "$p" >> "$here/overlap"; done
            echo $$ >> "$here/pids"
            trap '' TERM
            serve
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        await parts.model.connect(typed: Self.target)

        await parts.model.connect(typed: Self.target)

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(fake.lines(of: "pids")?.count == 2)
        #expect(fake.lines(of: "overlap") == nil)
        await parts.model.disconnect()
    }

    @Test("Says the connection is lost when ssh ends by itself, with how it ended and its last lines")
    func losesConnectionWhenSSHEnds() async throws {
        let fake = try FakeSSH("""
            ( \(FakeSSH.waitFor("go")); pkill -x -P $$ sftp-server ) >/dev/null 2>&1 </dev/null &
            /usr/libexec/sftp-server
            i=0; while [ $i -lt 30 ]; do echo "line $i" >&2; i=$((i+1)); done
            exit 255
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        await parts.model.connect(typed: Self.target)
        let rows = parts.pane.items.count

        try fake.touch("go")

        #expect(await Self.eventually(seconds: 5) { Self.isLost(parts.model) })
        let failure = try #require(Self.failure(of: parts.model))
        #expect(failure.exit == .exited(255))
        #expect(failure.details == (10..<30).map { "line \($0)" })
        #expect(parts.pane.isStale)
        #expect(parts.pane.items.count == rows)
        #expect(parts.model.log.lines.suffix(2).map(\.text) == ["line 29", "Connection lost; ssh exited with status 255"])

        await parts.model.disconnect()
        #expect(parts.model.state == .disconnected)
    }

    @Test("Keeps 64 KiB of the last lines of ssh at most for a lost connection, however long they are")
    func boundsLastLines() async throws {
        let fake = try FakeSSH("""
            ( \(FakeSSH.waitFor("go")); pkill -x -P $$ sftp-server ) >/dev/null 2>&1 </dev/null &
            /usr/libexec/sftp-server
            i=0; while [ $i -lt 30 ]; do printf '%05000d\\n' $i >&2; i=$((i+1)); done
            exit 255
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        await parts.model.connect(typed: Self.target)
        #expect(ConnectionModel.lostBytesKept == 64 * 1_024)

        try fake.touch("go")

        #expect(await Self.eventually(seconds: 5) { Self.isLost(parts.model) })
        let failure = try #require(Self.failure(of: parts.model))
        #expect(failure.details == (17..<30).map { String(repeating: "0", count: 4_998) + String($0) })
        await parts.model.disconnect()
    }

    @Test("Ends ssh before answering when given up at a question, even an ssh that ignores the request to end")
    func disconnectsAtQuestion() async throws {
        let fake = try FakeSSH("trap '' TERM; \(Self.askPassword); serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        let pid = try #require(fake.waitForStart())
        await parts.model.disconnect()

        #expect(!FakeSSH.isRunning(pid))
        #expect(fake.answers == nil)
        await connecting.value
        #expect(parts.model.state == .disconnected)
    }

    @Test("Reconnects to the same server and opens the remote pane where it was")
    func reconnects() async throws {
        let fake = try FakeSSH("""
            if [ -e "$here/second" ]; then \(FakeSSH.waitFor("go")); fi
            : > "$here/second"
            serve
            """)
        defer { fake.remove() }
        let created = FileManager.default.temporaryDirectory
            .appendingPathComponent("reconnect-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: false)
        let folder = URL(fileURLWithPath: Self.realPath(created.path))
        defer { try? FileManager.default.removeItem(at: created) }
        try Data().write(to: folder.appendingPathComponent("marker"))
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        await parts.model.connect(typed: Self.target)
        await parts.pane.go(toTyped: folder.path)
        #expect(parts.pane.pathText == folder.path)
        kill(try #require(fake.waitForStart()), SIGTERM)
        #expect(await Self.eventually(seconds: 5) { Self.isLost(parts.model) })

        let reconnecting = Task { await parts.model.reconnect() }
        #expect(await Self.eventually { parts.model.state == .connecting(target: Self.target) })
        #expect(parts.pane.items.map(\.displayName) == ["marker"])
        #expect(parts.pane.isStale)
        try fake.touch("go")
        await reconnecting.value

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(parts.pane.pathText == folder.path)
        #expect(parts.pane.items.map(\.displayName) == ["marker"])
        #expect(!parts.pane.isStale)

        await parts.model.disconnect()
    }

    @Test("Says the connection is lost when a request of the pane finds it closed, before ssh has ended")
    func losesConnectionOnRequest() async throws {
        let fake = try FakeSSH("""
            trap '' TERM
            ( \(FakeSSH.waitFor("go")); pkill -KILL -x -P $$ sftp-server ) >/dev/null 2>&1 </dev/null &
            /usr/libexec/sftp-server
            : > "$here/ended"
            exec sleep 20 >&-
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        await parts.model.connect(typed: Self.target)
        let pid = try #require(fake.waitForStart())
        #expect(parts.model.state == .connected(target: Self.target))

        try fake.touch("go")
        #expect(await Self.eventually { fake.lines(of: "ended") != nil })
        await parts.pane.refresh()

        #expect(Self.isLost(parts.model))
        #expect(parts.pane.isStale)
        // With the machine busy, the two seconds ssh is given to end may have passed already. While it runs, how it ended
        // cannot have reached this thread: the loss was told by the request.
        let running = FakeSSH.isRunning(pid)
        if running {
            #expect(Self.failure(of: parts.model)?.exit == nil)
        }
        // The session closed the connection: ssh ignores the request to end, and is killed two seconds later.
        #expect(await Self.eventually { Self.failure(of: parts.model)?.exit == .signaled(SIGKILL) })
        if running {
            #expect(parts.model.log.lines.last?.text == "ssh was ended by signal \(SIGKILL)")
        }

        await parts.model.disconnect()
        #expect(!FakeSSH.isRunning(pid))
        #expect(parts.model.state == .disconnected)
    }

    @Test("Does not take a connection given up on purpose for a lost one")
    func disconnectsOnPurpose() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        await parts.model.connect(typed: Self.target)

        await parts.model.disconnect()
        try? await Task.sleep(for: .milliseconds(500))

        #expect(parts.model.state == .disconnected)
        #expect(!parts.pane.isAttached)
        #expect(parts.pane.items.isEmpty)
        #expect(parts.model.log.lines.last?.text == "Disconnected")
    }

    @Test("Keeps the main thread free while ssh says nothing")
    func keepsMainThreadFree() async throws {
        let fake = try FakeSSH("""
            \(FakeSSH.waitFor("go"))
            if [ -e "$here/go" ]; then fail 'answered'; fi
            fail 'not answered'
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        // ssh waits for a file made on the main thread, which can only while connecting does not block it.
        Thread {
            _ = fake.waitForStart()
            DispatchQueue.main.async { try? fake.touch("go") }
        }.start()

        await parts.model.connect(typed: Self.target)

        #expect(Self.failure(of: parts.model)?.details.last == "answered")
    }

    @Test("Shows no error when the person gives up at a question")
    func cancelsAtQuestion() async throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        let pid = try #require(fake.waitForStart())
        parts.model.answer(.cancel)
        await connecting.value

        #expect(parts.model.state == .disconnected)
        #expect(!FakeSSH.isRunning(pid))
        #expect(parts.model.canReconnect)
    }

    @Test("Names an IPv6 server between brackets")
    func namesIPv6Server() async throws {
        let fake = try FakeSSH("exec sleep 20")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: "root@[::1]:1") }
        #expect(await Self.eventually { fake.arguments != nil })

        // What the configuration resolved to reaches the main thread on its own, around the launch.
        #expect(await Self.eventually { parts.model.state == .connecting(target: "root@[::1]:1") })
        #expect(fake.arguments?.last(where: { $0 != "sftp" }) == "::1")
        await parts.model.disconnect()
        await connecting.value
    }

    @Test("Logs the command so that a shell takes each word as it is, quotes included")
    func quotesCommand() async throws {
        let fake = try FakeSSH("exec sleep 20")
        defer { fake.remove() }
        let link = fake.url.deletingLastPathComponent().appendingPathComponent("it's ssh")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fake.url)
        let parts = try Self.parts(fake, sshURL: link)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.eventually { fake.arguments != nil })

        let quoted = "'" + link.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let arguments = try Self.plainArguments(fake).map { $0.contains("\"") ? "'\($0)'" : $0 }
        // What the configuration resolved to reaches the main thread on its own, around the launch.
        #expect(await Self.eventually { parts.model.log.lines.first?.source == .command })
        #expect(parts.model.log.lines.first?.text == ([quoted] + arguments).joined(separator: " "))
        await parts.model.disconnect()
        await connecting.value
    }

    @Test("Shows no question of a connection given up while the next one waits for its ssh to end")
    func ignoresQuestionOfConnectionGivenUp() async throws {
        let fake = try FakeSSH("""
            if [ ! -e "$here/first" ]; then
                : > "$here/first"
                trap '' TERM
                \(FakeSSH.waitFor("go"))
                \(Self.askPassword)
                exec sleep 20
            fi
            : > "$here/second"
            exec sleep 20
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        let first = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.eventually { fake.lines(of: "first") != nil })
        let second = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.eventually { parts.model.attempts == 2 })

        // The first ssh asks while it takes two seconds to end; the second is launched only once it is gone.
        try fake.touch("go")

        #expect(await Self.eventually { fake.lines(of: "second") != nil })
        #expect(await Self.eventually { parts.model.state == .connecting(target: Self.target) })
        await parts.model.disconnect()
        await first.value
        await second.value
    }

    @Test("Logs what ssh wrote before a question by the time the question shows")
    func logsLinesBeforeQuestion() async throws {
        let fake = try FakeSSH("""
            echo first >&2
            \(FakeSSH.waitFor("go"))
            echo second >&2
            \(Self.askPassword)
            serve
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake, logInterval: 30)
        defer { parts.worker.shutDown() }
        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.eventually { parts.model.log.lines.last?.text == "first" })

        try fake.touch("go")

        #expect(await Self.isAsked(parts.model))
        #expect(parts.model.log.lines.last?.text == "second")
        parts.model.answer(.cancel)
        await connecting.value
    }

    @Test("Logs the last lines of ssh before saying the connection was lost")
    func logsLinesBeforeLoss() async throws {
        let fake = try FakeSSH("""
            echo first >&2
            ( \(FakeSSH.waitFor("go")); pkill -x -P $$ sftp-server ) >/dev/null 2>&1 </dev/null &
            /usr/libexec/sftp-server
            echo last >&2
            exit 255
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake, logInterval: 30)
        defer { parts.worker.shutDown() }
        await parts.model.connect(typed: Self.target)
        #expect(await Self.eventually { parts.model.log.lines.contains { $0.text == "first" } })

        try fake.touch("go")

        #expect(await Self.eventually { Self.isLost(parts.model) })
        #expect(parts.model.log.lines.suffix(2).map(\.text) == ["last", "Connection lost; ssh exited with status 255"])
        #expect(Self.failure(of: parts.model)?.details.last == "last")
        await parts.model.disconnect()
    }

    @Test("Launches no ssh for a connection given up while it waited, nor the next one before the first ssh is gone")
    func skipsConnectionGivenUpWhileWaiting() async throws {
        let fake = try FakeSSH("""
            for p in $(cat "$here/pids" 2>/dev/null); do kill -0 "$p" 2>/dev/null && echo "$p" >> "$here/overlap"; done
            echo $$ >> "$here/pids"
            trap '' TERM
            serve
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        await parts.model.connect(typed: Self.target)

        // The second waits two seconds for the first ssh to end, and is given up meanwhile.
        let second = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.eventually { parts.model.attempts == 2 })
        await parts.model.connect(typed: Self.target)
        await second.value

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(fake.lines(of: "pids")?.count == 2)
        #expect(fake.lines(of: "overlap") == nil)
        await parts.model.disconnect()
    }

    // MARK: Reading the configuration

    @Test("Reads the configuration of ssh before it connects, and says so until it has")
    func readsConfigurationFirst() async throws {
        let fake = try FakeSSH("serve", resolving: "\(FakeSSH.waitFor("resolve")); \(FakeSSH.resolvesPlainly)")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.eventually { fake.resolveArguments != nil })

        #expect(parts.model.state == .resolving(target: Self.target))
        #expect(!parts.model.acceptsConnection)
        #expect(parts.model.log.lines.isEmpty)
        #expect(fake.arguments == nil)
        try fake.touch("resolve")
        await connecting.value
        #expect(parts.model.state == .connected(target: Self.target))
        await parts.model.disconnect()
    }

    @Test("Logs where the configuration takes the connection and which of its options are not applied, and shows where it goes")
    func logsResolution() async throws {
        // The configuration sets a port and an option out of the list: what ssh -G says with them on its command line.
        let resolving = #"if [ "$2" = none ]; then \#(FakeSSH.resolvesPlainly); else exec /usr/bin/ssh -F none -o Port=2222 -o HostKeyAlias=other "$@"; fi"#
        let fake = try FakeSSH("serve", resolving: resolving)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        var established: [ServerAccount] = []
        parts.model.onEstablished = { established.append($1) }

        await parts.model.connect(typed: "root@127.0.0.1")

        #expect(parts.model.state == .connected(target: "root@127.0.0.1"))
        let lines = parts.model.log.lines
        #expect(lines.first?.source == .command)
        #expect(lines.first?.text.hasSuffix("-l root -p 2222 -s -- 127.0.0.1 sftp") == true)
        #expect(lines.dropFirst().prefix(2).map(\.text) == [
            "Resolved root@127.0.0.1 to root@127.0.0.1:2222",
            "Not applied from the ssh configuration: hostkeyalias",
        ])
        #expect(lines.dropFirst().prefix(2).allSatisfy { $0.source == .event })
        #expect(parts.model.resolvedDestination?.userAtHost == "root@127.0.0.1")
        #expect(parts.model.resolvedDestination?.port == 2222)
        #expect(established == [try ServerAccount(user: "root", host: "127.0.0.1", port: 2222)])
        await parts.model.disconnect()
    }

    @Test("Tells the account ssh went to when the configuration gives the host another name, not the one typed")
    func tellsResolvedAccount() async throws {
        let resolving = #"if [ "$2" = none ]; then \#(FakeSSH.resolvesPlainly); else exec /usr/bin/ssh -F none -o HostName=127.0.0.1 "$@"; fi"#
        let fake = try FakeSSH("serve", resolving: resolving)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        var established: [ServerAccount] = []
        parts.model.onEstablished = { established.append($1) }

        await parts.model.connect(typed: "root@raspi:1")

        #expect(established == [try ServerAccount(user: "root", host: "127.0.0.1", port: 1)])
        #expect(parts.model.resolvedDestination?.host == "127.0.0.1")
        #expect(fake.arguments?.suffix(3) == ["--", "127.0.0.1", "sftp"])
        await parts.model.disconnect()
    }

    @Test("Tries no connection when the configuration sets what is not accepted, and says why")
    func failsOnConfiguration() async throws {
        let resolving = #"if [ "$2" = none ]; then \#(FakeSSH.resolvesPlainly); else exec /usr/bin/ssh -F none -o "ProxyCommand=touch /tmp/x" "$@"; fi"#
        let fake = try FakeSSH("serve", resolving: resolving)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        await parts.model.connect(typed: Self.target)

        #expect(Self.failure(of: parts.model)?.reason == .configurationRejected(.proxyCommand))
        #expect(parts.model.state == .failed(target: Self.target, failure: try #require(Self.failure(of: parts.model))))
        #expect(fake.arguments == nil)
        #expect(parts.model.log.lines.map(\.text) == ["Connection failed: configurationRejected(proxyCommand)"])
        #expect(parts.model.acceptsConnection)
    }

    @Test("Gives up while the configuration is read, with no error, and launches nothing")
    func givesUpWhileResolving() async throws {
        let fake = try FakeSSH("serve", resolving: "\(FakeSSH.waitFor("resolve")); \(FakeSSH.resolvesPlainly)")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.eventually { fake.resolveArguments != nil })

        await parts.model.disconnect()
        await connecting.value

        #expect(parts.model.state == .disconnected)
        #expect(Self.failure(of: parts.model) == nil)
        #expect(fake.arguments == nil)
        #expect(!parts.model.log.lines.contains { $0.source == .command })
    }

    private static let jumpTarget = "bob@127.0.0.1:2"

    private static func siteThroughJump() throws -> ServerEntry {
        ServerEntry(
            site: try SavedSite(
                name: "Behind", target: try ConnectionTarget(parsing: target), jump: try ConnectionTarget(parsing: jumpTarget)
            ),
            section: .saved
        )
    }

    @Test("Connects to a site through its jump, says so, and logs the command of each ssh and where each goes")
    func connectsThroughJump() async throws {
        let fake = try FakeSSH(#"if [ $role = jump ]; then exit 0; fi; jump; serve"#)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        #expect(await parts.model.connect(to: try Self.siteThroughJump()))

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(parts.model.jumpServer == Self.jumpTarget)
        #expect(parts.model.resolvedJump?.account == (try ServerAccount(user: "bob", host: "127.0.0.1", port: 2)))
        let lines = parts.model.log.lines
        #expect(lines.prefix(2).map(\.source) == [.command, .command])
        #expect(lines.first?.text.contains(#"'ProxyCommand="$SFTP_JUMP_HELPER" --role jump'"#) == true)
        #expect(lines.first?.text.hasSuffix("-s -- 127.0.0.1 sftp") == true)
        let jumpCommand = ([fake.url.path] + (fake.jumpArguments ?? [])).map { $0.contains("\"") || $0.contains("[") ? "'\($0)'" : $0 }
        #expect(lines.dropFirst().first?.text == jumpCommand.joined(separator: " "))
        #expect(lines.dropFirst().first?.text.hasSuffix("-W '[127.0.0.1]:1' -- 127.0.0.1") == true)
        #expect(lines.dropFirst(2).prefix(2).map(\.text) == [
            "Resolved root@127.0.0.1:1 to root@127.0.0.1:1",
            "Through the jump server bob@127.0.0.1:2, resolved to bob@127.0.0.1:2",
        ])
        #expect(lines.dropFirst(4).first?.text.hasPrefix("SFTP version 3") == true)
        await parts.model.disconnect()
    }

    @Test("Says through which server it connects when the configuration gives the jump")
    func tellsJumpOfConfiguration() async throws {
        let resolving = #"case " $* " in *" -p 1 "*) exec /usr/bin/ssh -F none -o ProxyJump=\#(Self.jumpTarget) "$@";; *) \#(FakeSSH.resolvesPlainly);; esac"#
        let fake = try FakeSSH(#"if [ $role = jump ]; then exit 0; fi; jump; serve"#, resolving: resolving)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        await parts.model.connect(typed: Self.target)

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(parts.model.jumpServer == Self.jumpTarget)
        #expect(parts.model.log.lines.contains { $0.text == "Through the jump server \(Self.jumpTarget), resolved to \(Self.jumpTarget)" })
        await parts.model.disconnect()
    }

    @Test("Says through which server it connects from the start, while the configuration is read")
    func tellsJumpBeforeResolving() async throws {
        let fake = try FakeSSH("serve", resolving: "\(FakeSSH.waitFor("resolve")); \(FakeSSH.resolvesPlainly)")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        #expect(parts.model.jumpServer == nil)

        let entry = try Self.siteThroughJump()
        let connecting = Task { await parts.model.connect(to: entry) }
        #expect(await Self.eventually { fake.resolveArguments != nil })

        #expect(parts.model.jumpServer == Self.jumpTarget)
        await parts.model.disconnect()
        _ = await connecting.value
    }

    @Test("Shows a question of the jump as one of the jump")
    func showsQuestionOfJump() async throws {
        let fake = try FakeSSH(#"if [ $role = jump ]; then ask "bob@127.0.0.1's password: "; exit 0; fi; jump; serve"#)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        let entry = try Self.siteThroughJump()
        let connecting = Task { await parts.model.connect(to: entry) }
        #expect(await Self.isAsked(parts.model))
        let question = try #require(Self.question(of: parts.model))

        #expect(question.origin == .jump)
        #expect(question.kind == .password(account: "bob@127.0.0.1", keySetAside: false))
        parts.model.answer(.text("x"), to: question.id)
        _ = await connecting.value
        #expect(parts.model.state == .connected(target: Self.target))
        await parts.model.disconnect()
    }

    @Test("Says a connection failed at the jump server, and gives the command for the saved key of that server, by the name ssh was given")
    func failsAtJump() async throws {
        let fake = try FakeSSH("""
            if [ $role = jump ]; then
                "$SSH_ASKPASS" --role hostkey '[127.0.0.1]:2' ssh-ed25519 \(HostKeyFixtures.first.fingerprint) > /dev/null
                printf '%s\\n' '@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @' 'Host key verification failed.' >&2
                exit 255
            fi
            jump; head -c 9 > /dev/null; fail 'Connection closed by UNKNOWN port 65535'
            """)
        defer { fake.remove() }
        try fake.writeKnownHosts(["[127.0.0.1]:2 \(HostKeyFixtures.second.line)"])
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        #expect(await parts.model.connect(to: try Self.siteThroughJump()))

        let failure = try #require(Self.failure(of: parts.model))
        #expect(failure.reason == .hostKeyChanged)
        #expect(failure.origin == .jump)
        #expect(failure.presentedKey?.fingerprint == HostKeyFixtures.first.fingerprint)
        #expect(parts.model.keyRemovalCommand == "ssh-keygen -R '[127.0.0.1]:2'")
        #expect(parts.model.log.lines.suffix(2).map(\.text) == [
            "The jump server presented the key ssh-ed25519 \(HostKeyFixtures.first.fingerprint), which is not one saved for it",
            "Connection failed at the jump server: hostKeyChanged; ssh exited with status 255",
        ])
    }

    @Test("Connects to a site with its key, and only that one")
    func connectsWithKeyOfSite() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        let site = try SavedSite(name: "Keyed", target: try ConnectionTarget(parsing: Self.target), identityFile: "/tmp/keys/id_site")

        #expect(await parts.model.connect(to: ServerEntry(site: site, section: .saved)))

        let arguments = try #require(fake.arguments)
        #expect(arguments.filter { $0.hasPrefix("identityfile=") } == [#"identityfile="/tmp/keys/id_site""#])
        #expect(arguments.contains(#"identitiesonly="yes""#))
        await parts.model.disconnect()
    }

    // MARK: Connecting to an entry

    private static func typedEntry(_ text: String = target) throws -> ServerEntry {
        ServerEntry(typed: try TypedDestination(parsing: text), section: .typed)
    }

    private static func siteEntry(_ name: String = "Site", target: String = target, remoteFolder: String? = nil) throws -> ServerEntry {
        ServerEntry(site: try SavedSite(name: name, target: try ConnectionTarget(parsing: target), remoteFolder: remoteFolder), section: .saved)
    }

    // A new folder with one file, by its real path, as the server names it.
    private static func folderWithMarker(_ label: String) throws -> URL {
        let created = FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: false)
        let folder = URL(fileURLWithPath: realPath(created.path))
        try Data().write(to: folder.appendingPathComponent("marker"))
        return folder
    }

    @Test("Connects to an entry when there is no connection, and keeps it as the entry of the connection")
    func connectsToEntry() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        let entry = try Self.siteEntry()
        #expect(parts.model.acceptsConnection)
        #expect(parts.model.entry == nil)

        #expect(await parts.model.connect(to: entry))

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(parts.model.entry == entry)
        #expect(!parts.model.acceptsConnection)
        #expect(fake.arguments == (try Self.plainArguments(fake)))
        await parts.model.disconnect()
        #expect(parts.model.acceptsConnection)
        #expect(parts.model.entry == entry)
    }

    @Test("Refuses another entry while connected, and touches neither its ssh, nor its state, rows or log")
    func refusesEntryWhileConnected() async throws {
        let fake = try FakeSSH("echo $$ >> \"$here/pids\"; serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        let entry = try Self.typedEntry()
        #expect(await parts.model.connect(to: entry))
        let pid = try #require(fake.waitForStart())
        let rows = parts.pane.items
        let lines = parts.model.log.lines.count

        #expect(await parts.model.connect(to: try Self.siteEntry("Other", target: "root@127.0.0.1:2")) == false)

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(FakeSSH.isRunning(pid))
        #expect(fake.lines(of: "pids")?.count == 1)
        #expect(parts.pane.isAttached)
        #expect(parts.pane.items == rows)
        #expect(parts.model.log.lines.count == lines)
        #expect(parts.model.entry == entry)
        await parts.model.disconnect()
    }

    @Test("Refuses an entry while a connection is being made, and that one goes on")
    func refusesEntryWhileConnecting() async throws {
        let fake = try FakeSSH("echo $$ >> \"$here/pids\"; \(FakeSSH.waitFor("go")); serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        let entry = try Self.typedEntry()
        let connecting = Task { await parts.model.connect(to: entry) }
        #expect(await Self.eventually { fake.lines(of: "pids") != nil })

        #expect(await parts.model.connect(to: try Self.siteEntry("Other", target: "root@127.0.0.1:2")) == false)

        #expect(await Self.eventually { parts.model.state == .connecting(target: Self.target) })
        #expect(parts.model.entry == entry)
        try fake.touch("go")
        #expect(await connecting.value)
        #expect(parts.model.state == .connected(target: Self.target))
        #expect(parts.model.entry == entry)
        #expect(fake.lines(of: "pids")?.count == 1)
        await parts.model.disconnect()
    }

    @Test("Refuses an entry while a question is on screen, and the question stays")
    func refusesEntryWhileAsking() async throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        let connecting = Task { await parts.model.connect(to: try Self.typedEntry()) }
        #expect(await Self.isAsked(parts.model))
        let question = try #require(Self.question(of: parts.model))

        #expect(await parts.model.connect(to: try Self.siteEntry("Other", target: "root@127.0.0.1:2")) == false)

        #expect(parts.model.state == .asking(target: Self.target, question: question))
        parts.model.answer(.text("x"), to: question.id)
        #expect(try await connecting.value)
        #expect(parts.model.state == .connected(target: Self.target))
        #expect(fake.answers == ["0:x"])
        await parts.model.disconnect()
    }

    @Test("Refuses an entry once the connection is lost, and the rows stay stale")
    func refusesEntryOnceLost() async throws {
        let fake = try FakeSSH("""
            echo $$ >> "$here/pids"
            ( \(FakeSSH.waitFor("go")); pkill -x -P $$ sftp-server ) >/dev/null 2>&1 </dev/null &
            /usr/libexec/sftp-server
            exit 255
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        #expect(await parts.model.connect(to: try Self.typedEntry()))
        let rows = parts.pane.items
        try fake.touch("go")
        #expect(await Self.eventually(seconds: 5) { Self.isLost(parts.model) })

        #expect(await parts.model.connect(to: try Self.siteEntry("Other", target: "root@127.0.0.1:2")) == false)

        #expect(Self.isLost(parts.model))
        #expect(parts.pane.isStale)
        #expect(parts.pane.items == rows)
        #expect(fake.lines(of: "pids")?.count == 1)
        #expect(parts.model.canReconnect)
        await parts.model.disconnect()
    }

    @Test("Connects to an entry after a connection failed")
    func connectsAfterFailure() async throws {
        let fake = try FakeSSH("""
            if [ ! -e "$here/failed" ]; then : > "$here/failed"; fail "boom"; fi
            serve
            """)
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        #expect(await parts.model.connect(to: try Self.typedEntry()))
        #expect(Self.failure(of: parts.model)?.details.last == "boom")
        #expect(parts.model.acceptsConnection)

        #expect(await parts.model.connect(to: try Self.siteEntry()))

        #expect(parts.model.state == .connected(target: Self.target))
        await parts.model.disconnect()
    }

    @Test("Tells once that a connection is established, with its entry and the account ssh went to, the parts it chose included")
    func tellsEstablished() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        var established: [(entry: ServerEntry, account: ServerAccount)] = []
        parts.model.onEstablished = { established.append(($0, $1)) }
        let full = try Self.typedEntry()
        let partial = try Self.siteEntry(target: "127.0.0.1")

        #expect(await parts.model.connect(to: full))
        await parts.model.disconnect()
        #expect(await parts.model.connect(to: partial))
        await parts.model.disconnect()

        #expect(established.map(\.entry) == [full, partial])
        #expect(established.map(\.account) == [
            try ServerAccount(user: "root", host: "127.0.0.1", port: 1),
            try ServerAccount(user: Self.accountName, host: "127.0.0.1", port: 22),
        ])
    }

    @Test("Tells nothing of a connection that fails or is cancelled")
    func tellsNothingWithoutConnection() async throws {
        let failing = try FakeSSH("fail boom")
        defer { failing.remove() }
        let parts = try Self.parts(failing)
        defer { parts.worker.shutDown() }
        var established = 0
        parts.model.onEstablished = { _, _ in established += 1 }
        #expect(await parts.model.connect(to: try Self.typedEntry()))
        #expect(Self.failure(of: parts.model) != nil)

        let asking = try FakeSSH("\(Self.askPassword); serve")
        defer { asking.remove() }
        let cancelled = try Self.parts(asking)
        defer { cancelled.worker.shutDown() }
        cancelled.model.onEstablished = { _, _ in established += 1 }
        let connecting = Task { await cancelled.model.connect(to: try Self.typedEntry()) }
        #expect(await Self.isAsked(cancelled.model))
        cancelled.model.answer(.cancel)
        _ = try await connecting.value

        #expect(cancelled.model.state == .disconnected)
        #expect(established == 0)
    }

    @Test("Starts in the folder of a site, listed first, and in that of an address typed")
    func startsInFolderOfEntry() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let folder = try Self.folderWithMarker("site-folder")
        defer { try? FileManager.default.removeItem(at: folder) }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        #expect(await parts.model.connect(to: try Self.siteEntry(remoteFolder: folder.path)))

        #expect(parts.pane.pathText == folder.path)
        #expect(parts.pane.items.map(\.displayName) == ["marker"])
        #expect(parts.pane.failure == nil)
        #expect(!parts.pane.canGoBack)
        await parts.model.disconnect()

        #expect(await parts.model.connect(to: try Self.typedEntry("sftp://\(Self.target)\(folder.path)")))
        #expect(parts.pane.pathText == folder.path)
        #expect(parts.model.state == .connected(target: Self.target))
        await parts.model.disconnect()
    }

    @Test("Starts where the server does and says why when the folder of a site is not there; the connection goes on")
    func startsAtHomeWithoutFolder() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }

        #expect(await parts.model.connect(to: try Self.siteEntry(remoteFolder: "/nonexistent-\(UUID().uuidString)")))

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(parts.pane.pathText == Self.realPath(FileManager.default.currentDirectoryPath))
        #expect(parts.pane.failure == .notFound)
        #expect(!parts.pane.items.isEmpty)
        await parts.model.disconnect()
    }

    @Test("Makes the connection to an entry again with the same entry, and opens the remote pane where it was, not in the folder of the site")
    func reconnectsToEntry() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let start = try Self.folderWithMarker("site-start")
        let moved = try Self.folderWithMarker("site-moved")
        defer { [start, moved].forEach { try? FileManager.default.removeItem(at: $0) } }
        let parts = try Self.parts(fake)
        defer { parts.worker.shutDown() }
        var established = 0
        parts.model.onEstablished = { _, _ in established += 1 }
        let entry = try Self.siteEntry(target: "root@127.0.0.1:1", remoteFolder: start.path)
        #expect(await parts.model.connect(to: entry))
        await parts.pane.go(toTyped: moved.path)
        kill(try #require(fake.waitForStart()), SIGTERM)
        #expect(await Self.eventually(seconds: 5) { Self.isLost(parts.model) })

        await parts.model.reconnect()

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(parts.model.entry == entry)
        #expect(parts.pane.pathText == moved.path)
        #expect(established == 2)
        await parts.model.disconnect()
    }

    @Test("Hands over the session with the account ssh went to and the key its helper told, or no key when it told none")
    func handsOverServerIdentity() async throws {
        let told = try FakeSSH("""
        "$SSH_ASKPASS" --role hostkey '[127.0.0.1]:1' ssh-ed25519 \(Self.fingerprint) > /dev/null
        serve
        """)
        defer { told.remove() }
        let silent = try FakeSSH("serve")
        defer { silent.remove() }
        var identities: [ServerIdentity] = []

        for fake in [told, silent] {
            let parts = try Self.parts(fake)
            defer { parts.worker.shutDown() }
            parts.model.onConnected = { _, server in identities.append(server) }
            await parts.model.connect(typed: Self.target)
            #expect(parts.model.state == .connected(target: Self.target))
            await parts.model.disconnect()
        }

        let account = try ServerAccount(user: "root", host: "127.0.0.1", port: 1)
        #expect(identities == [
            ServerIdentity(account: account, jump: nil, hostKey: try Self.presentedKey()),
            ServerIdentity(account: account, jump: nil, hostKey: nil),
        ])
    }

    // MARK: - Saved secrets

    private static func rootAccount() throws -> SecretAccount {
        .password(try ServerAccount(user: "root", host: "127.0.0.1", port: 1))
    }

    private static func presentedKey() throws -> PresentedHostKey {
        try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array(fingerprint.utf8))
    }

    // Tells the key, asks for the password, and goes on only with this one, as a server that takes only it would.
    private static func passwordScript(accepting password: String) -> String {
        """
        "$SSH_ASKPASS" --role hostkey '[127.0.0.1]:1' ssh-ed25519 \(fingerprint) > /dev/null
        \(askPassword)
        [ "$answer" = \(FakeSSH.quoted(password)) ] || fail 'root@127.0.0.1: Permission denied (password).'
        serve
        """
    }

    @Test("Hands ssh what was typed to be kept as such, but empty as plain text, and the saved secret when asked for it")
    func turnsRepliesIntoAnswers() {
        #expect(PromptReply(ConnectionModel.Reply.textToRemember("hunter2")) == .remember(Array("hunter2".utf8)))
        #expect(PromptReply(ConnectionModel.Reply.textToRemember("")) == .text([]))
        #expect(PromptReply(ConnectionModel.Reply.useSaved) == .useSaved)
        #expect(PromptReply(ConnectionModel.Reply.text("")) == .text([]))
    }

    @Test("Writes a line of the program for what was done with a saved secret, naming the whole account or the key, never the secret", arguments: [
        (SecretNote.usedSaved(.password(try! ServerAccount(user: "root", host: "::1", port: 22))), #"Used the saved password for "root@[::1]:22""#),
        (.usedSaved(.passphrase(keyPath: "/Users/u/.ssh/id")), #"Used the saved passphrase for "/Users/u/.ssh/id""#),
        (.notAccepted(.password(try! ServerAccount(user: "root", host: "h", port: 22))), "The saved password for \"root@h:22\" was not accepted"),
        (.notAccepted(.passphrase(keyPath: "/k")), "The saved passphrase for \"/k\" was not accepted"),
        (.otherHostKey(.password(try! ServerAccount(user: "root", host: "h", port: 22))), "The server's key is not the one the password for \"root@h:22\" was saved with"),
        (.saved(.password(try! ServerAccount(user: "root", host: "h", port: 2222))), #"Saved the password for "root@h:2222" in the keychain"#),
        (.saved(.passphrase(keyPath: "/Users/u/my \"key\"")), #"Saved the passphrase for "/Users/u/my \"key\"" in the keychain"#),
        (.removed(.password(try! ServerAccount(user: "root", host: "h", port: 22))), #"Removed the saved password for "root@h:22" from the keychain"#),
        (.storeFailed(.password(try! ServerAccount(user: "root", host: "h", port: 22)), .keychain(status: -25293)),
         #"The keychain failed with the password for "root@h:22" (status -25293)"#),
        (.storeFailed(.passphrase(keyPath: "/k\u{1B}"), .malformed),
         #"The keychain failed with the passphrase for "/k\#u{241B}" (the item is not one this app understands)"#),
        (.storeFailed(.passphrase(keyPath: "/k"), .unsavable), #"The keychain failed with the passphrase for "/k" (the secret cannot be kept)"#),
        (.storeFailed(.passphrase(keyPath: "/k"), .invalidAccount), #"The keychain failed with the passphrase for "/k" (no item can be named for it)"#),
    ])
    func writesSecretNotes(note: SecretNote, line: String) {
        #expect(ConnectionModel.text(of: note) == line)
    }

    @Test("Sends the saved password unasked, writes that it did in the log, and offers to forget it while connected")
    func usesSavedPassword() async throws {
        let fake = try FakeSSH(Self.passwordScript(accepting: "hunter2"))
        defer { fake.remove() }
        let secrets = MemorySecretStore()
        try secrets.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())
        let parts = try Self.parts(fake, secrets: secrets, canSendUnasked: true)
        defer { parts.worker.shutDown() }

        await parts.model.connect(typed: Self.target)
        #expect(await Self.eventually { parts.model.forgettable != nil })

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(fake.answers == ["0:hunter2"])
        #expect(parts.model.log.lines.contains { $0.source == .event && $0.text == #"Used the saved password for "root@127.0.0.1:1""# })
        #expect(parts.model.forgettable?.passwords == ["root@127.0.0.1:1"])
        #expect(!parts.model.log.lines.contains { $0.text.contains("hunter2") })
        await parts.model.disconnect()
    }

    @Test("Shows what the question offers, sends the saved password when the person asks for it, and keeps what is typed to be kept")
    func offersSavedAndRemembers() async throws {
        let fake = try FakeSSH(Self.passwordScript(accepting: "hunter2"))
        defer { fake.remove() }
        let secrets = MemorySecretStore()
        try secrets.put("hunter2", key: try Self.presentedKey(), for: try Self.rootAccount())
        let parts = try Self.parts(fake, secrets: secrets)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        let question = try #require(Self.question(of: parts.model))
        parts.model.answer(.useSaved)
        await connecting.value

        #expect(question.offersSaved)
        #expect(question.offersRemember)
        #expect(question.remembersByDefault)
        #expect(question.notice == nil)
        #expect(parts.model.state == .connected(target: Self.target))
        #expect(fake.answers == ["0:hunter2"])
        await parts.model.disconnect()
    }

    @Test("Keeps a password typed to be kept once in, and says so in the log; a new connection starts with nothing to forget")
    func remembersTypedPassword() async throws {
        let fake = try FakeSSH(Self.passwordScript(accepting: "typed"))
        defer { fake.remove() }
        let secrets = MemorySecretStore()
        let parts = try Self.parts(fake, secrets: secrets)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        let question = try #require(Self.question(of: parts.model))
        parts.model.answer(.textToRemember("typed"))
        await connecting.value
        #expect(await Self.eventually { parts.model.forgettable != nil })
        let forgettable = parts.model.forgettable
        await parts.model.disconnect()
        let again = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        let afterReconnecting = parts.model.forgettable
        parts.model.answer(.cancel)
        await again.value

        #expect(question.offersRemember)
        #expect(!question.remembersByDefault)
        #expect(secrets.secret(try Self.rootAccount()) == "typed")
        #expect(parts.model.log.lines.contains { $0.text == #"Saved the password for "root@127.0.0.1:1" in the keychain"# })
        #expect(forgettable?.passwords == ["root@127.0.0.1:1"])
        #expect(afterReconnecting == nil)
    }

    @Test("Offers nothing to forget once the connection removed the saved password it had used, because another was typed without keeping it")
    func forgetsNothingRemoved() async throws {
        let fake = try FakeSSH("""
            "$SSH_ASKPASS" --role hostkey '[127.0.0.1]:1' ssh-ed25519 \(Self.fingerprint) > /dev/null
            \(Self.askPassword)
            if [ "$answer" != new ]; then \(Self.askPassword); fi
            [ "$answer" = new ] || fail 'root@127.0.0.1: Permission denied (password).'
            serve
            """)
        defer { fake.remove() }
        let secrets = MemorySecretStore()
        try secrets.put("old", key: try Self.presentedKey(), for: try Self.rootAccount())
        let parts = try Self.parts(fake, secrets: secrets, canSendUnasked: true)
        defer { parts.worker.shutDown() }

        let connecting = Task { await parts.model.connect(typed: Self.target) }
        #expect(await Self.isAsked(parts.model))
        #expect(Self.question(of: parts.model)?.notice == .savedNotAccepted)
        parts.model.answer(.text("new"))
        await connecting.value
        #expect(await Self.eventually { parts.model.log.lines.contains { $0.text.hasPrefix("Removed the saved password") } })

        #expect(parts.model.state == .connected(target: Self.target))
        #expect(fake.answers == ["0:old", "0:new"])
        #expect(secrets.bytes(try Self.rootAccount()) == nil)
        #expect(parts.model.forgettable == nil)
        await parts.model.disconnect()
    }
}
