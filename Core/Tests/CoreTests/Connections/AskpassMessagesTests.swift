// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Askpass messages")
struct AskpassMessagesTests {
    private static let question: [UInt8] = [0x02, 0x00, 0, 0, 0, 0, 0, 0, 0, 2, 0x68, 0x69]
    private static let hostKey: [UInt8] = [0x02, 0x01, 0, 0, 0, 1, 0x68, 0, 0, 0, 2, 0x74, 0x79, 0, 0, 0, 3, 0x53, 0x48, 0x41]
    private static let jump: [UInt8] = [0x02, 0x02]
    private static let answer: [UInt8] = [0x00, 0, 0, 0, 3, 0x79, 0x65, 0x73]
    private static let cancellation: [UInt8] = [0x01, 0, 0, 0, 0]

    @Test("Encodes a question as version 2, role 0, hint and prompt")
    func encodesQuestion() {
        #expect(AskpassRequest.prompt(hint: [], prompt: Array("hi".utf8)).encoded() == Self.question)
        #expect(
            AskpassRequest.prompt(hint: Array("confirm".utf8), prompt: [0x3F]).encoded()
                == [0x02, 0x00, 0, 0, 0, 7, 0x63, 0x6F, 0x6E, 0x66, 0x69, 0x72, 0x6D, 0, 0, 0, 1, 0x3F]
        )
    }

    @Test("Encodes a host key as version 2, role 1, host, type and fingerprint")
    func encodesHostKey() {
        #expect(AskpassRequest.hostKey(host: [0x68], type: Array("ty".utf8), fingerprint: Array("SHA".utf8)).encoded() == Self.hostKey)
    }

    @Test("Encodes the request for the arguments of a jump as version 2 and role 2")
    func encodesJumpArguments() {
        #expect(AskpassRequest.jumpArguments.encoded() == Self.jump)
    }

    @Test("Encodes an answer as status 0 and its bytes")
    func encodesAnswer() {
        #expect(AskpassResponse.answer(Array("yes".utf8)).encoded() == Self.answer)
        #expect(AskpassResponse.answer([]).encoded() == [0x00, 0, 0, 0, 0])
    }

    @Test("Encodes a cancellation as status 1 and an empty string")
    func encodesCancellation() {
        #expect(AskpassResponse.cancel.encoded() == Self.cancellation)
    }

    @Test("Decodes what it encodes, whatever the bytes, in each of the three roles", arguments: [
        AskpassRequest.prompt(hint: [0x00, 0xFF], prompt: [0xC3, 0x28, 0x0A, 0x00, 0xFF]),
        .prompt(hint: [], prompt: []),
        .hostKey(host: [0x5B, 0xFF, 0x00], type: [0xC3, 0x28], fingerprint: [0x0A]),
        .hostKey(host: [], type: [], fingerprint: []),
        .jumpArguments,
    ])
    func roundTrips(request: AskpassRequest) throws {
        #expect(try AskpassRequest(decoding: request.encoded()) == request)
    }

    @Test("Decodes the bytes of each role")
    func decodesBytes() throws {
        let answer = AskpassResponse.answer([0xFF, 0x00, 0x0A, 0xC3])

        #expect(try AskpassRequest(decoding: Self.question) == .prompt(hint: [], prompt: Array("hi".utf8)))
        #expect(try AskpassRequest(decoding: Self.hostKey) == .hostKey(host: [0x68], type: Array("ty".utf8), fingerprint: Array("SHA".utf8)))
        #expect(try AskpassRequest(decoding: Self.jump) == .jumpArguments)
        #expect(try AskpassResponse(decoding: answer.encoded()) == answer)
        #expect(try AskpassResponse(decoding: AskpassResponse.cancel.encoded()) == .cancel)
        #expect(try AskpassResponse(decoding: Self.answer) == .answer(Array("yes".utf8)))
    }

    @Test("Reads a cancellation whatever its string says")
    func cancellationIgnoresString() throws {
        #expect(try AskpassResponse(decoding: [0x01, 0, 0, 0, 2, 0x6E, 0x6F]) == .cancel)
    }

    @Test("Refuses a request of another version, the first one included", arguments: [0x00, 0x01, 0x03, 0xFF] as [UInt8])
    func refusesOtherVersion(version: UInt8) {
        for request in [Self.question, Self.hostKey, Self.jump] {
            #expect(throws: AskpassError.unsupportedVersion(version)) {
                try AskpassRequest(decoding: [version] + request.dropFirst())
            }
        }
    }

    @Test("Refuses a request of a role it does not know", arguments: [0x03, 0x7F, 0xFF] as [UInt8])
    func refusesUnknownRole(role: UInt8) {
        #expect(throws: AskpassError.unknownRole(role)) {
            try AskpassRequest(decoding: [0x02, role])
        }
        #expect(throws: AskpassError.unknownRole(role)) {
            try AskpassRequest(decoding: [0x02, role] + Self.question.dropFirst(2))
        }
    }

    private static let launch: [UInt8] = [
        0x02, 0, 0, 0, 2, 0x2F, 0x70,
        0, 0, 0, 2, 0, 0, 0, 1, 0x61, 0, 0, 0, 0,
        0, 0, 0, 1, 0, 0, 0, 3, 0x4B, 0x3D, 0x76,
    ]

    @Test("Encodes what the helper of a jump becomes as status 2, the program, and the counted arguments and environment")
    func encodesLaunch() throws {
        let command = JumpCommand(program: [0x2F, 0x70], arguments: [[0x61], []], environment: [Array("K=v".utf8)])

        #expect(AskpassResponse.launch(command).encoded() == Self.launch)
        #expect(try AskpassResponse(decoding: Self.launch) == .launch(command))
    }

    @Test("Makes what the helper of a jump becomes from text, with the environment sorted by name")
    func makesLaunchFromText() {
        let command = JumpCommand(program: "/usr/bin/ssh", arguments: ["-F", "none"], environment: ["PATH": "/bin", "HOME": "/Users/é"])

        #expect(command == JumpCommand(
            program: Array("/usr/bin/ssh".utf8),
            arguments: [Array("-F".utf8), Array("none".utf8)],
            environment: [Array("HOME=/Users/é".utf8), Array("PATH=/bin".utf8)]
        ))
    }

    @Test("Tells whether what the helper of a jump becomes fits in one message: 64 KiB, and not a byte more")
    func tellsWhetherLaunchFits() {
        let room = AskpassChannel.maxMessageLength - (1 + 4 + 2 + 4 + 4 + 4)
        let fits = JumpCommand(program: [0x2F, 0x70], arguments: [Array(repeating: 0x61, count: room)], environment: [])
        let over = JumpCommand(program: [0x2F, 0x70], arguments: [Array(repeating: 0x61, count: room + 1)], environment: [])

        #expect(AskpassResponse.launch(fits).encoded().count == AskpassChannel.maxMessageLength)
        #expect(fits.fitsInOneMessage)
        #expect(!over.fitsInOneMessage)
    }

    @Test("Decodes what it encodes for the helper of a jump, whatever the bytes but a zero")
    func roundTripsLaunch() throws {
        let command = JumpCommand(program: [0x2F, 0xFF, 0xC3, 0x28], arguments: [[0x0A, 0xFF], [], [0x20]], environment: [])

        #expect(try AskpassResponse(decoding: AskpassResponse.launch(command).encoded()) == .launch(command))
    }

    @Test("Refuses what the helper of a jump would become cut short at any point", arguments: 0..<launch.count)
    func refusesTruncatedLaunch(length: Int) {
        #expect(throws: DecodeError.truncated) {
            try AskpassResponse(decoding: Array(Self.launch.prefix(length)))
        }
    }

    @Test("Refuses a count of arguments the message cannot hold, without making room for them")
    func refusesOvercountedLaunch() {
        #expect(throws: DecodeError.truncated) {
            try AskpassResponse(decoding: [0x02, 0, 0, 0, 1, 0x2F, 0xFF, 0xFF, 0xFF, 0xFF])
        }
        #expect(throws: DecodeError.truncated) {
            try AskpassResponse(decoding: [0x02, 0, 0, 0, 1, 0x2F, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF])
        }
    }

    @Test("Refuses a program that is not a full path, or a zero byte anywhere, which would cut what the helper becomes", arguments: [
        JumpCommand(program: [], arguments: [], environment: []),
        JumpCommand(program: Array("ssh".utf8), arguments: [], environment: []),
        JumpCommand(program: [0x2F, 0x00, 0x70], arguments: [], environment: []),
        JumpCommand(program: [0x2F], arguments: [[0x61, 0x00]], environment: []),
        JumpCommand(program: [0x2F], arguments: [], environment: [[0x4B, 0x3D, 0x00]]),
    ])
    func refusesInvalidLaunch(command: JumpCommand) {
        #expect(throws: AskpassError.invalidCommand) {
            try AskpassResponse(decoding: AskpassResponse.launch(command).encoded())
        }
    }

    @Test("Refuses bytes after what the helper of a jump becomes")
    func refusesTrailingLaunchBytes() {
        #expect(throws: AskpassError.trailingBytes) {
            try AskpassResponse(decoding: Self.launch + [0x00])
        }
    }

    @Test("Refuses a response with a status it does not know", arguments: [0x03, 0xFF] as [UInt8])
    func refusesUnknownStatus(status: UInt8) {
        #expect(throws: AskpassError.unknownStatus(status)) {
            try AskpassResponse(decoding: [status, 0, 0, 0, 0])
        }
    }

    @Test("Refuses a question cut short at any point", arguments: 0..<question.count)
    func refusesTruncatedQuestion(length: Int) {
        #expect(throws: DecodeError.truncated) {
            try AskpassRequest(decoding: Array(Self.question.prefix(length)))
        }
    }

    @Test("Refuses a host key cut short at any point", arguments: 0..<hostKey.count)
    func refusesTruncatedHostKey(length: Int) {
        #expect(throws: DecodeError.truncated) {
            try AskpassRequest(decoding: Array(Self.hostKey.prefix(length)))
        }
    }

    @Test("Refuses a request for the arguments of a jump cut short", arguments: 0..<jump.count)
    func refusesTruncatedJump(length: Int) {
        #expect(throws: DecodeError.truncated) {
            try AskpassRequest(decoding: Array(Self.jump.prefix(length)))
        }
    }

    @Test("Refuses a response cut short at any point", arguments: [
        (answer, 0), (answer, 1), (answer, 4), (answer, 5), (answer, 7),
        (cancellation, 1), (cancellation, 4),
    ])
    func refusesTruncatedResponse(response: [UInt8], length: Int) {
        #expect(throws: DecodeError.truncated) {
            try AskpassResponse(decoding: Array(response.prefix(length)))
        }
    }

    @Test("Refuses a string that claims more bytes than there are")
    func refusesOverlongString() {
        #expect(throws: DecodeError.truncated) {
            try AskpassRequest(decoding: [0x02, 0x00, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0x68])
        }
        #expect(throws: DecodeError.truncated) {
            try AskpassRequest(decoding: [0x02, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0x68])
        }
        #expect(throws: DecodeError.truncated) {
            try AskpassResponse(decoding: [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0x68])
        }
    }

    @Test("Refuses bytes after the last field", arguments: [question, hostKey, jump])
    func refusesTrailingBytes(request: [UInt8]) {
        #expect(throws: AskpassError.trailingBytes) {
            try AskpassRequest(decoding: request + [0x00])
        }
    }

    @Test("Refuses bytes after the last field of a response")
    func refusesTrailingResponseBytes() {
        #expect(throws: AskpassError.trailingBytes) {
            try AskpassResponse(decoding: Self.answer + [0x00])
        }
        #expect(throws: AskpassError.trailingBytes) {
            try AskpassResponse(decoding: Self.cancellation + [0x00])
        }
    }
}
