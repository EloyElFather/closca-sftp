// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Askpass client", .timeLimit(.minutes(1)), .onOwnThreads)
struct AskpassClientTests {
    // Plays the part of the application: takes one connection, reads its request
    // and sends back the bytes it was given, whatever they are.
    private final class FakeApplication: Sendable {
        let socketPath: String
        private let folder: URL
        private let listener: Int32
        private let request = Latch<[UInt8]?>()

        init(replying reply: [UInt8]) throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("askpass-client-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            socketPath = folder.appendingPathComponent("s").path
            listener = socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(listener >= 0)
            try AskpassChannel.withAddress(of: socketPath) { [listener] address, length in
                try #require(bind(listener, address, length) == 0)
            }
            try #require(listen(listener, 1) == 0)

            Thread.detachNewThread { [listener, request] in
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else {
                    request.set(nil)
                    return
                }
                request.set(try? AskpassChannel.receive(from: connection))
                // Writing to a helper that has left would end the tests with SIGPIPE.
                if fcntl(connection, F_SETNOSIGPIPE, 1) == 0 {
                    try? PipeIO.writeAll(reply, to: connection)
                }
                close(connection)
            }
        }

        // The request that came, without its length, or `nil` if none came whole.
        var received: [UInt8]? {
            request.wait(until: Date().addingTimeInterval(5)) ?? nil
        }

        deinit {
            close(listener)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static let cancelling: [UInt8] = [0, 0, 0, 5, 0x01, 0, 0, 0, 0]
    private static let ask = #""$SSH_ASKPASS" "$QUESTION"; echo "status:$?""#

    private static func missingSocket() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    }

    // Starts a shell in the place of ssh, which runs the helper and writes how it ended, if it gets to.
    private func runAsSSH(_ script: String = ask, socketPath: String, hint: String? = nil) throws -> LaunchOutcome {
        var environment = [
            "PATH": "/usr/bin:/bin",
            "SSH_ASKPASS": try builtProduct("sftp-askpass").path,
            SSHCommand.askpassSocketVariable: socketPath,
            "QUESTION": "root@h's password: ",
            "FINGERPRINT": Self.fingerprint,
        ]
        environment["SSH_ASKPASS_PROMPT"] = hint
        return try Launched(script: script, environment: environment).finish()
    }

    @Test("Sends the question and returns the answer")
    func returnsAnswer() throws {
        let application = try FakeApplication(replying: [0, 0, 0, 8, 0x00, 0, 0, 0, 3, 0x79, 0x65, 0x73])

        let answer = try AskpassClient.ask(
            prompt: [0x68, 0xFF, 0x69],
            hint: Self.bytes("confirm"),
            socketPath: application.socketPath
        )

        #expect(answer == Self.bytes("yes"))
        #expect(application.received == AskpassRequest.prompt(hint: Self.bytes("confirm"), prompt: [0x68, 0xFF, 0x69]).encoded())
    }

    @Test("Returns an empty answer as an answer")
    func returnsEmptyAnswer() throws {
        let application = try FakeApplication(replying: [0, 0, 0, 5, 0x00, 0, 0, 0, 0])

        #expect(try AskpassClient.ask(prompt: [0x3F], hint: [], socketPath: application.socketPath) == [])
    }

    @Test("Returns nothing when the application cancels")
    func returnsNothingOnCancel() throws {
        let application = try FakeApplication(replying: [0, 0, 0, 5, 0x01, 0, 0, 0, 0])

        #expect(try AskpassClient.ask(prompt: [0x3F], hint: [], socketPath: application.socketPath) == nil)
    }

    @Test("Refuses a response it cannot read", arguments: [
        ([], AskpassError.connectionClosed),
        ([0, 0], AskpassError.connectionClosed),
        ([0, 0, 0, 0], AskpassError.emptyMessage),
        ([0, 1, 0, 1], AskpassError.messageTooLarge),
        ([0, 0, 0, 8, 0x00, 0, 0], AskpassError.connectionClosed),
        ([0, 0, 0, 5, 0x03, 0, 0, 0, 0], AskpassError.unknownStatus(3)),
        ([0, 0, 0, 6, 0x00, 0, 0, 0, 0, 0x79], AskpassError.trailingBytes),
    ] as [([UInt8], AskpassError)])
    func refusesUnreadableResponse(reply: [UInt8], error: AskpassError) throws {
        let application = try FakeApplication(replying: reply)

        #expect(throws: error) {
            try AskpassClient.ask(prompt: [0x3F], hint: [], socketPath: application.socketPath)
        }
    }

    @Test("Refuses a response whose answer is cut short")
    func refusesTruncatedAnswer() throws {
        let application = try FakeApplication(replying: [0, 0, 0, 6, 0x00, 0, 0, 0, 3, 0x79])

        #expect(throws: DecodeError.truncated) {
            try AskpassClient.ask(prompt: [0x3F], hint: [], socketPath: application.socketPath)
        }
    }

    @Test("Refuses to send a question that does not fit in a message")
    func refusesTooLongQuestion() throws {
        let application = try FakeApplication(replying: [0, 0, 0, 5, 0x00, 0, 0, 0, 0])
        let prompt = [UInt8](repeating: 0x61, count: AskpassChannel.maxMessageLength)

        #expect(throws: AskpassError.messageTooLarge) {
            try AskpassClient.ask(prompt: prompt, hint: [], socketPath: application.socketPath)
        }
        #expect(application.received == nil)
    }

    @Test("Reports a socket that is not there")
    func reportsMissingSocket() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path

        #expect(throws: AskpassError.systemCallFailed(errno: ENOENT)) {
            try AskpassClient.ask(prompt: [0x3F], hint: [], socketPath: missing)
        }
        #expect(throws: AskpassError.socketPathTooLong) {
            try AskpassClient.ask(prompt: [0x3F], hint: [], socketPath: "/" + String(repeating: "a", count: 103))
        }
    }

    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    private static let taken: [UInt8] = [0, 0, 0, 5, 0x00, 0, 0, 0, 0]
    private static let tell = #""$SSH_ASKPASS" --role hostkey h ssh-ed25519 "$FINGERPRINT"; echo "status:$?""#

    @Test("Tells the key the server presented and says the application took it")
    func tellsHostKey() throws {
        let application = try FakeApplication(replying: Self.taken)

        let taken = try AskpassClient.tellHostKey(
            host: Self.bytes("[h]:22"),
            type: Self.bytes("ssh-ed25519"),
            fingerprint: Self.bytes(Self.fingerprint),
            socketPath: application.socketPath
        )

        #expect(taken)
        #expect(application.received == AskpassRequest.hostKey(
            host: Self.bytes("[h]:22"),
            type: Self.bytes("ssh-ed25519"),
            fingerprint: Self.bytes(Self.fingerprint)
        ).encoded())
    }

    @Test("Says the application did not take the key when it answers anything but an empty answer", arguments: [
        [0, 0, 0, 5, 0x01, 0, 0, 0, 0],
        [0, 0, 0, 6, 0x00, 0, 0, 0, 1, 0x78],
    ] as [[UInt8]])
    func tellsHostKeyNotTaken(reply: [UInt8]) throws {
        let application = try FakeApplication(replying: reply)

        #expect(try !AskpassClient.tellHostKey(host: [0x68], type: [0x74], fingerprint: [0x66], socketPath: application.socketPath))
    }

    @Test("Reports an application that cannot be reached when it tells the key")
    func reportsMissingApplicationForHostKey() {
        #expect(throws: AskpassError.systemCallFailed(errno: ENOENT)) {
            try AskpassClient.tellHostKey(host: [0x68], type: [0x74], fingerprint: [0x66], socketPath: Self.missingSocket())
        }
    }

    @Test("The helper writes nothing and succeeds when the application takes the key")
    func helperTellsHostKey() throws {
        let application = try FakeApplication(replying: Self.taken)

        let outcome = try runAsSSH(Self.tell, socketPath: application.socketPath)

        #expect(outcome.text == "status:0\n")
        #expect(outcome.errors.isEmpty)
        #expect(application.received == AskpassRequest.hostKey(
            host: Self.bytes("h"),
            type: Self.bytes("ssh-ed25519"),
            fingerprint: Self.bytes(Self.fingerprint)
        ).encoded())
    }

    @Test("The helper fails, writing nothing and ending nobody, when the application does not take the key", arguments: [
        [0, 0, 0, 5, 0x01, 0, 0, 0, 0],
        [0, 0, 0, 6, 0x00, 0, 0, 0, 1, 0x78],
        [0, 0, 0, 8, 0x00, 0, 0],
        [],
    ] as [[UInt8]])
    func helperFailsWhenKeyIsNotTaken(reply: [UInt8]) throws {
        let application = try FakeApplication(replying: reply)

        let outcome = try runAsSSH(Self.tell, socketPath: application.socketPath)

        // ssh ends by itself when its known hosts command fails.
        #expect(outcome.text == "status:1\n")
        #expect(outcome.errors.isEmpty)
    }

    @Test("The helper fails, ending nobody, when there is no application to tell the key to")
    func helperFailsWithoutApplicationForHostKey() throws {
        let outcome = try runAsSSH(Self.tell, socketPath: Self.missingSocket())

        #expect(outcome.text == "status:1\n")
        #expect(outcome.errors.isEmpty)
    }

    @Test("Tells when ssh would take a helper that fails for an empty answer", arguments: [
        ("", true),
        ("confirm", false),
        ("none", false),
        ("other", true),
        ("Confirm", true),
        ("none ", true),
    ])
    func tellsWhenFailureIsAnAnswer(hint: String, expected: Bool) {
        #expect(AskpassClient.failureIsTakenAsAnswer(hint: Self.bytes(hint)) == expected)
    }

    @Test("Asks the process that runs the helper to end, and waits until it is gone", arguments: [1, 777] as [pid_t])
    func endsAsker(parentAfterwards: pid_t) {
        var asker: pid_t = 500
        var signals: [[Int32]] = []
        var checksAfterSignal = 0

        AskpassClient.endAsker(
            parent: {
                if !signals.isEmpty {
                    // Gone a little after the signal, not at once.
                    checksAfterSignal += 1
                    if checksAfterSignal == 3 {
                        asker = parentAfterwards
                    }
                }
                return asker
            },
            kill: { process, signal in
                signals.append([process, signal])
                return 0
            },
            killDelay: 30
        )

        #expect(signals == [[500, SIGTERM]])
        #expect(asker == parentAfterwards)
    }

    @Test("Kills a process that does not end when it is asked to, after giving it time")
    func killsAskerThatStays() {
        var asker: pid_t = 500
        var signals: [[Int32]] = []
        let start = Date()

        AskpassClient.endAsker(
            parent: { asker },
            kill: { process, signal in
                signals.append([process, signal])
                if signal == SIGKILL {
                    asker = 1
                }
                return 0
            },
            killDelay: 0.2
        )

        #expect(signals == [[500, SIGTERM], [500, SIGKILL]])
        #expect(Date().timeIntervalSince(start) >= 0.2)
    }

    @Test("Stops waiting for a process that is still there after being killed")
    func stopsWaitingForAskerThatStays() {
        var signals: [Int32] = []

        AskpassClient.endAsker(
            parent: { 500 },
            kill: { _, signal in
                signals.append(signal)
                return 0
            },
            killDelay: 0.05
        )

        #expect(signals == [SIGTERM, SIGKILL])
    }

    @Test("Signals nobody when the process that ran the helper is already gone", arguments: [1, 0, -1] as [pid_t])
    func signalsNobodyWithoutAsker(parent: pid_t) {
        var signals = 0

        AskpassClient.endAsker(
            parent: { parent },
            kill: { _, _ in
                signals += 1
                return 0
            },
            killDelay: 0.05
        )

        #expect(signals == 0)
    }

    @Test("The helper ends the process that asked when the application goes away without answering", arguments: [
        [],
        [0, 0, 0, 8, 0x00, 0, 0],
        [0, 0, 0, 5, 0x02, 0, 0, 0, 0],
    ] as [[UInt8]])
    func helperEndsAskerWithoutAnswer(reply: [UInt8]) throws {
        let application = try FakeApplication(replying: reply)

        let outcome = try runAsSSH(socketPath: application.socketPath)

        // The shell never gets to see how the helper ended: it would take that for an answer.
        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.isEmpty)
        #expect(application.received != nil)
    }

    @Test("The helper ends the process that asked when the application cannot be reached")
    func helperEndsAskerWithoutApplication() throws {
        let outcome = try runAsSSH(socketPath: Self.missingSocket())

        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.isEmpty)
    }

    @Test("The helper kills a process that asked and does not end when it is asked to")
    func helperKillsAskerThatStays() throws {
        let start = Date()

        let outcome = try runAsSSH("trap '' TERM; \(Self.ask)", socketPath: Self.missingSocket())

        #expect(outcome.status == SIGKILL)
        #expect(outcome.output.isEmpty)
        #expect(Date().timeIntervalSince(start) >= 1.9)
    }

    @Test("The helper fails and ends nobody when ssh takes its failure for a no or expects no answer", arguments: [
        "confirm", "none",
    ])
    func helperEndsNobodyWhenFailureIsNotAnAnswer(hint: String) throws {
        let outcome = try runAsSSH(socketPath: Self.missingSocket(), hint: hint)

        #expect(outcome.text == "status:1\n")
        #expect(outcome.errors.isEmpty)
    }

    @Test("The helper ends the process that asked when the application cancels: the app ended its ssh, and through a jump it may be another one")
    func helperEndsAskerOnCancel() throws {
        let application = try FakeApplication(replying: Self.cancelling)

        let outcome = try runAsSSH(socketPath: application.socketPath)

        #expect(outcome.status == SIGTERM)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.isEmpty)
        #expect(application.received != nil)
    }

    @Test("The helper fails and ends nobody when the application cancels a question ssh takes a failure for a no at, or expects no answer to", arguments: [
        "confirm", "none",
    ])
    func helperEndsNobodyOnCancelWithoutAnswer(hint: String) throws {
        let application = try FakeApplication(replying: Self.cancelling)

        let outcome = try runAsSSH(socketPath: application.socketPath, hint: hint)

        #expect(outcome.text == "status:1\n")
        #expect(outcome.errors.isEmpty)
        #expect(application.received != nil)
    }

    // MARK: - The helper that becomes the ssh of a jump

    private static let becomeJump = #""$SSH_ASKPASS" --role jump; echo "status:$?""#

    private static func launching(_ command: JumpCommand) -> [UInt8] {
        PacketFramer.frame(AskpassResponse.launch(command).encoded())
    }

    @Test("Asks for what to become to make a jump, and returns it")
    func asksForJump() throws {
        let command = JumpCommand(program: "/usr/bin/ssh", arguments: ["-W", "[h]:22"], environment: ["HOME": "/Users/x"])
        let application = try FakeApplication(replying: Self.launching(command))

        #expect(try AskpassClient.jumpCommand(socketPath: application.socketPath) == command)
        #expect(application.received == AskpassRequest.jumpArguments.encoded())
    }

    @Test("Returns nothing to become when the application gives nothing")
    func returnsNoJumpOnCancel() throws {
        let application = try FakeApplication(replying: Self.cancelling)

        #expect(try AskpassClient.jumpCommand(socketPath: application.socketPath) == nil)
    }

    @Test("Takes an answer for what to become, or what to become for an answer, as no response at all")
    func refusesCrossedResponses() throws {
        let answering = try FakeApplication(replying: [0, 0, 0, 5, 0x00, 0, 0, 0, 0])
        let launching = try FakeApplication(replying: Self.launching(JumpCommand(program: "/bin/sh", arguments: [], environment: [:])))

        #expect(throws: AskpassError.unexpectedResponse) {
            try AskpassClient.jumpCommand(socketPath: answering.socketPath)
        }
        #expect(throws: AskpassError.unexpectedResponse) {
            try AskpassClient.ask(prompt: [0x3F], hint: [], socketPath: launching.socketPath)
        }
    }

    @Test("The helper becomes the program it is given, with exactly the arguments and the environment it is given, and no shell")
    func helperBecomesProgram() throws {
        let command = JumpCommand(
            program: "/usr/bin/printf",
            arguments: ["[%s]\\n", "a b", "\"q\"", "$HOME", "x;y"],
            environment: ["B": "2", "A": "1"]
        )
        let application = try FakeApplication(replying: Self.launching(command))

        let outcome = try runAsSSH(Self.becomeJump, socketPath: application.socketPath)

        #expect(outcome.text == "[a b]\n[\"q\"]\n[$HOME]\n[x;y]\nstatus:0\n")
        #expect(outcome.errors.isEmpty)
        #expect(application.received == AskpassRequest.jumpArguments.encoded())
    }

    @Test("The helper becomes the program it is given with that environment alone")
    func helperGivesOnlyEnvironment() throws {
        let command = JumpCommand(program: "/usr/bin/env", arguments: [], environment: ["B": "2", "A": "1"])
        let application = try FakeApplication(replying: Self.launching(command))

        let outcome = try runAsSSH(Self.becomeJump, socketPath: application.socketPath)

        #expect(outcome.text == "A=1\nB=2\nstatus:0\n")
    }

    @Test("The helper fails, writing nothing and ending nobody, when it has nothing to become", arguments: [
        [0, 0, 0, 5, 0x01, 0, 0, 0, 0],
        [0, 0, 0, 5, 0x00, 0, 0, 0, 0],
        [0, 0, 0, 7, 0x02, 0, 0, 0, 1, 0x2F, 0],
        [],
    ] as [[UInt8]])
    func helperFailsWithoutJump(reply: [UInt8]) throws {
        let application = try FakeApplication(replying: reply)

        let outcome = try runAsSSH(Self.becomeJump, socketPath: application.socketPath)

        #expect(outcome.text == "status:1\n")
        #expect(outcome.errors.isEmpty)
    }

    @Test("The helper fails, ending nobody, when the application cannot be reached or what it is to become cannot be run")
    func helperFailsWhenJumpCannotRun() throws {
        let unreachable = try runAsSSH(Self.becomeJump, socketPath: Self.missingSocket())
        let application = try FakeApplication(replying: Self.launching(JumpCommand(program: "/no/such/ssh", arguments: [], environment: [:])))
        let unrunnable = try runAsSSH(Self.becomeJump, socketPath: application.socketPath)

        #expect(unreachable.text == "status:1\n")
        #expect(unrunnable.text == "status:1\n")
        #expect(unrunnable.errors.isEmpty)
    }
}
