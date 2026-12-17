// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Askpass server and helper", .timeLimit(.minutes(1)), .onOwnThreads)
struct AskpassServerTests {
    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"

    // The question as OpenSSH 10.3 asked it of this Mac on 2 December 2026.
    private static let hostKeyQuestion = [
        "The authenticity of host '192.168.1.10 (192.168.1.10)' can't be established.",
        "ED25519 key fingerprint is: \(fingerprint)",
        "This key is not known by any other names.",
        "Are you sure you want to continue connecting (yes/no/[fingerprint])? ",
    ].joined(separator: "\n")

    // What ssh does with the helper: run it with the question and look at how it ends.
    private static let ask = #""$SSH_ASKPASS" "$QUESTION"; echo "status:$?""#

    // What the server asked the application, and how many times it had the process ended.
    private final class Recorder: Sendable {
        private struct Seen {
            var requests: [PromptRequest] = []
            var ends = 0
        }

        private let seen = OSAllocatedUnfairLock(initialState: Seen())

        func add(_ request: PromptRequest) {
            seen.withLock { $0.requests.append(request) }
        }

        func addEnd() {
            seen.withLock { $0.ends += 1 }
        }

        var requests: [PromptRequest] {
            seen.withLock { $0.requests }
        }

        var prompts: [SSHPrompt] {
            requests.map(\.prompt)
        }

        var ends: Int {
            seen.withLock { $0.ends }
        }
    }

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    // The bytes as the shell's printf takes them: each one as a backslash and three octal digits.
    private static func octal(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "\\%03o", $0) }.joined()
    }

    private static func request(_ prompt: String) -> [UInt8] {
        PacketFramer.frame(AskpassRequest.prompt(hint: [], prompt: bytes(prompt)).encoded())
    }

    private func environment(socketPath: String, question: String = "question: ") throws -> [String: String] {
        [
            "PATH": "/usr/bin:/bin",
            "SSH_ASKPASS": try builtProduct("sftp-askpass").path,
            SSHCommand.askpassSocketVariable: socketPath,
            "QUESTION": question,
        ]
    }

    // Starts a shell in the place of ssh: the helper it runs is its child, as it is of ssh.
    private func launchAsSSH(
        _ script: String,
        question: String = "question: ",
        server: AskpassServer,
        adding extra: [String: String] = [:],
        input: [UInt8]? = nil
    ) throws -> Launched {
        let environment = try environment(socketPath: server.socketPath, question: question)
            .merging(extra) { _, added in added }
        return try Launched(script: script, environment: environment, input: input)
    }

    private func runAsSSH(
        _ script: String = ask,
        question: String = "question: ",
        server: AskpassServer,
        adding extra: [String: String] = [:],
        input: [UInt8]? = nil,
        requiring requirement: HelperRequirement = .none,
        sealHolds: (@Sendable () -> Bool)? = nil,
        jump: JumpCommand? = nil,
        secrets: ConnectionSecrets? = nil,
        recorder: Recorder = Recorder(),
        reply: @escaping @Sendable (PromptRequest) -> PromptReply
    ) throws -> LaunchOutcome {
        try serveAsSSH(
            script,
            question: question,
            server: server,
            adding: extra,
            input: input,
            requiring: requirement,
            sealHolds: sealHolds,
            jump: jump,
            secrets: secrets,
            recorder: recorder,
            reply: reply
        ).outcome
    }

    // Runs the script in the place of ssh, and returns how it ended with the key the server keeps for it.
    private func serveAsSSH(
        _ script: String,
        question: String = "question: ",
        server: AskpassServer,
        adding extra: [String: String] = [:],
        input: [UInt8]? = nil,
        requiring requirement: HelperRequirement = .none,
        sealHolds: (@Sendable () -> Bool)? = nil,
        jump: JumpCommand? = nil,
        secrets: ConnectionSecrets? = nil,
        recorder: Recorder = Recorder(),
        reply: @escaping @Sendable (PromptRequest) -> PromptReply = { _ in .cancel }
    ) throws -> (outcome: LaunchOutcome, presented: PresentedHostKey?) {
        let shell = try launchAsSSH(script, question: question, server: server, adding: extra, input: input)
        server.start(
            servingChildrenOf: shell.identifier,
            requiring: requirement,
            sealHolds: sealHolds,
            jump: jump,
            secrets: secrets,
            onPrompt: { request in
                recorder.add(request)
                return reply(request)
            },
            endProcess: { recorder.addEnd() }
        )
        let outcome = shell.finish()
        return (outcome, server.presented(by: shell.identifier))
    }

    // What ssh does with the helper as its known hosts command: runs it with the name of the server, the type of
    // the key and its fingerprint, and goes on only if it succeeds.
    private static func tell(type: String = "ssh-ed25519", fingerprint: String = fingerprint) -> String {
        #""$SSH_ASKPASS" --role hostkey '[127.0.0.1]:2222' \#(FakeSSH.quoted(type)) \#(FakeSSH.quoted(fingerprint)); echo "status:$?""#
    }

    private static func key(type: String = "ssh-ed25519", fingerprint: String = fingerprint) throws -> PresentedHostKey {
        try PresentedHostKey(type: bytes(type), fingerprint: bytes(fingerprint))
    }

    private func makeDirectory(pathLength: Int? = nil) throws -> URL {
        let parent = FileManager.default.temporaryDirectory
        var name = "askpass-tests-\(UUID().uuidString)"
        if let pathLength {
            let room = pathLength - parent.path.utf8.count - 1
            try #require(room >= 8, "the temporary folder has too long a path for this test")
            name = UUID().uuidString.prefix(8) + String(repeating: "x", count: room - 8)
        }
        let directory = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func mode(of path: String) throws -> mode_t {
        var information = stat()
        try #require(stat(path, &information) == 0)
        return information.st_mode
    }

    private static func isOpen(_ descriptor: Int32) -> Bool {
        fcntl(descriptor, F_GETFD) != -1
    }

    // Makes a pipe whose descriptors have numbers so high that nobody else is ever given
    // them: each test that asks takes a range of 16 numbers of its own. Whether they are
    // open then says whether the server closed them, whatever the other tests are doing
    // at the same time.
    private static func makeHighPipe(_ ends: UnsafeMutablePointer<Int32>?, range: Int32) -> Int32 {
        var limit = rlimit()
        guard let ends, getrlimit(RLIMIT_NOFILE, &limit) == 0, pipe(ends) == 0 else {
            return -1
        }
        let lowest = Int32(min(limit.rlim_cur, 4096)) - 16 * (range + 1)
        for end in 0..<2 {
            let high = fcntl(ends[end], F_DUPFD, lowest)
            close(ends[end])
            ends[end] = high
        }
        return ends[0] >= 0 && ends[1] >= 0 ? 0 : -1
    }

    // The path each open socket of this program is bound to, empty for a socket bound to none.
    private static func socketPaths() -> [String] {
        (0..<4096).compactMap { number in
            let descriptor = Int32(number)
            var information = stat()
            guard fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFSOCK else {
                return nil
            }
            var address = sockaddr_un()
            var length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let result = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
            }
            guard result == 0, address.sun_family == sa_family_t(AF_UNIX) else {
                return nil
            }
            return withUnsafeBytes(of: address.sun_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    @Test("Hands the answer to the process that asked")
    func handsAnswerToAsker() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(question: "root@h's password: ", server: server, recorder: recorder) { _ in
            .text(Self.bytes("hunter2"))
        }

        #expect(outcome.text == "hunter2\nstatus:0\n")
        #expect(recorder.requests == [PromptRequest(prompt: .password(account: Self.bytes("root@h")), attempt: 1)])
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    @Test("Passes the hint along")
    func passesHint() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            #"SSH_ASKPASS_PROMPT=confirm "$SSH_ASKPASS" "$QUESTION"; echo "status:$?""#,
            question: "Allow it?",
            server: server,
            recorder: recorder
        ) { _ in .accept }

        #expect(recorder.prompts == [.confirmation(text: Self.bytes("Allow it?"))])
        #expect(outcome.text == "\nstatus:0\n")
    }

    @Test("Fails the helper, and ends nothing, when the user declines a confirmation")
    func refusesConfirmation() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            #"SSH_ASKPASS_PROMPT=confirm "$SSH_ASKPASS" "$QUESTION"; echo "status:$?""#,
            server: server,
            recorder: recorder
        ) { _ in .decline }

        #expect(outcome.text == "status:1\n")
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    @Test("Delivers the prompt and the answer byte for byte")
    func deliversBytes() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            #""$SSH_ASKPASS" "$(printf 'a\377b')"; echo "status:$?""#,
            server: server,
            recorder: recorder
        ) { _ in .text([0xC3, 0x28, 0xFF]) }

        #expect(recorder.prompts == [.unknown(text: [0x61, 0xFF, 0x62])])
        #expect(outcome.output == [0xC3, 0x28, 0xFF, 0x0A] + Self.bytes("status:0\n"))
    }

    @Test("Numbers the attempts of a repeated prompt")
    func numbersAttempts() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()
        let script = [
            #""$SSH_ASKPASS" "$QUESTION""#,
            #""$SSH_ASKPASS" "$QUESTION""#,
            #""$SSH_ASKPASS" other"#,
            #"SSH_ASKPASS_PROMPT=none "$SSH_ASKPASS" "$QUESTION""#,
            #""$SSH_ASKPASS" "$QUESTION""#,
            "true",
        ].joined(separator: "; ")

        _ = try runAsSSH(script, server: server, recorder: recorder) { _ in .text([]) }

        #expect(recorder.requests.map(\.attempt) == [1, 2, 1, 1, 3])
    }

    @Test("Refuses a process that is not a child of the expected one")
    func refusesOtherParent() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()
        let expected = try launchAsSSH("exec sleep 30", server: server)
        defer { expected.end() }
        server.start(
            servingChildrenOf: expected.identifier,
            requiring: .none,
            onPrompt: { request in
                recorder.add(request)
                return .text(Self.bytes("secret"))
            },
            endProcess: { recorder.addEnd() }
        )

        // A shell of its own and not the tests themselves: the helper ends whoever ran it
        // when nobody answers its question.
        let outcome = try Launched(
            script: Self.ask,
            environment: environment(socketPath: server.socketPath, question: "root@h's password: ")
        ).finish()

        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.isEmpty)
        #expect(recorder.requests.isEmpty)
        #expect(recorder.ends == 0)
    }

    @Test("Refuses a grandchild of the expected process")
    func refusesGrandchild() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            #"/bin/sh -c '"$SSH_ASKPASS" "$QUESTION"; echo "status:$?"'; true"#,
            server: server,
            recorder: recorder
        ) { _ in .text(Self.bytes("secret")) }

        // The shell in between asked, and the helper ended it: it wrote nothing.
        #expect(outcome.status == 0)
        #expect(outcome.output.isEmpty)
        #expect(recorder.requests.isEmpty)
    }

    @Test("Closes on a stranger without waiting for what it would send")
    func closesOnSilentStranger() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()
        let stranger = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(stranger >= 0)
        defer { close(stranger) }
        var patience = timeval(tv_sec: 5, tv_usec: 0)
        try #require(setsockopt(stranger, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size)) == 0)
        try AskpassChannel.withAddress(of: server.socketPath) { address, length in
            try #require(connect(stranger, address, length) == 0)
        }

        let outcome = try runAsSSH(server: server, recorder: recorder) { _ in .text(Self.bytes("ok")) }

        #expect(outcome.text == "ok\nstatus:0\n")
        #expect(recorder.requests.count == 1)
        #expect(try PipeIO.readChunk(from: stranger, upTo: 16).isEmpty)
    }

    // MARK: - The signature of whoever sends a message

    private static func trialRequirement() throws -> HelperRequirement {
        try SignedHelpers.requirement(#"identifier "trial-a""#)
    }

    // Tells whether somebody is waiting for the server to take their connection.
    private static func isWaiting(on listener: Int32) -> Bool {
        var waited = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0)]
        return poll(&waited, 1, 0) == 1
    }

    @Test("Serves a helper whose signature meets the requirement")
    func servesRequiredSignature() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-a").path],
            requiring: try Self.trialRequirement(),
            recorder: recorder
        ) { _ in .text(Self.bytes("ok")) }

        #expect(outcome.text == "ok\nstatus:0\n")
        #expect(recorder.requests.count == 1)
        #expect(server.end == nil)
    }

    @Test("Serves a helper signed otherwise when nothing is required")
    func servesAnyWithoutRequirement() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }

        let outcome = try runAsSSH(
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-b").path],
            requiring: .none
        ) { _ in .text(Self.bytes("ok")) }

        #expect(outcome.text == "ok\nstatus:0\n")
    }

    @Test("Asks nothing of a helper not signed as required, and ends ssh before it lets the helper go")
    func endsOnUntrustedHelper() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let recorder = Recorder()
        let shell = try launchAsSSH(
            Self.ask,
            question: "root@h's password: ",
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-b").path]
        )
        let identifier = shell.identifier
        let aliveWhenEnded = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        server.start(
            servingChildrenOf: identifier,
            requiring: try Self.trialRequirement(),
            onPrompt: { request in
                recorder.add(request)
                return .text(Self.bytes("secret"))
            },
            endProcess: {
                // A helper let go first would end the shell that ran it by now.
                usleep(300_000)
                aliveWhenEnded.withLock { $0 = FakeSSH.isRunning(identifier) }
                recorder.addEnd()
            }
        )
        let outcome = shell.finish()

        #expect(recorder.requests.isEmpty)
        #expect(recorder.ends == 1)
        #expect(aliveWhenEnded.withLock { $0 } == true)
        #expect(server.end == .helperNotTrusted)
        // Left without an answer, the helper ends the shell that ran it, which plays ssh here.
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
    }

    @Test("Keeps no key a helper not signed as required tells, and ends ssh")
    func keepsNoKeyOfUntrustedHelper() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let recorder = Recorder()

        let (outcome, presented) = try serveAsSSH(
            Self.tell(),
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-b").path],
            requiring: try Self.trialRequirement(),
            recorder: recorder
        )

        #expect(outcome.text == "status:1\n")
        #expect(presented == nil)
        #expect(recorder.ends == 1)
        #expect(server.end == .helperNotTrusted)
    }

    @Test("Keeps the key a helper signed as required tells")
    func keepsKeyOfTrustedHelper() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }

        let (outcome, presented) = try serveAsSSH(
            Self.tell(),
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-a").path],
            requiring: try Self.trialRequirement()
        )

        #expect(outcome.text == "status:0\n")
        #expect(presented == (try Self.key()))
        #expect(server.end == nil)
    }

    @Test("Closes on a stranger without waiting for what it would send, when a signature is required too")
    func closesOnSilentStrangerWithRequirement() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let recorder = Recorder()
        let stranger = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(stranger >= 0)
        defer { close(stranger) }
        var patience = timeval(tv_sec: 5, tv_usec: 0)
        try #require(setsockopt(stranger, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size)) == 0)
        try AskpassChannel.withAddress(of: server.socketPath) { address, length in
            try #require(connect(stranger, address, length) == 0)
        }

        let outcome = try runAsSSH(
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-a").path],
            requiring: try Self.trialRequirement(),
            recorder: recorder
        ) { _ in .text(Self.bytes("ok")) }

        #expect(outcome.text == "ok\nstatus:0\n")
        #expect(recorder.requests.count == 1)
        #expect(try PipeIO.readChunk(from: stranger, upTo: 16).isEmpty)
    }

    @Test("Answers nobody, ends nothing and notes nothing when whoever connected is gone once its message is in, and serves the next question")
    func ignoresSenderThatIsGone() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let marks = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: marks) }
        let go = marks.appendingPathComponent("go").path
        let recorder = Recorder()
        let question = Self.octal(Self.request("root@h's password: "))
        // zsh can connect to a socket. The one that connects waits for the test, leaves the connection to a child and
        // ends; the child writes the question once the one that connected is gone.
        let client = """
            zmodload zsh/net/socket || exit 1
            zsocket "$SFTP_ASKPASS_SOCKET" || exit 1
            fd=$REPLY
            i=0; while [ ! -e "$GO" ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
            connected=$$
            ( i=0; while kill -0 $connected 2>/dev/null && [ $i -lt 400 ]; do sleep 0.01; i=$((i + 1)); done
              /usr/bin/printf '\(question)' >&$fd ) > /dev/null 2>&1 &
            exit 0
            """
        let shell = try launchAsSSH(
            "/bin/zsh -f -c \(FakeSSH.quoted(client)); \(Self.ask)",
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-a").path, "GO": go]
        )

        server.start(
            servingChildrenOf: shell.identifier,
            requiring: try Self.trialRequirement(),
            onPrompt: { request in
                recorder.add(request)
                return .text(Self.bytes("ok"))
            },
            endProcess: { recorder.addEnd() }
        )
        // The server has taken the connection, and asked who it is, once there is a second socket at its path.
        try #require(waitUntil { Self.socketPaths().filter { $0 == server.socketPath }.count == 2 })
        try Data().write(to: URL(fileURLWithPath: go))
        let outcome = shell.finish()

        #expect(outcome.text == "ok\nstatus:0\n")
        #expect(recorder.prompts == [.unknown(text: Self.bytes("question: "))])
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    @Test("Takes a helper whose program changed on disk while it ran for one it does not trust, and asks it nothing")
    func distrustsHelperReplacedOnDisk() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let first = try helpers.copy(signedAs: "trial-a")
        let second = try helpers.copy(signedAs: "trial-a")
        let replacement = try helpers.copy(signedAs: "trial-b")
        let marks = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: marks) }
        let ready = marks.appendingPathComponent("ready").path
        let recorder = Recorder()
        // The first question holds the server while the second helper connects and its program is replaced on disk.
        let script = """
            "$FIRST" first > /dev/null &
            i=0; while [ ! -e "$READY" ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
            "$SECOND" "$QUESTION"; echo "status:$?"
            wait
            """
        let shell = try launchAsSSH(
            script,
            question: "root@h's password: ",
            server: server,
            adding: ["FIRST": first.path, "SECOND": second.path, "READY": ready]
        )
        let identifier = shell.identifier
        let listener = server.listener
        let aliveWhenEnded = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        server.start(
            servingChildrenOf: identifier,
            requiring: try Self.trialRequirement(),
            onPrompt: { request in
                recorder.add(request)
                FileManager.default.createFile(atPath: ready, contents: nil)
                if waitUntil({ Self.isWaiting(on: listener) }) {
                    try? FileManager.default.removeItem(at: second)
                    try? FileManager.default.copyItem(at: replacement, to: second)
                }
                return .text(Self.bytes("x"))
            },
            endProcess: {
                usleep(300_000)
                aliveWhenEnded.withLock { $0 = FakeSSH.isRunning(identifier) }
                recorder.addEnd()
            }
        )
        let outcome = shell.finish()

        #expect(recorder.prompts == [.unknown(text: Self.bytes("first"))])
        #expect(server.end == .helperNotTrusted)
        #expect(recorder.ends == 1)
        #expect(aliveWhenEnded.withLock { $0 } == true)
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
    }

    // MARK: - The seal of the app

    // Answers as told, the first time and after, and counts how many times it was asked.
    private final class Seal: Sendable {
        private let answers: [Bool]
        private let asked = OSAllocatedUnfairLock(initialState: 0)

        init(_ answers: [Bool]) {
            self.answers = answers
        }

        func holds() -> Bool {
            let turn = asked.withLock { count in
                count += 1
                return count - 1
            }
            return answers[min(turn, answers.count - 1)]
        }

        var count: Int {
            asked.withLock { $0 }
        }
    }

    private func askPassword(withSeal seal: Seal) throws -> (outcome: LaunchOutcome, recorder: Recorder, server: AskpassServer) {
        let server = try AskpassServer()
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let recorder = Recorder()
        let outcome = try runAsSSH(
            question: "root@h's password: ",
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-a").path],
            requiring: try Self.trialRequirement(),
            sealHolds: { seal.holds() },
            recorder: recorder
        ) { _ in .text(Self.bytes("secret")) }
        return (outcome, recorder, server)
    }

    @Test("Answers nothing, and ends ssh, when the seal does not hold before the check")
    func endsWhenSealBrokenBefore() throws {
        let seal = Seal([false])

        let (outcome, recorder, server) = try askPassword(withSeal: seal)
        defer { server.close() }

        #expect(recorder.requests.isEmpty)
        #expect(recorder.ends == 1)
        #expect(server.end == .helperNotTrusted)
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
    }

    @Test("Answers nothing, and ends ssh, when the seal stops holding after the check")
    func endsWhenSealBrokenAfter() throws {
        let seal = Seal([true, false])

        let (outcome, recorder, server) = try askPassword(withSeal: seal)
        defer { server.close() }

        #expect(seal.count == 2)
        #expect(recorder.requests.isEmpty)
        #expect(recorder.ends == 1)
        #expect(server.end == .helperNotTrusted)
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
    }

    @Test("Asks the seal twice for each message, and answers when it holds")
    func asksSealTwicePerMessage() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let recorder = Recorder()
        let seal = Seal([true])

        let outcome = try runAsSSH(
            "\(Self.ask); \(Self.ask)",
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-a").path],
            requiring: try Self.trialRequirement(),
            sealHolds: { seal.holds() },
            recorder: recorder
        ) { _ in .text(Self.bytes("ok")) }

        #expect(outcome.text == "ok\nstatus:0\nok\nstatus:0\n")
        #expect(recorder.requests.count == 2)
        #expect(seal.count == 4)
        #expect(server.end == nil)
    }

    @Test("Answers a new host key with its fingerprint")
    func answersHostKeyWithFingerprint() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(question: Self.hostKeyQuestion, server: server, recorder: recorder) { _ in
            .accept
        }

        #expect(outcome.text == "\(Self.fingerprint)\nstatus:0\n")
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    @Test("Answers no to a host key the user refuses")
    func answersNoToRefusedHostKey() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(question: Self.hostKeyQuestion, server: server, recorder: recorder) { _ in
            .decline
        }

        #expect(outcome.text == "no\nstatus:0\n")
        #expect(server.end == .hostKeyRejected)
        #expect(recorder.ends == 0)
    }

    @Test("Ends the connection when ssh does not accept the fingerprint")
    func endsWhenFingerprintNotAccepted() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            question: "Please type 'yes', 'no' or the fingerprint: ",
            server: server,
            recorder: recorder
        ) { _ in .text(Self.bytes("yes")) }

        #expect(recorder.requests.isEmpty)
        #expect(recorder.ends == 1)
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(server.end == .hostKeyNotAccepted)
    }

    @Test("Ends the process before it answers a cancelled prompt, and the helper, told to cancel, ends whoever ran it")
    func endsProcessBeforeAnswering() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let shell = try launchAsSSH(Self.ask, question: "root@h's password: ", server: server)
        let identifier = shell.identifier
        let aliveWhenEnded = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        server.start(
            servingChildrenOf: identifier,
            requiring: .none,
            onPrompt: { _ in .cancel },
            endProcess: {
                usleep(300_000)
                aliveWhenEnded.withLock { $0 = FakeSSH.isRunning(identifier) }
            }
        )
        let outcome = shell.finish()

        #expect(aliveWhenEnded.withLock { $0 } == true)
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(server.end == .cancelled)
    }

    @Test("Ends the connection instead of sending an answer ssh would cut")
    func endsOnUnsendableAnswer() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(server: server, recorder: recorder) { _ in .text(Self.bytes("abc\n")) }

        #expect(recorder.ends == 1)
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(server.end == .unsendableAnswer)
    }

    @Test("Reports the first reason when two questions end the connection")
    func reportsFirstReason() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            #""$SSH_ASKPASS" "$QUESTION"; "$SSH_ASKPASS" other; echo "status:$?""#,
            question: Self.hostKeyQuestion,
            server: server,
            recorder: recorder
        ) { request in
            request.prompt == .unknown(text: Self.bytes("other")) ? .cancel : .decline
        }

        #expect(outcome.text == "no\n")
        #expect(outcome.status == SIGTERM)
        #expect(recorder.ends == 1)
        #expect(server.end == .hostKeyRejected)
    }

    @Test("Answers a request sent by hand with the bytes of a response")
    func answersWithResponseBytes() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            "printf '\(Self.octal(Self.request("hi")))' | nc -U \"$SFTP_ASKPASS_SOCKET\" | od -An -v -tx1",
            server: server,
            recorder: recorder
        ) { _ in .text(Self.bytes("yes")) }

        #expect(recorder.prompts == [.unknown(text: Self.bytes("hi"))])
        #expect(
            outcome.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                == "00 00 00 08 00 00 00 00 03 79 65 73"
        )
    }

    @Test("Keeps serving after a malformed request", arguments: [
        [],
        [0, 0],
        [0, 0, 0, 0],
        [0, 1, 0, 1],
        [0, 0, 0, 1, 2],
        [0, 0, 0, 6, 1, 0, 0, 0, 5, 0x61],
        [0, 0, 0, 10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        [0, 0, 0, 20, 1, 0, 0],
    ] as [[UInt8]])
    func keepsServingAfterMalformedRequest(sent: [UInt8]) throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            "printf '\(Self.octal(sent))' | nc -U \"$SFTP_ASKPASS_SOCKET\"; \(Self.ask)",
            server: server,
            recorder: recorder
        ) { _ in .text(Self.bytes("ok")) }

        #expect(outcome.text == "ok\nstatus:0\n")
        #expect(recorder.prompts == [.unknown(text: Self.bytes("question: "))])
    }

    @Test("Survives a helper that leaves before the answer")
    func survivesHelperThatLeaves() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()
        let marks = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: marks) }
        let asked = marks.appendingPathComponent("asked").path
        let gone = marks.appendingPathComponent("gone").path
        let script = """
            printf '\(Self.octal(Self.request("first")))' | nc -U "$SFTP_ASKPASS_SOCKET" > /dev/null &
            tries=0
            while [ ! -e "$ASKED" ] && [ $tries -lt 200 ]; do sleep 0.05; tries=$((tries + 1)); done
            kill $!; wait
            : > "$GONE"
            \(Self.ask)
            """

        let outcome = try runAsSSH(
            script,
            server: server,
            adding: ["ASKED": asked, "GONE": gone],
            recorder: recorder
        ) { request in
            guard request.prompt == .unknown(text: Self.bytes("first")) else {
                return .text(Self.bytes("ok"))
            }
            FileManager.default.createFile(atPath: asked, contents: nil)
            _ = waitUntil { exists(gone) }
            return .text(Self.bytes("late"))
        }

        #expect(outcome.text == "ok\nstatus:0\n")
        #expect(recorder.requests.count == 2)
        #expect(exists(gone))
    }

    @Test("Takes a reply that comes after it closed as a cancellation")
    func cancelsQuestionOpenAtClose() throws {
        let server = try AskpassServer()
        let recorder = Recorder()

        let outcome = try runAsSSH(question: "root@h's password: ", server: server, recorder: recorder) { _ in
            server.close()
            return .text(Self.bytes("hunter2"))
        }

        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(recorder.ends == 1)
        #expect(server.end == .cancelled)
    }

    @Test("Leaves the process alone when a notice is still shown as it closes")
    func keepsProcessForLateNotice() throws {
        let server = try AskpassServer()
        let recorder = Recorder()

        let outcome = try runAsSSH(
            #"SSH_ASKPASS_PROMPT=none "$SSH_ASKPASS" "$QUESTION"; echo "status:$?""#,
            server: server,
            recorder: recorder
        ) { _ in
            server.close()
            return .accept
        }

        #expect(recorder.prompts == [.notice(text: Self.bytes("question: "))])
        #expect(outcome.text == "\nstatus:0\n")
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    @Test("Ignores a second start")
    func ignoresSecondStart() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let questions = Array(repeating: #""$SSH_ASKPASS" "$QUESTION""#, count: 10)
        let shell = try launchAsSSH((questions + ["true"]).joined(separator: "; "), server: server)

        server.start(servingChildrenOf: shell.identifier, requiring: .none, onPrompt: { _ in .text(Self.bytes("first")) }, endProcess: {})
        server.start(servingChildrenOf: shell.identifier, requiring: .none, onPrompt: { _ in .text(Self.bytes("second")) }, endProcess: {})

        #expect(shell.finish().text == String(repeating: "first\n", count: 10))
    }

    @Test("Keeps the answers of two servers apart")
    func keepsServersApart() throws {
        let first = try AskpassServer()
        defer { first.close() }
        let second = try AskpassServer()
        defer { second.close() }
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let bothAsked = Latch<Void>()
        let overlapped = OSAllocatedUnfairLock(initialState: [Bool]())
        let reply: @Sendable (String) -> PromptReply = { answer in
            if asked.withLock({ $0 += 1; return $0 }) == 2 {
                bothAsked.set(())
            }
            let sawBoth = bothAsked.wait(until: Date().addingTimeInterval(10)) != nil
            overlapped.withLock { $0.append(sawBoth) }
            return .text(Self.bytes(answer))
        }
        let firstShell = try launchAsSSH(Self.ask, server: first)
        let secondShell = try launchAsSSH(Self.ask, server: second)

        first.start(servingChildrenOf: firstShell.identifier, requiring: .none, onPrompt: { _ in reply("one") }, endProcess: {})
        second.start(servingChildrenOf: secondShell.identifier, requiring: .none, onPrompt: { _ in reply("two") }, endProcess: {})

        #expect(firstShell.finish().text == "one\nstatus:0\n")
        #expect(secondShell.finish().text == "two\nstatus:0\n")
        #expect(overlapped.withLock { $0 } == [true, true])
        #expect(first.socketPath != second.socketPath)
    }

    @Test("The helper fails and ends nobody when it is not told where the application listens")
    func helperFailsWithoutSocketVariable() throws {
        var environment = try environment(socketPath: "")
        environment[SSHCommand.askpassSocketVariable] = nil

        let outcome = try Launched(script: Self.ask, environment: environment).finish()

        #expect(outcome.text == "status:1\n")
        #expect(outcome.errors.isEmpty)
    }

    @Test("The helper ends the process that asked when there is no socket to talk to")
    func helperEndsAskerWithoutSocket() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("file").path
        try #require(FileManager.default.createFile(atPath: file, contents: nil))
        let socketPaths = [
            "",
            directory.appendingPathComponent("missing").path,
            file,
            "/" + String(repeating: "a", count: 200),
        ]

        for socketPath in socketPaths {
            let outcome = try Launched(script: Self.ask, environment: environment(socketPath: socketPath)).finish()

            #expect(outcome.status == SIGTERM)
            #expect(outcome.output.isEmpty)
            #expect(outcome.errors.isEmpty)
        }
    }

    @Test("The helper fails, and talks to nobody, unless it is called with one question, as the known hosts command or as the command of a jump", arguments: [
        "",
        "one two",
        "--role hostkey h ssh-ed25519",
        "--role hostkey h ssh-ed25519 \(fingerprint) extra",
        "--role jump x",
        "--role JUMP",
        "jump --role",
        "x --role jump",
        "--role other h ssh-ed25519 \(fingerprint)",
        "--rolex hostkey h ssh-ed25519 \(fingerprint)",
        "--ROLE hostkey h ssh-ed25519 \(fingerprint)",
        "--role HOSTKEY h ssh-ed25519 \(fingerprint)",
        "hostkey --role h ssh-ed25519 \(fingerprint)",
        "x --role hostkey h ssh-ed25519",
    ])
    func helperFailsInAnyOtherShape(arguments: String) throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let (outcome, presented) = try serveAsSSH(
            #""$SSH_ASKPASS" \#(arguments); echo "status:$?""#,
            server: server,
            jump: try jumpShell("echo jumped", server: server),
            recorder: recorder
        ) { _ in .text(Self.bytes("x")) }

        #expect(outcome.text == "status:1\n")
        #expect(outcome.errors.isEmpty)
        #expect(recorder.requests.isEmpty)
        #expect(presented == nil)
        #expect(server.jump == nil)
    }

    @Test("Keeps the key the ssh it serves says the server presented, and tells the helper it took it, which writes nothing")
    func keepsPresentedKey() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let (outcome, presented) = try serveAsSSH(Self.tell(), server: server, recorder: recorder)

        #expect(outcome.text == "status:0\n")
        #expect(outcome.errors.isEmpty)
        #expect(presented == (try Self.key()))
        #expect(recorder.requests.isEmpty)
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    @Test("Keeps the last key the ssh it serves tells")
    func keepsLastPresentedKey() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let other = "SHA256:NuVYGFUv/vD+XeTuc7QadktiYL/rn9jB7dSQucnO1ns"

        let (outcome, presented) = try serveAsSSH(
            Self.tell() + "; " + Self.tell(type: "ecdsa-sha2-nistp256", fingerprint: other),
            server: server
        )

        #expect(outcome.text == "status:0\nstatus:0\n")
        #expect(presented == (try Self.key(type: "ecdsa-sha2-nistp256", fingerprint: other)))
    }

    @Test("Keeps nothing, and lets ssh go on, when ssh runs the command before it has a key")
    func keepsNothingBeforeKey() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let (outcome, presented) = try serveAsSSH(Self.tell(type: "NONE", fingerprint: "NONE"), server: server, recorder: recorder)

        #expect(outcome.text == "status:0\n")
        #expect(presented == nil)
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    private static let malformedKeys: [(String, String)] = [
        ("ssh-ed25519", String(fingerprint.dropLast())),
        ("ssh-ed25519", fingerprint + "="),
        ("ssh-ed25519", "MD5:" + String(fingerprint.dropFirst(7))),
        ("ssh;touch pwn", fingerprint),
        ("ssh-ed25519", "NONE"),
        ("", ""),
    ]

    @Test("Keeps a key of no other shape, and fails the helper so that ssh ends by itself", arguments: malformedKeys)
    func keepsNoMalformedKey(type: String, fingerprint: String) throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let (outcome, presented) = try serveAsSSH(Self.tell(type: type, fingerprint: fingerprint), server: server, recorder: recorder)

        #expect(outcome.text == "status:1\n")
        #expect(outcome.errors.isEmpty)
        #expect(presented == nil)
        #expect(recorder.ends == 0)
    }

    @Test("Keeps no key a process that is not a child of the ssh it serves tells")
    func keepsNoKeyOfStranger() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let expected = try launchAsSSH("exec sleep 30", server: server)
        defer { expected.end() }
        server.start(servingChildrenOf: expected.identifier, requiring: .none, onPrompt: { _ in .cancel }, endProcess: {})

        let stranger = try Launched(script: Self.tell(), environment: environment(socketPath: server.socketPath))
        let outcome = stranger.finish()

        // As the known hosts command the helper ends nobody: ssh ends by itself when the command fails.
        #expect(outcome.text == "status:1\n")
        #expect(server.presented(by: expected.identifier) == nil)
        #expect(server.presented(by: stranger.identifier) == nil)
    }

    @Test("Keeps no key a grandchild of the ssh it serves tells")
    func keepsNoKeyOfGrandchild() throws {
        let server = try AskpassServer()
        defer { server.close() }

        let (outcome, presented) = try serveAsSSH("/bin/sh -c \(FakeSSH.quoted(Self.tell())); true", server: server)

        #expect(outcome.text == "status:1\n")
        #expect(presented == nil)
    }

    @Test("Takes a question whose text has the shape of a key for a question")
    func takesKeyLikeTextForQuestion() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()
        let text = "--role hostkey h ssh-ed25519 \(Self.fingerprint)"

        let (outcome, presented) = try serveAsSSH(Self.ask, question: text, server: server, recorder: recorder) { _ in
            .text(Self.bytes("x"))
        }

        #expect(outcome.text == "x\nstatus:0\n")
        #expect(recorder.prompts == [.unknown(text: Self.bytes(text))])
        #expect(presented == nil)
    }

    @Test("Answers the request for the arguments of a jump with a cancellation, by its bytes, when the connection has no jump")
    func refusesJumpArguments() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()
        let request = Self.octal(PacketFramer.frame(AskpassRequest.jumpArguments.encoded()))

        let outcome = try runAsSSH(
            "printf '\(request)' | nc -U \"$SFTP_ASKPASS_SOCKET\" | od -An -v -tx1",
            server: server,
            recorder: recorder
        ) { _ in .text(Self.bytes("x")) }

        #expect(outcome.text.split(whereSeparator: \.isWhitespace).joined(separator: " ") == "00 00 00 05 01 00 00 00 00")
        #expect(recorder.requests.isEmpty)
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    // MARK: - Saved secrets

    private static func rootAccount() throws -> SecretAccount {
        .password(try ServerAccount(user: "root", host: "h", port: 22))
    }

    private static func secrets(_ store: MemorySecretStore, canSendUnasked: Bool = true) throws -> ConnectionSecrets {
        ConnectionSecrets(
            store: store,
            accounts: [.destination: try ServerAccount(user: "root", host: "h", port: 22)],
            canSendUnasked: canSendUnasked,
            asksPasswordAgain: [.destination],
            onNote: { _ in }
        )
    }

    private static func asking(_ question: String) -> String {
        #""$SSH_ASKPASS" \#(FakeSSH.quoted(question)); echo "status:$?""#
    }

    @Test("Answers a password question of the account expected with the password saved for the key its ssh told, asking nobody, once marked")
    func answersWithSaved() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.rootAccount())
        let recorder = Recorder()

        let outcome = try runAsSSH(
            Self.tell() + "; " + Self.ask,
            question: "root@h's password: ",
            server: server,
            secrets: try Self.secrets(store),
            recorder: recorder
        ) { _ in .text(Self.bytes("typed")) }

        #expect(outcome.text == "status:0\nhunter2\nstatus:0\n")
        #expect(recorder.requests.isEmpty)
        #expect(store.saved(try Self.rootAccount())?.isPending == true)
    }

    @Test("Asks, offering nothing saved and nothing to remember, when the ssh that asks told no key")
    func asksWithoutToldKey() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.rootAccount())
        let recorder = Recorder()

        let outcome = try runAsSSH(question: "root@h's password: ", server: server, secrets: try Self.secrets(store), recorder: recorder) { _ in
            .remember(Self.bytes("typed"))
        }

        #expect(outcome.text == "typed\nstatus:0\n")
        #expect(recorder.requests == [PromptRequest(
            prompt: .password(account: Self.bytes("root@h")), attempt: 1, notice: .otherHostKey,
            offersSaved: false, offersRemember: false, remembersByDefault: false
        )])
        #expect(store.saved(try Self.rootAccount())?.isPending == false)
    }

    @Test("Says in the question what it offers of the saved secret, and answers with it, once marked, when the person asks for it")
    func offersSavedAndUsesIt() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.rootAccount())
        let recorder = Recorder()

        let outcome = try runAsSSH(
            Self.tell() + "; " + Self.ask,
            question: "root@h's password: ",
            server: server,
            secrets: try Self.secrets(store, canSendUnasked: false),
            recorder: recorder
        ) { _ in .useSaved }

        #expect(outcome.text == "status:0\nhunter2\nstatus:0\n")
        #expect(recorder.requests == [PromptRequest(
            prompt: .password(account: Self.bytes("root@h")), attempt: 1, notice: nil,
            offersSaved: true, offersRemember: true, remembersByDefault: true
        )])
        #expect(store.saved(try Self.rootAccount())?.isPending == true)
    }

    @Test("Asks again, as the same attempt and without offering it, when it cannot mark the saved secret the person asked for")
    func asksAgainWhenCannotMark() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.rootAccount())
        store.failsSaving = true
        let recorder = Recorder()

        let outcome = try runAsSSH(
            Self.tell() + "; " + Self.ask,
            question: "root@h's password: ",
            server: server,
            secrets: try Self.secrets(store, canSendUnasked: false),
            recorder: recorder
        ) { request in request.offersSaved ? .useSaved : .text(Self.bytes("typed")) }

        #expect(outcome.text == "status:0\ntyped\nstatus:0\n")
        #expect(recorder.requests.map(\.attempt) == [1, 1])
        #expect(recorder.requests.map(\.offersSaved) == [true, false])
        #expect(store.saved(try Self.rootAccount())?.isPending == false)
    }

    @Test("Ends the connection when the saved secret is the answer where it was not offered", arguments: [false, true])
    func endsOnSavedNotOffered(hasSecrets: Bool) throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            question: "root@h's password: ",
            server: server,
            secrets: hasSecrets ? try Self.secrets(MemorySecretStore()) : nil,
            recorder: recorder
        ) { _ in .useSaved }

        #expect(recorder.requests.count == 1)
        #expect(recorder.ends == 1)
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(server.end == .cancelled)
    }

    @Test("Hands to ssh as typed text what was typed to be remembered where nothing could be remembered")
    func handsRememberedAsText() throws {
        let server = try AskpassServer()
        defer { server.close() }

        let outcome = try runAsSSH(question: "root@h's password: ", server: server) { _ in .remember(Self.bytes("typed")) }

        #expect(outcome.text == "typed\nstatus:0\n")
        #expect(server.end == nil)
    }

    @Test("Offers the password saved for another key once the person accepted, in the question about it, the key its ssh told")
    func offersAfterAcceptingKey() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.rootAccount())
        let question = Self.hostKeyQuestion.replacingOccurrences(of: Self.fingerprint, with: Self.otherFingerprint)
        let recorder = Recorder()

        let outcome = try runAsSSH(
            [Self.tell(fingerprint: Self.otherFingerprint), Self.asking(question), Self.asking("root@h's password: ")].joined(separator: "; "),
            server: server,
            secrets: try Self.secrets(store),
            recorder: recorder
        ) { request in request.offersSaved ? .useSaved : .accept }

        #expect(outcome.text == "status:0\n\(Self.otherFingerprint)\nstatus:0\nhunter2\nstatus:0\n")
        #expect(recorder.requests.map(\.notice) == [nil, .otherHostKey])
        #expect(recorder.requests.map(\.offersSaved) == [false, true])
    }

    // MARK: - The jump

    private static let becomeJump = #""$SSH_ASKPASS" --role jump; echo "status:$?""#
    private static let otherFingerprint = "SHA256:NuVYGFUv/vD+XeTuc7QadktiYL/rn9jB7dSQucnO1ns"

    private func jumpShell(
        _ script: String,
        server: AskpassServer,
        question: String = "question: ",
        adding extra: [String: String] = [:]
    ) throws -> JumpCommand {
        JumpCommand(
            program: "/bin/sh",
            arguments: ["-c", script],
            environment: try environment(socketPath: server.socketPath, question: question).merging(extra) { _, added in added }
        )
    }

    private static func lines(_ outcome: LaunchOutcome) -> [String] {
        outcome.text.split(separator: "\n").map(String.init)
    }

    private static func process(_ label: String, in outcome: LaunchOutcome) -> pid_t? {
        lines(outcome).first { $0.hasPrefix(label + ":") }.flatMap { pid_t($0.dropFirst(label.count + 1)) }
    }

    @Test("Gives what to become for the jump once, to a child of the ssh it serves, and takes that child for the ssh of the jump")
    func givesJumpOnce() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            Self.becomeJump + "; " + Self.becomeJump,
            server: server,
            jump: try jumpShell(#"echo "jump:$$""#, server: server),
            recorder: recorder
        ) { _ in .cancel }

        let jump = try #require(Self.process("jump", in: outcome))
        #expect(Self.lines(outcome) == ["jump:\(jump)", "status:0", "status:1"])
        #expect(server.jump == jump)
        #expect(recorder.requests.isEmpty)
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    @Test("Gives what to become for the jump to no grandchild of the ssh it serves, and keeps it for its child")
    func givesJumpToNoGrandchild() throws {
        let server = try AskpassServer()
        defer { server.close() }

        let outcome = try runAsSSH(
            "/bin/sh -c \(FakeSSH.quoted(Self.becomeJump)); \(Self.becomeJump)",
            server: server,
            jump: try jumpShell(#"echo "jump:$$""#, server: server)
        ) { _ in .cancel }

        let jump = try #require(Self.process("jump", in: outcome))
        #expect(Self.lines(outcome) == ["status:1", "jump:\(jump)", "status:0"])
        #expect(server.jump == jump)
    }

    @Test("Gives what to become for the jump to no process the ssh it serves did not run")
    func givesJumpToNoStranger() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let expected = try launchAsSSH("exec sleep 30", server: server)
        defer { expected.end() }
        server.start(
            servingChildrenOf: expected.identifier,
            requiring: .none,
            jump: try jumpShell("echo jumped", server: server),
            onPrompt: { _ in .cancel },
            endProcess: {}
        )

        let outcome = try Launched(script: Self.becomeJump, environment: environment(socketPath: server.socketPath)).finish()

        #expect(outcome.text == "status:1\n")
        #expect(server.jump == nil)
    }

    @Test("Gives nothing to become when the connection has no jump")
    func givesNoJumpWithoutOne() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(Self.becomeJump, server: server, recorder: recorder) { _ in .cancel }

        #expect(outcome.text == "status:1\n")
        #expect(server.jump == nil)
        #expect(recorder.ends == 0)
        #expect(server.end == nil)
    }

    @Test("Gives nothing to become to a helper not signed as required, and ends ssh")
    func givesNoJumpToUntrustedHelper() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            Self.becomeJump,
            server: server,
            adding: ["SSH_ASKPASS": try helpers.copy(signedAs: "trial-b").path],
            requiring: try Self.trialRequirement(),
            jump: try jumpShell("echo jumped", server: server),
            recorder: recorder
        ) { _ in .cancel }

        #expect(outcome.text == "status:1\n")
        #expect(server.jump == nil)
        #expect(recorder.ends == 1)
        #expect(server.end == .helperNotTrusted)
    }

    @Test("Gives nothing to become to a child of the jump: the ssh of the jump goes nowhere through another")
    func givesNoJumpToJump() throws {
        let server = try AskpassServer()
        defer { server.close() }

        let outcome = try runAsSSH(
            Self.becomeJump,
            server: server,
            jump: try jumpShell(#"echo "jump:$$"; "$SSH_ASKPASS" --role jump; echo "inner:$?""#, server: server)
        ) { _ in .cancel }

        let jump = try #require(Self.process("jump", in: outcome))
        #expect(Self.lines(outcome) == ["jump:\(jump)", "inner:1", "status:0"])
        #expect(server.jump == jump)
    }

    @Test("Serves the questions and the keys of a child of the jump, says they come from the jump, and counts the attempts of each ssh apart")
    func servesChildrenOfJump() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()
        let passphrase = "Enter passphrase for key '/Users/u/.ssh/id': "
        let main = [
            Self.becomeJump,
            #""$SSH_ASKPASS" "$QUESTION"; echo "main-asked:$?""#,
            #""$SSH_ASKPASS" "$QUESTION"; echo "main-asked:$?""#,
            Self.tell(type: "ecdsa-sha2-nistp256", fingerprint: Self.otherFingerprint),
        ].joined(separator: "; ")
        let jump = #""$SSH_ASKPASS" "$QUESTION"; echo "jump-asked:$?"; "# + Self.tell() + #"; echo "jump:$$""#

        let (outcome, presented) = try serveAsSSH(
            main,
            question: passphrase,
            server: server,
            jump: try jumpShell(jump, server: server, question: passphrase),
            recorder: recorder
        ) { _ in .text(Self.bytes("pass")) }

        let jumpProcess = try #require(Self.process("jump", in: outcome))
        #expect(Self.lines(outcome) == [
            "pass", "jump-asked:0", "status:0", "jump:\(jumpProcess)", "status:0",
            "pass", "main-asked:0", "pass", "main-asked:0", "status:0",
        ])
        let asked = SSHPrompt.passphrase(keyPath: Self.bytes("/Users/u/.ssh/id"))
        #expect(recorder.requests == [
            PromptRequest(prompt: asked, attempt: 1, origin: .jump),
            PromptRequest(prompt: asked, attempt: 1, origin: .destination),
            PromptRequest(prompt: asked, attempt: 2, origin: .destination),
        ])
        #expect(server.presented(by: jumpProcess) == (try Self.key()))
        #expect(presented == (try Self.key(type: "ecdsa-sha2-nistp256", fingerprint: Self.otherFingerprint)))
    }

    @Test("Tells which ssh asks by the parent of the helper that brings the question, never by its text")
    func tellsOriginByParent() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        _ = try runAsSSH(
            Self.becomeJump + #"; "$SSH_ASKPASS" "$QUESTION""#,
            question: "root@bastion's password: ",
            server: server,
            jump: try jumpShell(#""$SSH_ASKPASS" "$QUESTION"; true"#, server: server, question: "root@destination's password: "),
            recorder: recorder
        ) { _ in .text(Self.bytes("x")) }

        #expect(recorder.requests == [
            PromptRequest(prompt: .password(account: Self.bytes("root@destination")), attempt: 1, origin: .jump),
            PromptRequest(prompt: .password(account: Self.bytes("root@bastion")), attempt: 1, origin: .destination),
        ])
    }

    @Test("Serves no grandchild of the jump")
    func servesNoGrandchildOfJump() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()
        let inner = #""$SSH_ASKPASS" "$QUESTION"; echo "inner:$?""#

        let outcome = try runAsSSH(
            Self.becomeJump,
            server: server,
            jump: try jumpShell("/bin/sh -c \(FakeSSH.quoted(inner)); echo done", server: server),
            recorder: recorder
        ) { _ in .text(Self.bytes("secret")) }

        #expect(Self.lines(outcome) == ["done", "status:0"])
        #expect(recorder.requests.isEmpty)
        #expect(server.end == nil)
    }

    @Test("Serves no child of the jump once the jump is no longer a child of the ssh it serves, as when its number names another process")
    func servesNoChildOfOrphanedJump() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let marks = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: marks) }
        let recorder = Recorder()
        let main = """
            "$SSH_ASKPASS" --role jump &
            i=0; while [ ! -e "$MARKS/jumped" ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
            exit 0
            """
        let jump = """
            echo $$ > "$MARKS/jump.pid"; : > "$MARKS/jumped"
            i=0; while [ "$(ps -o ppid= -p $$ | tr -d ' ')" != 1 ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
            "$SSH_ASKPASS" "$QUESTION"; echo "status:$?" > "$MARKS/asked"
            """

        let outcome = try runAsSSH(
            main,
            server: server,
            adding: ["MARKS": marks.path],
            jump: try jumpShell(jump, server: server, adding: ["MARKS": marks.path]),
            recorder: recorder
        ) { _ in .text(Self.bytes("secret")) }

        let jumpProcess = try #require(Int32(String(decoding: try Data(contentsOf: marks.appendingPathComponent("jump.pid")), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(outcome.status == 0)
        #expect(server.jump == jumpProcess)
        #expect(FakeSSH.waitForEnd(of: jumpProcess))
        #expect(recorder.requests.isEmpty)
        #expect(!exists(marks.appendingPathComponent("asked").path))
    }

    @Test("Gives nothing to become over a connection it took before it closed")
    func givesNoJumpOnceClosed() throws {
        let server = try AskpassServer()
        let signal = FileManager.default.temporaryDirectory.appendingPathComponent("late-jump-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: signal) }
        let request = Self.octal(PacketFramer.frame(AskpassRequest.jumpArguments.encoded()))
        let wait = "i=0; while [ ! -e \(FakeSSH.quoted(signal.path)) ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i + 1)); done"
        let script = "(\(wait); printf '\(request)') | nc -U \"$\(SSHCommand.askpassSocketVariable)\" | od -An -v -tx1; echo done"
        let shell = try launchAsSSH(script, server: server)
        server.start(
            servingChildrenOf: shell.identifier,
            requiring: .none,
            jump: try jumpShell("echo jumped", server: server),
            onPrompt: { _ in .cancel },
            endProcess: {}
        )
        try #require(waitUntil { Self.socketPaths().filter { $0 == server.socketPath }.count == 2 })

        server.close()
        try Data().write(to: signal)
        let outcome = shell.finish()

        #expect(outcome.text.split(whereSeparator: \.isWhitespace).joined(separator: " ") == "00 00 00 05 01 00 00 00 00 done")
        #expect(server.jump == nil)
    }

    @Test("Notes the jump as the ssh whose question ended the connection, and the helper of the jump ends it")
    func notesJumpAsEnding() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let recorder = Recorder()

        let outcome = try runAsSSH(
            Self.becomeJump,
            server: server,
            jump: try jumpShell(#""$SSH_ASKPASS" "$QUESTION"; echo "jump-asked:$?""#, server: server, question: "root@b's password: "),
            recorder: recorder
        ) { _ in .cancel }

        #expect(recorder.requests.map(\.origin) == [.jump])
        #expect(recorder.ends == 1)
        #expect(server.end == .cancelled)
        #expect(server.endOrigin == .jump)
        #expect(outcome.text == "status:\(128 + SIGTERM)\n")
    }

    @Test("The helper ends the process that asked when it cannot hand the answer over")
    func helperEndsAskerWhenAnswerCannotBeWritten() throws {
        let server = try AskpassServer()
        defer { server.close() }

        let outcome = try runAsSSH(#""$SSH_ASKPASS" "$QUESTION" >&-; echo "status:$?""#, server: server) { _ in
            .text(Self.bytes("secret"))
        }

        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.isEmpty)
    }

    @Test("The helper leaves its standard input alone")
    func helperLeavesInputAlone() throws {
        let server = try AskpassServer()
        defer { server.close() }

        let outcome = try runAsSSH(
            #""$SSH_ASKPASS" "$QUESTION" > /dev/null; echo "status:$?"; cat"#,
            server: server,
            input: Self.bytes("abc")
        ) { _ in .text(Self.bytes("x")) }

        #expect(outcome.text == "status:0\nabc")
    }

    @Test("The helper writes only the answer, and nothing when there is none")
    func helperWritesOnlyAnswer() throws {
        let server = try AskpassServer()
        defer { server.close() }

        let outcome = try runAsSSH(
            #""$SSH_ASKPASS" "$QUESTION"; "$SSH_ASKPASS" "$QUESTION"; exit $?"#,
            server: server
        ) { request in
            request.attempt == 1 ? .text(Self.bytes("x")) : .cancel
        }

        #expect(outcome.text == "x\n")
        #expect(outcome.errors.isEmpty)
        #expect(outcome.status == SIGTERM)
    }

    @Test("Refuses a folder that would make the socket path too long, and creates nothing in it")
    func refusesLongPath() throws {
        let fits = try makeDirectory(pathLength: 79)
        defer { try? FileManager.default.removeItem(at: fits) }
        let tooLong = try makeDirectory(pathLength: 80)
        defer { try? FileManager.default.removeItem(at: tooLong) }

        let server = try AskpassServer(in: fits)
        defer { server.close() }
        let outcome = try runAsSSH(server: server) { _ in .text(Self.bytes("ok")) }

        #expect(server.socketPath.utf8.count == AskpassChannel.maxPathLength)
        #expect(outcome.text == "ok\nstatus:0\n")
        #expect(throws: AskpassError.socketPathTooLong) {
            try AskpassServer(in: tooLong)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: tooLong.path).isEmpty)
    }

    @Test("Reports a folder that does not exist")
    func reportsMissingFolder() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString.prefix(8))")

        #expect(throws: AskpassError.systemCallFailed(errno: ENOENT)) {
            try AskpassServer(in: missing)
        }
    }

    @Test("Leaves no folder behind when it cannot create its pipe")
    func cleansUpAfterPipeFailure() throws {
        let directory = try makeDirectory(pathLength: 79)
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(throws: AskpassError.systemCallFailed(errno: EMFILE)) {
            try AskpassServer(in: directory, makePipe: { _ in
                errno = EMFILE
                return -1
            })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("Leaves no descriptor open when it cannot create its socket")
    func cleansUpAfterSocketFailure() throws {
        let directory = try makeDirectory(pathLength: 79)
        defer { try? FileManager.default.removeItem(at: directory) }
        let unbound = Self.socketPaths().filter(\.isEmpty).count

        for _ in 0..<300 {
            let wake = OSAllocatedUnfairLock(initialState: [Int32]())
            #expect(throws: AskpassError.systemCallFailed(errno: ENOENT)) {
                // The folder disappears right after it is created, so the socket has nowhere to go.
                try AskpassServer(in: directory, makePipe: { ends in
                    for folder in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
                        rmdir(directory.appendingPathComponent(folder).path)
                    }
                    let result = Self.makeHighPipe(ends, range: 2)
                    let numbers = ends.map { [$0[0], $0[1]] } ?? []
                    wake.withLock { $0 = numbers }
                    return result
                })
            }
            try #require(wake.withLock { $0 }.count == 2)
            try #require(!wake.withLock { $0 }.contains(where: Self.isOpen))
        }

        // The socket that had nowhere to go has no name to tell it by, so these are counted:
        // other tests have a few of their own for an instant, not hundreds.
        #expect(waitUntil(seconds: 5) { Self.socketPaths().filter(\.isEmpty).count - unbound < 100 })
    }

    @Test("Closes nothing a second time")
    func closesOnlyOnce() throws {
        for _ in 0..<50 {
            let server = try AskpassServer()
            server.close()
            // These take the numbers the server has just let go of.
            let pipe = try PipeIO.makePipe()
            defer {
                close(pipe.readEnd)
                close(pipe.writeEnd)
            }

            server.close()

            #expect(fcntl(pipe.readEnd, F_GETFD) != -1)
            #expect(fcntl(pipe.writeEnd, F_GETFD) != -1)
        }
    }

    @Test("Asks nothing about a question that comes once it is closed, over a connection it had taken before")
    func asksNothingAboutLateQuestion() throws {
        let server = try AskpassServer()
        let recorder = Recorder()
        let signal = FileManager.default.temporaryDirectory
            .appendingPathComponent("late-question-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: signal) }
        // In the place of the helper, a child that connects at once and sends its question
        // when the test tells it to, by making a file.
        let question = Self.octal(Self.request("root@h's password: "))
        let wait = "i=0; while [ ! -e \(FakeSSH.quoted(signal.path)) ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i + 1)); done"
        let script = "(\(wait); printf '\(question)') | nc -U \"$\(SSHCommand.askpassSocketVariable)\" > /dev/null; echo done"
        let shell = try launchAsSSH(script, server: server)
        server.start(
            servingChildrenOf: shell.identifier,
            requiring: .none,
            onPrompt: { request in
                recorder.add(request)
                return .text(Self.bytes("x"))
            },
            endProcess: { recorder.addEnd() }
        )
        // The server has taken the connection once there is a second socket at its path.
        try #require(waitUntil { Self.socketPaths().filter { $0 == server.socketPath }.count == 2 })

        server.close()
        try Data().write(to: signal)
        let outcome = shell.finish()

        #expect(outcome.text == "done\n")
        #expect(recorder.requests.isEmpty)
        #expect(recorder.ends == 1)
        #expect(server.end == .cancelled)
    }

    @Test("Asks nothing more once it is closed")
    func asksNothingOnceClosed() throws {
        let server = try AskpassServer()
        let recorder = Recorder()

        let outcome = try runAsSSH(
            #""$SSH_ASKPASS" "$QUESTION" & "$SSH_ASKPASS" "$QUESTION" & wait; echo done"#,
            server: server,
            recorder: recorder
        ) { _ in
            // Time for the other helper to be waiting its turn.
            usleep(300_000)
            server.close()
            return .text(Self.bytes("x"))
        }

        // Nobody is asked anything more, whichever way the helper waiting its turn ends. Usually the server
        // stops before taking it; on a busy Mac it can take it first (seen 2 times in 6 runs with the
        // efficiency cores full), and then it ends the process once more. Either way the first helper, told
        // to cancel, ends the shell that ran it.
        #expect(recorder.requests.count == 1)
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect([1, 2].contains(recorder.ends), "ends \(recorder.ends)")
    }

    @Test("Creates the folder and the socket for the user only")
    func createsPrivateSocket() throws {
        let server = try AskpassServer()
        defer { server.close() }
        let folder = URL(fileURLWithPath: server.socketPath).deletingLastPathComponent().path

        #expect(try mode(of: folder) == S_IFDIR | 0o700)
        #expect(try mode(of: server.socketPath) == S_IFSOCK | 0o600)
        #expect(folder.hasPrefix(FileManager.default.temporaryDirectory.path + "/sftp-askpass."))
    }

    @Test("Removes the socket and its folder when it closes")
    func removesSocketOnClose() throws {
        let server = try AskpassServer()
        let folder = URL(fileURLWithPath: server.socketPath).deletingLastPathComponent().path
        try #require(exists(server.socketPath))

        server.close()
        server.close()
        let outcome = try runAsSSH(server: server) { _ in .text(Self.bytes("x")) }

        #expect(!exists(server.socketPath))
        #expect(!exists(folder))
        // The helper finds nobody to ask, and ends the shell that ran it.
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
    }

    @Test("Removes the socket when nothing holds the server any more")
    func removesSocketWhenReleased() throws {
        var paths: [String] = []
        do {
            let idle = try AskpassServer()
            let serving = try AskpassServer()
            serving.start(servingChildrenOf: 1, requiring: .none, onPrompt: { _ in .cancel }, endProcess: {})
            paths = [idle.socketPath, serving.socketPath]
            withExtendedLifetime((idle, serving)) {
                #expect(paths.allSatisfy(exists))
            }
        }

        #expect(!paths.contains(where: exists))
    }

    @Test("Leaves no descriptor open once it is closed", arguments: [false, true])
    func releasesDescriptors(isStarted: Bool) throws {
        let wake = OSAllocatedUnfairLock(initialState: [Int32]())
        let server = try AskpassServer(in: FileManager.default.temporaryDirectory) { ends in
            let result = Self.makeHighPipe(ends, range: isStarted ? 1 : 0)
            let numbers = ends.map { [$0[0], $0[1]] } ?? []
            wake.withLock { $0 = numbers }
            return result
        }
        let pipe = wake.withLock { $0 }
        try #require(pipe.count == 2 && pipe.allSatisfy(Self.isOpen))
        try #require(Self.socketPaths().filter { $0 == server.socketPath }.count == 1)
        if isStarted {
            server.start(servingChildrenOf: 1, requiring: .none, onPrompt: { _ in .cancel }, endProcess: {})
        }

        server.close()

        // The thread closes what is its own a moment after close() returns.
        #expect(waitUntil(seconds: 5) {
            !pipe.contains(where: Self.isOpen) && !Self.socketPaths().contains(server.socketPath)
        })
    }

    @Test("Keeps its pipe and its listening socket out of the processes this program launches")
    func keepsDescriptorsOutOfLaunchedProcesses() throws {
        let server = try AskpassServer()
        defer { server.close() }
        for descriptor in [server.listener, server.wake.readEnd, server.wake.writeEnd] {
            #expect(fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0)
        }
    }
}
