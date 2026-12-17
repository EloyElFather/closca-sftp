// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

private func bytes(_ text: String) -> [UInt8] {
    Array(text.utf8)
}

/// One of the requests that change something on the server, whose only answer is a STATUS.
enum StatusOperation: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case setPermissions, remove, makeDirectory, removeDirectory, rename

    var testDescription: String {
        rawValue
    }

    func run(on session: SFTPSession) throws {
        switch self {
        case .setPermissions:
            try session.setPermissions(0o644, of: bytes("/a"))
        case .remove:
            try session.remove(bytes("/a"))
        case .makeDirectory:
            try session.makeDirectory(bytes("/a"))
        case .removeDirectory:
            try session.removeDirectory(bytes("/a"))
        case .rename:
            try session.rename(bytes("/a"), to: bytes("/b"))
        }
    }

    func request(id: UInt32) -> Request {
        switch self {
        case .setPermissions:
            .setStat(id: id, path: bytes("/a"), attributes: FileAttributes(permissions: 0o644))
        case .remove:
            .remove(id: id, path: bytes("/a"))
        case .makeDirectory:
            .makeDirectory(id: id, path: bytes("/a"), attributes: FileAttributes())
        case .removeDirectory:
            .removeDirectory(id: id, path: bytes("/a"))
        case .rename:
            .rename(id: id, from: bytes("/a"), to: bytes("/b"))
        }
    }
}

@Suite("SFTP session: operations that change files")
struct SFTPSessionOperationsTests {
    @Test("Sends a request answered with a STATUS, and returns when it succeeds", arguments: StatusOperation.allCases)
    func sendsStatusOperation(operation: StatusOperation) throws {
        let transport = ScriptedTransport(replies: [versionReply, statusReply(id: 1, code: 0)])
        let session = try SFTPSession(transport: transport)

        try operation.run(on: session)

        #expect(transport.sent.last == operation.request(id: 1).encoded())
        #expect(!transport.isClosed)
    }

    @Test("Reports the status when an operation is refused, and stays open", arguments: StatusOperation.allCases)
    func reportsRefusedOperation(operation: StatusOperation) throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            statusReply(id: 1, code: 4, message: "x"),
            statusReply(id: 2, code: 0),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .failure, message: bytes("x"))) {
            try operation.run(on: session)
        }
        #expect(!transport.isClosed)
        try operation.run(on: session)
    }

    @Test("Closes the connection when an operation is answered with another kind of reply", arguments: StatusOperation.allCases, [
        attributesReply(id: 1, permissions: 0o100644),
        handleReply(id: 1),
        nameReply(id: 1, names: [Array("/a".utf8)]),
    ])
    func closesOnWrongReplyToOperation(operation: StatusOperation, reply: [UInt8]) throws {
        let transport = ScriptedTransport(replies: [versionReply, reply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try operation.run(on: session)
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when a STATUS answers another request", arguments: StatusOperation.allCases)
    func closesOnMismatchedOperation(operation: StatusOperation) throws {
        let transport = ScriptedTransport(replies: [versionReply, statusReply(id: 9, code: 0)])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unknownID(9)) {
            try operation.run(on: session)
        }
        #expect(transport.isClosed)
    }

    @Test("Reports a server that closes before answering an operation", arguments: StatusOperation.allCases)
    func reportsClosedOperation(operation: StatusOperation) throws {
        let transport = ScriptedTransport(replies: [versionReply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.connectionClosed) {
            try operation.run(on: session)
        }
        #expect(transport.isClosed)
    }

    @Test("Makes a file by opening it to write, only if nothing has the path, and closing its handle")
    func makesFile() throws {
        let transport = ScriptedTransport(replies: [versionReply, handleReply(id: 1), statusReply(id: 2, code: 0)])
        let session = try SFTPSession(transport: transport)

        try session.makeFile(bytes("/a"))

        #expect(Array(transport.sent.suffix(2)) == [
            Request.open(id: 1, path: bytes("/a"), flags: [.write, .create, .exclusive], attributes: FileAttributes()).encoded(),
            Request.close(id: 2, handle: [0xAB, 0xCD]).encoded(),
        ])
        #expect(!transport.isClosed)
    }

    @Test("Reports the status when a file cannot be made, sends nothing more, and stays open")
    func reportsRefusedFile() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            statusReply(id: 1, code: 4, message: "x"),
            handleReply(id: 2),
            statusReply(id: 3, code: 0),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .failure, message: bytes("x"))) {
            try session.makeFile(bytes("/a"))
        }
        #expect(transport.sent.count == 2)
        #expect(!transport.isClosed)
        try session.makeFile(bytes("/a"))
    }

    @Test("Takes a file whose CLOSE is refused as made: it is there, and nothing was written to it")
    func takesRefusedCloseAsMade() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            statusReply(id: 2, code: 4, message: "x"),
            statusReply(id: 3, code: 0),
        ])
        let session = try SFTPSession(transport: transport)

        try session.makeFile(bytes("/a"))

        #expect(!transport.isClosed)
        try session.remove(bytes("/a"))
    }

    @Test("Closes the connection when OPEN is answered with another kind of reply", arguments: [
        statusReply(id: 1, code: 0),
        attributesReply(id: 1, permissions: 0o100644),
        nameReply(id: 1, names: [Array("/a".utf8)]),
    ])
    func closesOnWrongReplyToOpen(reply: [UInt8]) throws {
        let transport = ScriptedTransport(replies: [versionReply, reply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.makeFile(bytes("/a"))
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when the CLOSE of a new file breaks the protocol")
    func closesOnBrokenCloseOfFile() throws {
        let transport = ScriptedTransport(replies: [versionReply, handleReply(id: 1), handleReply(id: 2)])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.makeFile(bytes("/a"))
        }
        #expect(transport.isClosed)
    }

    @Test("Sends only the permission bits with SETSTAT, never the type bits")
    func sendsOnlyPermissionBits() throws {
        let transport = ScriptedTransport(replies: [versionReply, statusReply(id: 1, code: 0)])
        let session = try SFTPSession(transport: transport)

        try session.setPermissions(0o104755, of: bytes("/a"))

        #expect(transport.sent.last == Request.setStat(
            id: 1, path: bytes("/a"), attributes: FileAttributes(permissions: 0o4755)
        ).encoded())
    }

    @Test("Asks for the attributes of a link itself with LSTAT")
    func asksForLinkAttributes() throws {
        let transport = ScriptedTransport(replies: [versionReply, attributesReply(id: 1, permissions: 0o120777)])
        let session = try SFTPSession(transport: transport)

        let attributes = try session.linkAttributes(of: bytes("/a"))

        #expect(attributes == FileAttributes(permissions: 0o120777))
        #expect(transport.sent.last == Request.linkStat(id: 1, path: bytes("/a")).encoded())
    }

    @Test("Reports the status when LSTAT is refused, and stays open")
    func reportsRefusedLinkStat() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            statusReply(id: 1, code: 2, message: "No such file"),
            attributesReply(id: 2, permissions: 0o100644),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .noSuchFile, message: bytes("No such file"))) {
            try session.linkAttributes(of: bytes("/missing"))
        }
        #expect(!transport.isClosed)
        #expect(try session.linkAttributes(of: bytes("/a")) == FileAttributes(permissions: 0o100644))
    }

    @Test("Closes the connection when LSTAT is answered with the wrong kind of reply", arguments: [
        statusReply(id: 1, code: 0),
        nameReply(id: 1, names: [Array("/a".utf8)]),
        handleReply(id: 1),
    ])
    func closesOnWrongReplyToLinkStat(reply: [UInt8]) throws {
        let transport = ScriptedTransport(replies: [versionReply, reply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.linkAttributes(of: bytes("/a"))
        }
        #expect(transport.isClosed)
    }

    @Test("Reads where a link points with READLINK")
    func readsLink() throws {
        let transport = ScriptedTransport(replies: [versionReply, nameReply(id: 1, names: [bytes("target")])])
        let session = try SFTPSession(transport: transport)

        #expect(try session.readLink(bytes("/a")) == bytes("target"))
        #expect(transport.sent.last == Request.readLink(id: 1, path: bytes("/a")).encoded())
    }

    @Test("Returns the destination of a link as it is, even with a NUL or a line break")
    func returnsLinkDestinationAsItIs() throws {
        let destination: [UInt8] = [0x61, 0x00, 0x0A, 0x1B, 0x62]
        let transport = ScriptedTransport(replies: [versionReply, nameReply(id: 1, names: [destination])])
        let session = try SFTPSession(transport: transport)

        #expect(try session.readLink(bytes("/a")) == destination)
    }

    @Test("Closes the connection when READLINK is not answered with exactly one name", arguments: [
        nameReply(id: 1, names: []),
        nameReply(id: 1, names: [Array("a".utf8), Array("b".utf8)]),
    ])
    func closesOnWrongNameCountToReadLink(reply: [UInt8]) throws {
        let transport = ScriptedTransport(replies: [versionReply, reply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.readLink(bytes("/a"))
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when READLINK is answered with the wrong kind of reply", arguments: [
        statusReply(id: 1, code: 0),
        attributesReply(id: 1, permissions: 0o120777),
        handleReply(id: 1),
    ])
    func closesOnWrongReplyToReadLink(reply: [UInt8]) throws {
        let transport = ScriptedTransport(replies: [versionReply, reply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.readLink(bytes("/a"))
        }
        #expect(transport.isClosed)
    }

    @Test("Reports the status when READLINK is refused, and stays open")
    func reportsRefusedReadLink() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            statusReply(id: 1, code: 5, message: "Bad message"),
            nameReply(id: 2, names: [bytes("target")]),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .badMessage, message: bytes("Bad message"))) {
            try session.readLink(bytes("/file"))
        }
        #expect(!transport.isClosed)
        #expect(try session.readLink(bytes("/a")) == bytes("target"))
    }

    @Test("Takes a link destination of 16 KiB and refuses a longer one, keeping only its beginning")
    func boundsLinkDestination() throws {
        let longest = [UInt8](repeating: 0x61, count: 16 * 1_024)
        let huge = [UInt8](repeating: 0x61, count: 250_000)
        let transport = ScriptedTransport(replies: [
            versionReply,
            nameReply(id: 1, names: [longest]),
            nameReply(id: 2, names: [longest + [0x61]]),
            nameReply(id: 3, names: [huge]),
            nameReply(id: 4, names: [bytes("target")]),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(try session.readLink(bytes("/a")) == longest)
        #expect(throws: SFTPError.invalidPath(longest)) {
            try session.readLink(bytes("/a"))
        }
        #expect(throws: SFTPError.invalidPath(longest)) {
            try session.readLink(bytes("/a"))
        }
        #expect(!transport.isClosed)
        #expect(try session.readLink(bytes("/a")) == bytes("target"))
    }
}
