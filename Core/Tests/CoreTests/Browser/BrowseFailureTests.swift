// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Browse failure")
struct BrowseFailureTests {
    private struct Odd: Error, CustomStringConvertible {
        var description: String { "odd\u{1B}[31m" }
    }

    private struct Wordy: Error, CustomStringConvertible {
        var description: String { String(repeating: "w", count: 250_000) }
    }

    private static let message: [UInt8] = Array("No such file".utf8)

    @Test("Explains the refusals of the server", arguments: [
        (SFTPError.status(code: .noSuchFile, message: message), BrowseFailure.notFound),
        (SFTPError.status(code: .permissionDenied, message: message), .accessDenied),
        (SFTPError.status(code: .noConnection, message: message), .refused(message: "No such file")),
        (SFTPError.status(code: .connectionLost, message: message), .refused(message: "No such file")),
        (SFTPError.status(code: .failure, message: [0x61, 0x1B, 0x62]), .refused(message: "a\u{241B}b")),
        (SFTPError.status(code: StatusCode(rawValue: 99), message: []), .refused(message: "")),
        (SFTPError.invalidFileName([0x2E, 0x2E]), .invalidName),
        (SFTPError.invalidPath([0x61]), .invalidPath),
    ])
    func explainsServerRefusals(error: SFTPError, failure: BrowseFailure) {
        #expect(BrowseFailure(error) == failure)
    }

    @Test("Keeps of a long message of the server only what fits in sight, on one line")
    func clipsServerMessage() {
        let long = [UInt8](repeating: 0x61, count: 250_000)
        let lines = Array((0..<30).map { "line \($0)" }.joined(separator: "\n").utf8)

        #expect(BrowseFailure(SFTPError.status(code: .failure, message: long))
            == .refused(message: String(repeating: "a", count: 200) + "…"))
        #expect(BrowseFailure(SFTPError.status(code: .failure, message: lines))
            == .refused(message: ((0..<18).map { "line \($0)" } + ["line 29"]).joined(separator: " ")))
    }

    @Test("Takes whatever breaks the conversation, or a worker shut down with it, as a lost connection", arguments: [
        SFTPError.connectionClosed as any Error,
        SFTPError.unexpectedResponse,
        SFTPError.unknownID(2),
        SFTPError.unsupportedVersion(4),
        TransportError.closed,
        TransportError.endedMidPacket,
        TransportError.systemCallFailed(errno: EIO),
        DecodeError.truncated,
        DecodeError.unknownMessageType(200),
        WorkerError.shutDown,
    ])
    func explainsBrokenConversation(error: any Error) {
        #expect(BrowseFailure(error) == .connectionLost)
    }

    @Test("Explains the errors of this Mac", arguments: [
        (POSIXErrorCode.ENOENT, BrowseFailure.notFound),
        (.EACCES, .accessDenied),
        (.EPERM, .privacyDenied),
        (.ENOTDIR, .notADirectory),
        (.EIO, .other(String(cString: strerror(EIO)))),
        (.ELOOP, .other(String(cString: strerror(ELOOP)))),
    ])
    func explainsLocalErrors(code: POSIXErrorCode, failure: BrowseFailure) {
        #expect(BrowseFailure(POSIXError(code)) == failure)
    }

    @Test("Passes on a failure that is one already")
    func passesOnFailure() {
        #expect(BrowseFailure(BrowseFailure.invalidPath) == .invalidPath)
        #expect(BrowseFailure(BrowseFailure.refused(message: "x")) == .refused(message: "x"))
    }

    @Test("Explains any other error with text that is safe to show")
    func explainsOtherErrors() {
        #expect(BrowseFailure(Odd()) == .other("odd\u{241B}[31m"))
        #expect(BrowseFailure(Wordy()) == .other(String(repeating: "w", count: 200) + "…"))
    }
}
