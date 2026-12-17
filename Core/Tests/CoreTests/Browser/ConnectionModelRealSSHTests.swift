// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Connection model with the real ssh", .enabled(if: TemporarySSHD.isAvailable), .timeLimit(.minutes(1)))
@MainActor
struct ConnectionModelRealSSHTests {
    // Holds what a thread of its own made, to hand it back: only one thread uses it at a time.
    private final class Handed<Value>: @unchecked Sendable {
        let value: Value

        init(_ value: Value) {
            self.value = value
        }
    }

    // Runs what blocks on a thread of its own: the main thread, shared by the tests, stays free.
    private static func offMain<Value>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        let handed: Handed<Value> = try await withCheckedThrowingContinuation { continuation in
            Thread {
                continuation.resume(with: Result { Handed(try body()) })
            }.start()
        }
        return handed.value
    }

    private static func server(
        login: TemporarySSHD.Login = .key,
        trusted: Bool = true
    ) async throws -> Handed<TemporarySSHD> {
        try await offMain { Handed(try TemporarySSHD(login: login, trusted: trusted)) }
    }

    private static func stop(_ server: Handed<TemporarySSHD>) {
        server.value.checkLaunches()
        Thread { server.value.stop(checkingLaunches: false) }.start()
    }

    private static func parts(_ server: TemporarySSHD) throws -> (model: ConnectionModel, pane: PaneModel, worker: Worker) {
        let worker = Worker(name: "real-ssh-test")
        let pane = PaneModel(worker: worker)
        let model = ConnectionModel(
            askpassURL: try builtProduct("sftp-askpass"),
            sshURL: server.sshProgram,
            knownHosts: server.knownHostsFiles,
            pane: pane
        )
        return (model, pane, worker)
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
        guard case .failed(_, let failure) = model.state else {
            return nil
        }
        return failure
    }

    @Test("Trusts a new server once its real fingerprint is accepted, and lists the home directory on it")
    func trustsNewServer() async throws {
        let handed = try await Self.server(trusted: false)
        defer { Self.stop(handed) }
        let server = handed.value
        let (model, pane, worker) = try Self.parts(server)
        defer { worker.shutDown() }

        let connecting = Task { await model.connect(typed: "127.0.0.1:\(server.port)") }
        #expect(await Self.isAsked(model))
        guard case .newHostKey(let host, let keyType, let fingerprint, _) = Self.question(of: model)?.kind else {
            Issue.record("not a question about a new server: \(model.state)")
            await model.disconnect()
            return
        }
        #expect(host == "[127.0.0.1]:\(server.port)")
        #expect(keyType == "ED25519")
        #expect(fingerprint == (try await Self.offMain { try handed.value.fingerprint }))
        model.answer(.accept)
        await connecting.value

        #expect(model.state == .connected(target: "127.0.0.1:\(server.port)"))
        #expect(pane.pathText.hasPrefix("/"))
        #expect(pane.failure == nil)
        #expect(server.knownHosts.count == 1)
        let ssh = try #require(server.sshIdentifier)
        await model.disconnect()
        #expect(!FakeSSH.isRunning(ssh))
    }

    @Test("Asks for the password again after a wrong one, and fails as denied after the third, with no password in the log")
    func asksAgainForPassword() async throws {
        let handed = try await Self.server(login: .password)
        defer { Self.stop(handed) }
        let server = handed.value
        let (model, _, worker) = try Self.parts(server)
        defer { worker.shutDown() }

        let connecting = Task { await model.connect(typed: "127.0.0.1:\(server.port)") }
        var attempts: [Int] = []
        for _ in 1...3 {
            #expect(await Self.isAsked(model) { $0.attempt > (attempts.last ?? 0) })
            let question = try #require(Self.question(of: model))
            #expect(question.kind == .password(account: "\(NSUserName())@127.0.0.1", keySetAside: false))
            attempts.append(question.attempt)
            model.answer(.text("not-the-right-one"))
        }
        await connecting.value

        #expect(attempts == [1, 2, 3])
        #expect(Self.failure(of: model)?.reason == .permissionDenied)
        #expect(!model.log.lines.contains { $0.text.contains("not-the-right-one") })
    }

    @Test("Refuses a server whose key changed, without asking anything")
    func refusesChangedKey() async throws {
        let handed = try await Self.server()
        defer { Self.stop(handed) }
        try await Self.offMain { try handed.value.replaceHostKey() }
        let server = handed.value
        let (model, _, worker) = try Self.parts(server)
        defer { worker.shutDown() }

        let connecting = Task { await model.connect(typed: "127.0.0.1:\(server.port)") }
        #expect(await Self.eventually {
            switch model.state {
            case .disconnected, .resolving, .connecting:
                false
            default:
                true
            }
        })

        #expect(Self.failure(of: model)?.reason == .hostKeyChanged)
        #expect(Self.failure(of: model)?.details.contains { $0.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") } == true)
        let fingerprint = try await Self.offMain { try handed.value.fingerprint }
        let presented = "The server presented the key ssh-ed25519 \(fingerprint), which is not one saved for it"
        #expect(model.log.lines.suffix(2).map(\.text) == [presented, "Connection failed: hostKeyChanged; ssh exited with status 255"])
        await model.disconnect()
        await connecting.value
    }
}
