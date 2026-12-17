// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser
@testable import Core

@Suite("Connection failure")
struct ConnectionFailureTests {
    @Test("Takes the reason, how ssh ended and its last lines, safe to show, from a connection error")
    func takesConnectionError() {
        let error = ConnectionError(
            reason: .permissionDenied,
            exit: .exited(255),
            lines: [Array("Permission denied\u{1B}[2J".utf8), []]
        )

        let failure = ConnectionFailure(error)

        #expect(failure.reason == .permissionDenied)
        #expect(failure.exit == .exited(255))
        #expect(failure.details == ["Permission denied\u{241B}[2J", ""])
    }

    @Test("Takes the key the server presented when it is not the one this Mac has, and none otherwise")
    func takesPresentedKey() throws {
        let key = try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array(HostKeyFixtures.first.fingerprint.utf8))
        let changed = ConnectionError.explaining(
            SFTPError.connectionClosed, end: nil, exit: .exited(255), lines: [], changedKey: (.jump, key)
        )

        let failure = ConnectionFailure(changed)

        #expect(failure.reason == .hostKeyChanged)
        #expect(failure.origin == .jump)
        #expect(failure.presentedKey == key)
        #expect(ConnectionFailure(ConnectionError(reason: .permissionDenied, exit: .exited(255), lines: [])).presentedKey == nil)
        #expect(ConnectionFailure(SFTPError.unsupportedVersion(4)).presentedKey == nil)
        #expect(ConnectionFailure(lostWith: nil, lines: []).presentedKey == nil)
    }

    @Test("Shows what ssh -G wrote when the configuration could not be read, safe to show")
    func takesLinesOfConfiguration() {
        let error = ConnectionError(
            reason: .configurationRejected(.sshFailed(lines: [Array("line 2: Bad option\u{1B}[2J".utf8), Array("terminating".utf8)])),
            exit: nil,
            lines: []
        )

        let failure = ConnectionFailure(error)

        #expect(failure.details == ["line 2: Bad option\u{241B}[2J", "terminating"])
        #expect(failure.exit == nil)
    }

    @Test("Says what any other error was, with no reason")
    func takesOtherError() {
        let failure = ConnectionFailure(SFTPError.unsupportedVersion(4))

        #expect(failure.reason == nil)
        #expect(failure.exit == nil)
        #expect(failure.details.count == 1)
        #expect(failure.details[0].contains("unsupportedVersion(4)"))
    }

    @Test("Keeps of any other error only what fits in sight")
    func clipsOtherError() {
        let failure = ConnectionFailure(SFTPError.status(code: .failure, message: [UInt8](repeating: 0x61, count: 250_000)))

        #expect(failure.details.count == 1)
        #expect(failure.details[0].unicodeScalars.count == 201)
    }

    @Test("Tells how ssh ended and what it said last when an established connection is lost")
    func takesLostConnection() {
        let failure = ConnectionFailure(lostWith: .signaled(9), lines: ["Connection to h closed."])

        #expect(failure.reason == nil)
        #expect(failure.exit == .signaled(9))
        #expect(failure.details == ["Connection to h closed."])
    }
}
