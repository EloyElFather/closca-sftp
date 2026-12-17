// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

private func bytes(_ text: String) -> [UInt8] {
    Array(text.utf8)
}

@Suite("SFTP session")
struct SFTPSessionTests {
    @Test("Starts by sending INIT and keeps the extensions of the server")
    func handshake() throws {
        let transport = ScriptedTransport(replies: [
            [0x02, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x61, 0x00, 0x00, 0x00, 0x01, 0x31],
        ])

        let session = try SFTPSession(transport: transport)

        #expect(transport.sent == [[0x01, 0x00, 0x00, 0x00, 0x03]])
        #expect(session.extensions == [ExtensionPair(name: [0x61], data: [0x31])])
    }

    @Test("Refuses a server that speaks another version", arguments: [0, 2, 4, 6] as [UInt8])
    func refusesOtherVersions(version: UInt8) {
        let transport = ScriptedTransport(replies: [[0x02, 0x00, 0x00, 0x00, version]])

        #expect(throws: SFTPError.unsupportedVersion(UInt32(version))) {
            try SFTPSession(transport: transport)
        }
        #expect(transport.isClosed)
    }

    @Test("Refuses a first reply that is not VERSION")
    func refusesHandshakeWithoutVersion() {
        let transport = ScriptedTransport(replies: [statusReply(id: 0, code: 0)])

        #expect(throws: SFTPError.unexpectedResponse) {
            try SFTPSession(transport: transport)
        }
        #expect(transport.isClosed)
    }

    @Test("Reports a server that closes before answering INIT")
    func reportsClosedHandshake() {
        let transport = ScriptedTransport(replies: [])

        #expect(throws: SFTPError.connectionClosed) {
            try SFTPSession(transport: transport)
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when a reply cannot be decoded")
    func closesOnUndecodableReply() {
        let transport = ScriptedTransport(replies: [[0xC8, 0x00, 0x00, 0x00, 0x01]])

        #expect(throws: DecodeError.unknownMessageType(200)) {
            try SFTPSession(transport: transport)
        }
        #expect(transport.isClosed)
    }

    @Test("Resolves a path with REALPATH")
    func resolvesPath() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            nameReply(id: 1, names: [bytes("/private/tmp")]),
        ])
        let session = try SFTPSession(transport: transport)

        let path = try session.realPath(bytes("/tmp"))

        #expect(path == bytes("/private/tmp"))
        #expect(transport.sent.last == Request.realPath(id: 1, path: bytes("/tmp")).encoded())
    }

    @Test("Uses a new id for every request")
    func usesNewIDForEveryRequest() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            nameReply(id: 1, names: [bytes("/a")]),
            nameReply(id: 2, names: [bytes("/b")]),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(try session.realPath(bytes("a")) == bytes("/a"))
        #expect(try session.realPath(bytes("b")) == bytes("/b"))
        #expect(transport.sent.dropFirst() == [
            Request.realPath(id: 1, path: bytes("a")).encoded(),
            Request.realPath(id: 2, path: bytes("b")).encoded(),
        ])
    }

    @Test("Reports the status when the server refuses a request, and stays open")
    func reportsRefusedRequest() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            statusReply(id: 1, code: 2, message: "No such file"),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .noSuchFile, message: bytes("No such file"))) {
            try session.realPath(bytes("/missing"))
        }
        #expect(!transport.isClosed)
    }

    @Test("Closes the connection when a reply answers another request")
    func closesOnMismatchedID() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            nameReply(id: 7, names: [bytes("/private/tmp")]),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unknownID(7)) {
            try session.realPath(bytes("/tmp"))
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when a reply has no id")
    func closesOnReplyWithoutID() throws {
        let transport = ScriptedTransport(replies: [versionReply, versionReply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.realPath(bytes("/tmp"))
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when REALPATH is not answered with exactly one name", arguments: [
        [],
        [Array("/a".utf8), Array("/b".utf8)],
    ] as [[[UInt8]]])
    func closesOnWrongNumberOfNames(names: [[UInt8]]) throws {
        let transport = ScriptedTransport(replies: [versionReply, nameReply(id: 1, names: names)])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.realPath(bytes("/tmp"))
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when success arrives where data was expected")
    func closesOnSuccessInsteadOfData() throws {
        let transport = ScriptedTransport(replies: [versionReply, statusReply(id: 1, code: 0)])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.realPath(bytes("/tmp"))
        }
        #expect(transport.isClosed)
    }

    @Test("Reports a server that closes before answering a request")
    func reportsClosedConnection() throws {
        let transport = ScriptedTransport(replies: [versionReply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.connectionClosed) {
            try session.realPath(bytes("/tmp"))
        }
        #expect(transport.isClosed)
    }

    @Test("Closes its transport when it is closed")
    func closesTransport() throws {
        let transport = ScriptedTransport(replies: [versionReply])
        let session = try SFTPSession(transport: transport)

        session.close()

        #expect(transport.isClosed)
    }

    @Test("Lists a directory: opens it, reads until the end and closes it")
    func listsDirectory() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [bytes("a.txt"), bytes("b.txt")]),
            nameReply(id: 3, names: [bytes("c.txt")]),
            statusReply(id: 4, code: 1),
            statusReply(id: 5, code: 0),
        ])
        let session = try SFTPSession(transport: transport)
        var batches: [[[UInt8]]] = []

        try session.listDirectory(bytes("/dir")) { batch in
            batches.append(batch.map(\.name.bytes))
        }

        #expect(batches == [[bytes("a.txt"), bytes("b.txt")], [bytes("c.txt")]])
        #expect(transport.sent.dropFirst() == [
            Request.openDirectory(id: 1, path: bytes("/dir")).encoded(),
            Request.readDirectory(id: 2, handle: [0xAB, 0xCD]).encoded(),
            Request.readDirectory(id: 3, handle: [0xAB, 0xCD]).encoded(),
            Request.readDirectory(id: 4, handle: [0xAB, 0xCD]).encoded(),
            Request.close(id: 5, handle: [0xAB, 0xCD]).encoded(),
        ])
    }

    @Test("Keeps the long name and the attributes of each entry")
    func keepsLongNameAndAttributes() throws {
        let name: [UInt8] = [0x68, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01]
            + [0x00, 0x00, 0x00, 0x01, 0x66]
            + [0x00, 0x00, 0x00, 0x02, 0x6C, 0x6E]
            + [0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x01, 0xA4]
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            name,
            statusReply(id: 3, code: 1),
            statusReply(id: 4, code: 0),
        ])
        let session = try SFTPSession(transport: transport)
        var entries: [DirectoryEntry] = []

        try session.listDirectory(bytes("/dir")) { entries += $0 }

        #expect(entries == [
            DirectoryEntry(
                name: try #require(FileName([0x66])),
                longname: [0x6C, 0x6E],
                attributes: FileAttributes(permissions: 0o644)
            ),
        ])
    }

    @Test("Leaves out the entries for the directory itself and its parent")
    func leavesOutDotEntries() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [bytes("."), bytes("a")]),
            nameReply(id: 3, names: [bytes("b"), bytes("..")]),
            statusReply(id: 4, code: 1),
            statusReply(id: 5, code: 0),
        ])
        let session = try SFTPSession(transport: transport)
        var batches: [[[UInt8]]] = []

        try session.listDirectory(bytes("/dir")) { batch in
            batches.append(batch.map(\.name.bytes))
        }

        #expect(batches == [[bytes("a")], [bytes("b")]])
    }

    @Test("Does not hand over a batch that only had the directory itself and its parent")
    func skipsBatchWithOnlyDotEntries() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [bytes("."), bytes("..")]),
            nameReply(id: 3, names: [bytes("a")]),
            statusReply(id: 4, code: 1),
            statusReply(id: 5, code: 0),
        ])
        let session = try SFTPSession(transport: transport)
        var batches: [[[UInt8]]] = []

        try session.listDirectory(bytes("/dir")) { batch in
            batches.append(batch.map(\.name.bytes))
        }

        #expect(batches == [[bytes("a")]])
    }

    @Test("Refuses a listing with an unsafe name, and still closes the directory", arguments: [
        [],
        Array("a/b".utf8),
        Array("../x".utf8),
        [0x61, 0x00],
    ] as [[UInt8]])
    func refusesListingWithUnsafeName(name: [UInt8]) throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [bytes("good"), name]),
            statusReply(id: 3, code: 0),
        ])
        let session = try SFTPSession(transport: transport)
        var batches = 0

        #expect(throws: SFTPError.invalidFileName(name)) {
            try session.listDirectory(bytes("/dir")) { _ in batches += 1 }
        }
        #expect(batches == 0)
        #expect(transport.sent.last == Request.close(id: 3, handle: [0xAB, 0xCD]).encoded())
        #expect(!transport.isClosed)
    }

    @Test("Refuses a listing with a name of a quarter of a megabyte, and keeps only the beginning of the name")
    func refusesListingWithHugeName() throws {
        let name = [UInt8](repeating: 0x61, count: 250_000)
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [bytes("good"), name]),
            statusReply(id: 3, code: 0),
        ])
        let session = try SFTPSession(transport: transport)
        var batches = 0

        #expect(throws: SFTPError.invalidFileName([UInt8](repeating: 0x61, count: 1_024))) {
            try session.listDirectory(bytes("/dir")) { _ in batches += 1 }
        }
        #expect(batches == 0)
        #expect(!transport.isClosed)
    }

    @Test("Reports the status when the server refuses to open the directory")
    func reportsRefusedOpen() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            statusReply(id: 1, code: 3, message: "Permission denied"),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .permissionDenied, message: bytes("Permission denied"))) {
            try session.listDirectory(bytes("/root")) { _ in }
        }
        #expect(transport.sent.count == 2)
        #expect(!transport.isClosed)
    }

    @Test("Closes the directory when reading it fails")
    func closesDirectoryAfterFailedRead() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            statusReply(id: 2, code: 4, message: "read failed"),
            statusReply(id: 3, code: 0),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .failure, message: bytes("read failed"))) {
            try session.listDirectory(bytes("/dir")) { _ in }
        }
        #expect(transport.sent.last == Request.close(id: 3, handle: [0xAB, 0xCD]).encoded())
    }

    @Test("Reports the first error when closing the directory also fails")
    func reportsFirstError() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            statusReply(id: 2, code: 4, message: "read failed"),
            statusReply(id: 3, code: 4, message: "close failed"),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .failure, message: bytes("read failed"))) {
            try session.listDirectory(bytes("/dir")) { _ in }
        }
    }

    @Test("Stops at a batch without entries, so a server cannot keep it reading forever")
    func stopsAtEmptyBatch() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [bytes("a")]),
            nameReply(id: 3, names: []),
            statusReply(id: 4, code: 0),
        ])
        let session = try SFTPSession(transport: transport)
        var batches: [[[UInt8]]] = []

        try session.listDirectory(bytes("/dir")) { batch in
            batches.append(batch.map(\.name.bytes))
        }

        #expect(batches == [[bytes("a")]])
        #expect(transport.sent.last == Request.close(id: 4, handle: [0xAB, 0xCD]).encoded())
    }

    @Test("Stops and closes the directory when the caller gives up")
    func stopsWhenCallerGivesUp() throws {
        struct GaveUp: Error, Equatable {}
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [bytes("a")]),
            statusReply(id: 3, code: 0),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: GaveUp()) {
            try session.listDirectory(bytes("/dir")) { _ in throw GaveUp() }
        }
        #expect(transport.sent.count == 4)
        #expect(transport.sent.last == Request.close(id: 3, handle: [0xAB, 0xCD]).encoded())
    }

    @Test("Closes the connection when OPENDIR is answered with the wrong kind of reply")
    func closesOnWrongReplyToOpen() throws {
        let transport = ScriptedTransport(replies: [versionReply, nameReply(id: 1, names: [bytes("x")])])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.listDirectory(bytes("/dir")) { _ in }
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when READDIR is answered with the wrong kind of reply")
    func closesOnWrongReplyToRead() throws {
        let transport = ScriptedTransport(replies: [versionReply, handleReply(id: 1), handleReply(id: 2)])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.listDirectory(bytes("/dir")) { _ in }
        }
        #expect(transport.isClosed)
    }

    @Test("Reports the status when the server refuses to close the directory")
    func reportsRefusedClose() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            statusReply(id: 2, code: 1),
            statusReply(id: 3, code: 4, message: "close failed"),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .failure, message: bytes("close failed"))) {
            try session.listDirectory(bytes("/dir")) { _ in }
        }
    }

    @Test("Refuses a listing that repeats the directory itself or its parent, so it cannot go on forever", arguments: [
        Array(".".utf8),
        Array("..".utf8),
    ] as [[UInt8]])
    func refusesRepeatedDotEntry(name: [UInt8]) throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [name]),
            nameReply(id: 3, names: [name]),
            statusReply(id: 4, code: 0),
        ])
        let session = try SFTPSession(transport: transport)
        var batches = 0

        #expect(throws: SFTPError.invalidFileName(name)) {
            try session.listDirectory(bytes("/dir")) { _ in batches += 1 }
        }
        #expect(batches == 0)
        #expect(transport.sent.last == Request.close(id: 4, handle: [0xAB, 0xCD]).encoded())
    }

    @Test("Refuses a batch that names the directory itself twice")
    func refusesDotTwiceInOneBatch() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [bytes("."), bytes("a"), bytes(".")]),
            statusReply(id: 3, code: 0),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.invalidFileName(bytes("."))) {
            try session.listDirectory(bytes("/dir")) { _ in }
        }
    }

    @Test("Closes the connection when OPENDIR is answered with success instead of a handle")
    func closesOnSuccessInsteadOfHandle() throws {
        let transport = ScriptedTransport(replies: [versionReply, statusReply(id: 1, code: 0)])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.listDirectory(bytes("/dir")) { _ in }
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when READDIR is answered with success instead of names")
    func closesOnSuccessInsteadOfNames() throws {
        let transport = ScriptedTransport(replies: [versionReply, handleReply(id: 1), statusReply(id: 2, code: 0)])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.listDirectory(bytes("/dir")) { _ in }
        }
        #expect(transport.isClosed)
    }

    @Test("Keeps counting after the largest id")
    func wrapsRequestID() throws {
        let lastID: [UInt8] = [0x68, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x01]
            + [0x00, 0x00, 0x00, 0x02, 0x2F, 0x61]
            + [0x00, 0x00, 0x00, 0x00]
            + [0x00, 0x00, 0x00, 0x00]
        let transport = ScriptedTransport(replies: [
            versionReply,
            lastID,
            nameReply(id: 0, names: [bytes("/b")]),
        ])
        let session = try SFTPSession(transport: transport)
        session.nextID = 0xFFFF_FFFF

        #expect(try session.realPath(bytes("a")) == bytes("/a"))
        #expect(try session.realPath(bytes("b")) == bytes("/b"))
    }

    @Test("Refuses a path from REALPATH that is not absolute or holds a NUL, and stays open", arguments: [
        Array("a/b".utf8),
        [],
        [0x2F, 0x61, 0x00, 0x62],
        [0x00],
    ] as [[UInt8]])
    func refusesUnsafeResolvedPath(path: [UInt8]) throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            nameReply(id: 1, names: [path]),
            nameReply(id: 2, names: [bytes("/b")]),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.invalidPath(path)) {
            try session.realPath(bytes("a"))
        }
        #expect(!transport.isClosed)
        #expect(try session.realPath(bytes("b")) == bytes("/b"))
    }

    @Test("Takes a resolved path of 16 KiB and refuses a longer one, keeping only its beginning")
    func boundsResolvedPath() throws {
        let longest = [0x2F] + [UInt8](repeating: 0x61, count: 16 * 1_024 - 1)
        let huge = [0x2F] + [UInt8](repeating: 0x61, count: 250_000)
        let transport = ScriptedTransport(replies: [
            versionReply,
            nameReply(id: 1, names: [longest]),
            nameReply(id: 2, names: [longest + [0x61]]),
            nameReply(id: 3, names: [huge]),
            nameReply(id: 4, names: [bytes("/b")]),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(SFTPSession.maxPathLength == 16 * 1_024)
        #expect(try session.realPath(bytes("a")) == longest)
        #expect(throws: SFTPError.invalidPath(longest)) {
            try session.realPath(bytes("a"))
        }
        #expect(throws: SFTPError.invalidPath(longest)) {
            try session.realPath(bytes("a"))
        }
        #expect(!transport.isClosed)
        #expect(try session.realPath(bytes("b")) == bytes("/b"))
    }

    @Test("Accepts an absolute path from REALPATH", arguments: ["/", "/a/b", "/a b/ñ"])
    func acceptsAbsoluteResolvedPath(path: String) throws {
        let transport = ScriptedTransport(replies: [versionReply, nameReply(id: 1, names: [bytes(path)])])
        let session = try SFTPSession(transport: transport)

        #expect(try session.realPath(bytes(".")) == bytes(path))
    }

    @Test("Asks for the attributes of a path with STAT")
    func asksForAttributes() throws {
        let transport = ScriptedTransport(replies: [versionReply, attributesReply(id: 1, permissions: 0o040755)])
        let session = try SFTPSession(transport: transport)

        let attributes = try session.attributes(of: bytes("/a"))

        #expect(attributes == FileAttributes(permissions: 0o040755))
        #expect(transport.sent.last == Request.stat(id: 1, path: bytes("/a")).encoded())
    }

    @Test("Reports the status when STAT is refused, and stays open")
    func reportsRefusedStat() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            statusReply(id: 1, code: 2, message: "No such file"),
            attributesReply(id: 2, permissions: 0o100644),
        ])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.status(code: .noSuchFile, message: bytes("No such file"))) {
            try session.attributes(of: bytes("/broken"))
        }
        #expect(!transport.isClosed)
        #expect(try session.attributes(of: bytes("/a")) == FileAttributes(permissions: 0o100644))
    }

    @Test("Closes the connection when STAT is answered with the wrong kind of reply", arguments: [
        statusReply(id: 1, code: 0),
        nameReply(id: 1, names: [Array("/a".utf8)]),
        handleReply(id: 1),
    ])
    func closesOnWrongReplyToStat(reply: [UInt8]) throws {
        let transport = ScriptedTransport(replies: [versionReply, reply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unexpectedResponse) {
            try session.attributes(of: bytes("/a"))
        }
        #expect(transport.isClosed)
    }

    @Test("Closes the connection when STAT is answered for another request")
    func closesOnMismatchedStat() throws {
        let transport = ScriptedTransport(replies: [versionReply, attributesReply(id: 9, permissions: 0o040755)])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unknownID(9)) {
            try session.attributes(of: bytes("/a"))
        }
        #expect(transport.isClosed)
    }

    @Test("Reports a server that closes before answering STAT")
    func reportsClosedStat() throws {
        let transport = ScriptedTransport(replies: [versionReply])
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.connectionClosed) {
            try session.attributes(of: bytes("/a"))
        }
        #expect(transport.isClosed)
    }
}
