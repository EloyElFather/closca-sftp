// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core
@testable import sftp_probe

@Suite("How sftp-probe explains a failure")
struct FailureTextTests {
    @Test("Explains each reason there is no connection", arguments: [
        (ConnectionError.Reason.helperMissing, "sftp-askpass was not found next to sftp-probe"),
        (.hostKeyRejected, "the server was not trusted; no password or key was offered to it"),
        (.cancelled, "cancelled"),
        (.hostKeyNotAccepted, "ssh did not accept the fingerprint that was shown; the connection was closed"),
        (.unsendableAnswer, "the answer cannot be given to ssh: it is longer than 1023 bytes or has a line break"),
        (.helperNotTrusted, "the helper of this build is not the one expected; if it was just built again, connect again"),
        (.hostKeyChanged, "the key of this server is not the one saved for it; the connection was refused"),
        (.permissionDenied, "the server refused the login"),
        (.noSFTPSubsystem, "the server does not offer SFTP"),
        (.unreachable, "could not reach the server"),
        (.notSFTP, "the server answered something that is not SFTP; a login script that prints text does this"),
        (.connectionReset, "the server closed the connection; it may be refusing this address for a while after failed attempts"),
        (.configurationRejected(.invalidValue(option: "user")),
         "the ssh configuration sets a value of user that is not accepted; the connection was not tried"),
        (.configurationRejected(.proxyCommand),
         "the ssh configuration sets a ProxyCommand, which is not run; the connection was not tried"),
        (.configurationRejected(.severalJumps), "the connection needs more than one jump server, and only one is supported; the connection was not tried"),
        (.configurationRejected(.outputTooLarge), "ssh -G wrote more than is read; the connection was not tried"),
        (.configurationRejected(.outputMalformed), "ssh -G wrote something that is not its output; the connection was not tried"),
        (.configurationRejected(.sshFailed(lines: [Array("line 1: Bad configuration option: pwn".utf8)])),
         "the ssh configuration could not be read: line 1: Bad configuration option: pwn"),
        (.configurationRejected(.sshFailed(lines: [])), "the ssh configuration could not be read"),
        (.configurationRejected(.sshFailed(lines: [Array("bad \u{1B}[2J".utf8), []])),
         "the ssh configuration could not be read: bad \u{241B}[2J"),
        (.configurationRejected(.cancelled), "cancelled"),
    ])
    func explainsReason(reason: ConnectionError.Reason, text: String) {
        #expect(describe(ConnectionError(reason: reason, exit: .exited(255), lines: [[0x78]])) == text)
    }

    @Test("Tells how ssh ended when that is all it knows", arguments: [
        (ProcessExit.exited(3), "ssh failed (exit status 3)"),
        (.exited(255), "ssh failed (exit status 255)"),
        (.signaled(9), "ssh failed (signal 9)"),
        (nil, "ssh failed and did not end in time"),
    ] as [(ProcessExit?, String)])
    func tellsHowSSHEnded(exit: ProcessExit?, text: String) {
        #expect(describe(ConnectionError(reason: .sshFailed, exit: exit, lines: [])) == text)
    }

    @Test("Names what is wrong with a target")
    func namesInvalidTarget() {
        #expect(describe(ConnectionTargetError.invalidHost) == "invalid target: invalidHost")
        #expect(describe(ConnectionTargetError.invalidPort) == "invalid target: invalidPort")
    }

    @Test("Explains a request the server refused, with its message made safe to print")
    func explainsRefusedRequest() {
        let error = SFTPError.status(code: .noSuchFile, message: Array("No such\u{1B} file".utf8))

        #expect(describe(error) == "the server refused the request (status 2): No such\u{241B} file")
    }

    @Test("Shows of a long message of the server only what fits in sight")
    func clipsRefusedRequest() {
        let error = SFTPError.status(code: .failure, message: [UInt8](repeating: 0x61, count: 250_000))

        #expect(describe(error) == "the server refused the request (status 4): " + String(repeating: "a", count: 200) + "…")
    }

    @Test("Shows an unsafe file name with its controls made visible")
    func explainsUnsafeName() {
        #expect(describe(SFTPError.invalidFileName(Array("a/\u{1B}b".utf8))) == "the server listed an unsafe file name: a/\u{241B}b")
    }

    @Test("Shows a resolved path that is not absolute with its controls made visible")
    func explainsInvalidPath() {
        #expect(describe(SFTPError.invalidPath(Array("a\u{1B}b".utf8) + [0x00])) == "the server resolved the path to something that is not an absolute path: a\u{241B}b\u{2400}")
    }

    @Test("Shows any other error as it is")
    func showsOtherErrors() {
        #expect(describe(SFTPError.unsupportedVersion(4)) == "unsupportedVersion(4)")
    }
}
