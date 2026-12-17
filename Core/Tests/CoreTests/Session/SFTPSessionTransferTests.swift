// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

private func bytes(_ text: String) -> [UInt8] {
    Array(text.utf8)
}

private func versionReply(announcing extensions: [(String, String)]) -> [UInt8] {
    var writer = ByteWriter()
    writer.writeUInt8(2)
    writer.writeUInt32(3)
    for (name, data) in extensions {
        writer.writeString(name)
        writer.writeString(data)
    }
    return writer.bytes
}

private func limitsReply(id: UInt32, _ values: [UInt64]) -> [UInt8] {
    var writer = ByteWriter()
    writer.writeUInt8(201)
    writer.writeUInt32(id)
    for value in values {
        writer.writeUInt64(value)
    }
    return writer.bytes
}

private let limitsAnnounced = versionReply(announcing: [("limits@openssh.com", "1")])

private func dataReply(id: UInt8, _ data: [UInt8]) -> [UInt8] {
    var writer = ByteWriter()
    writer.writeUInt8(103)
    writer.writeUInt32(UInt32(id))
    writer.writeString(data)
    return writer.bytes
}

// The kinds of the packets sent after the INIT, by their first byte.
private func kinds(_ sent: [[UInt8]]) -> [UInt8] {
    sent.dropFirst().compactMap(\.first)
}

@Suite("SFTP session: what transfers need", .timeLimit(.minutes(1)), .onOwnThreads)
struct SFTPSessionTransferTests {
    @Test("Reads the start of a file with OPEN, one READ and CLOSE: part of a long one, all of a short one, none of an empty one")
    func readsTheStartOfAFile() throws {
        let folder = try Fixtures.folder("read-start")
        defer { try? FileManager.default.removeItem(at: folder) }
        let long = Fixtures.randomBytes(100 * 1_024)
        try Data(long).write(to: folder.appendingPathComponent("long"))
        try Data("0123456789".utf8).write(to: folder.appendingPathComponent("short"))
        try Data().write(to: folder.appendingPathComponent("empty"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder"), withIntermediateDirectories: false)
        let bench = try SFTPServerBench()
        let path = { (name: String) in Array(folder.appendingPathComponent(name).path.utf8) }

        let start = bench.recorder.sent.count
        #expect(try bench.session.readStart(of: path("long"), length: 8_192, priority: .editing) == Array(long.prefix(8_192)))
        #expect(kinds([[]] + bench.recorder.sent.dropFirst(start)) == [3, 5, 4])
        #expect(bench.recorder.reads.last?.length == 8_192)
        #expect(try bench.session.readStart(of: path("short"), length: 8_192, priority: .editing) == Array("0123456789".utf8))
        #expect(try bench.session.readStart(of: path("empty"), length: 8_192, priority: .editing) == [])
        let beforeFolder = bench.recorder.sent.count
        #expect(throws: SFTPError.self) { try bench.session.readStart(of: path("folder"), length: 8_192, priority: .editing) }
        #expect(kinds([[]] + bench.recorder.sent.dropFirst(beforeFolder)) == [3, 5, 4])
    }

    @Test("Closes the file when the READ of its start is refused or reaches the end, and keeps what it read when CLOSE is refused")
    func readsTheStartFromAServerThatMisbehaves() throws {
        let refused = ScriptedTransport(replies: [versionReply, handleReply(id: 1), statusReply(id: 2, code: 4), statusReply(id: 3, code: 0)])
        #expect(throws: SFTPError.status(code: .failure, message: [])) {
            try SFTPSession(transport: refused).readStart(of: bytes("/a"), length: 8, priority: .editing)
        }
        #expect(kinds(refused.sent) == [3, 5, 4])

        let ended = ScriptedTransport(replies: [versionReply, handleReply(id: 1), statusReply(id: 2, code: 1), statusReply(id: 3, code: 0)])
        #expect(try SFTPSession(transport: ended).readStart(of: bytes("/a"), length: 8, priority: .editing) == [])
        #expect(kinds(ended.sent) == [3, 5, 4])

        let notClosed = ScriptedTransport(replies: [versionReply, handleReply(id: 1), dataReply(id: 2, bytes("ab")), statusReply(id: 3, code: 4)])
        #expect(try SFTPSession(transport: notClosed).readStart(of: bytes("/a"), length: 8, priority: .editing) == bytes("ab"))

        let notOpened = ScriptedTransport(replies: [versionReply, statusReply(id: 1, code: 2)])
        #expect(throws: SFTPError.status(code: .noSuchFile, message: [])) {
            try SFTPSession(transport: notOpened).readStart(of: bytes("/a"), length: 8, priority: .editing)
        }
        #expect(kinds(notOpened.sent) == [3])
    }

    @Test("Closes the connection when the start of a file comes back longer than asked")
    func refusesAStartLongerThanAsked() throws {
        let transport = ScriptedTransport(replies: [versionReply, handleReply(id: 1), dataReply(id: 2, bytes("abcde"))])
        #expect(throws: SFTPError.unexpectedResponse) {
            try SFTPSession(transport: transport).readStart(of: bytes("/a"), length: 4, priority: .editing)
        }
        #expect(transport.isClosed)
    }

    @Test("Takes the lengths the server announces, up to the largest a packet of 256 KiB carries")
    func takesTheAnnouncedLimits() throws {
        let transport = ScriptedTransport(replies: [limitsAnnounced, limitsReply(id: 1, [262_144, 261_120, 261_120, 1_048_571])])
        let session = try SFTPSession(transport: transport)
        #expect(try session.limits() == SFTPLimits(readLength: 261_120, writeLength: 261_120, openFiles: 64))
        #expect(transport.sent.last == Request.limits(id: 1).encoded())
    }

    @Test("Takes the standard lengths for limits of zero, and cuts limits that are too large")
    func boundsTheAnnouncedLimits() throws {
        let zeros = try SFTPSession(transport: ScriptedTransport(replies: [limitsAnnounced, limitsReply(id: 1, [0, 0, 0, 0])]))
        #expect(try zeros.limits() == .standard)
        let huge = try SFTPSession(transport: ScriptedTransport(replies: [limitsAnnounced, limitsReply(id: 1, [.max, .max, .max, .max])]))
        #expect(try huge.limits() == SFTPLimits(readLength: 261_120, writeLength: 261_120, openFiles: 64))
        let few = try SFTPSession(transport: ScriptedTransport(replies: [limitsAnnounced, limitsReply(id: 1, [262_144, 4_096, 8_192, 10])]))
        #expect(try few.limits() == SFTPLimits(readLength: 4_096, writeLength: 8_192, openFiles: 10))
    }

    @Test("Takes the standard lengths without asking when the server does not announce its limits")
    func usesTheStandardLimitsWithoutTheExtension() throws {
        let transport = ScriptedTransport(replies: [versionReply])
        let session = try SFTPSession(transport: transport)
        #expect(try session.limits() == .standard)
        #expect(transport.sent.count == 1)
    }

    @Test("Takes the standard lengths when the server refuses to say its limits, and stays open")
    func usesTheStandardLimitsWhenRefused() throws {
        let transport = ScriptedTransport(replies: [limitsAnnounced, statusReply(id: 1, code: 8), statusReply(id: 2, code: 0)])
        let session = try SFTPSession(transport: transport)
        #expect(try session.limits() == .standard)
        try session.remove(bytes("/a"))
    }

    @Test("Closes the connection when the limits come back cut short")
    func closesOnShortLimits() throws {
        let transport = ScriptedTransport(replies: [limitsAnnounced, limitsReply(id: 1, [1, 2, 3])])
        let session = try SFTPSession(transport: transport)
        #expect(throws: SFTPError.unexpectedResponse) { try session.limits() }
        #expect(transport.isClosed)
    }

    @Test("Tells whether the server announced an extension, with that version")
    func tellsTheAnnouncedExtensions() throws {
        let session = try SFTPSession(transport: ScriptedTransport(replies: [versionReply(announcing: [("posix-rename@openssh.com", "1")])]))
        #expect(session.supports("posix-rename@openssh.com", version: "1"))
        #expect(!session.supports("posix-rename@openssh.com", version: "2"))
        #expect(!session.supports("fsync@openssh.com", version: "1"))
    }

    @Test("Reads a directory a part at a time: the same as a listing, and closes it")
    func readsADirectoryInParts() throws {
        let transport = ScriptedTransport(replies: [
            versionReply,
            handleReply(id: 1),
            nameReply(id: 2, names: [[0x2E], bytes("a")]),
            nameReply(id: 3, names: [[0x2E, 0x2E]]),
            nameReply(id: 4, names: [bytes("b")]),
            statusReply(id: 5, code: 1),
            statusReply(id: 6, code: 0),
        ])
        let session = try SFTPSession(transport: transport)
        var cursor = try session.openDirectory(bytes("/d"), priority: .control)
        var parts: [[String]] = []
        while let part = try session.readDirectory(&cursor, priority: .control) {
            parts.append(part.map { String(decoding: $0.name.bytes, as: UTF8.self) })
        }
        #expect(parts == [["a"], [], ["b"]])
        try session.closeDirectory(cursor, priority: .control)
        #expect(transport.sent.last == Request.close(id: 6, handle: [0xAB, 0xCD]).encoded())
    }

    @Test("Refuses a directory read in parts that repeats the directory itself")
    func refusesARepeatedDotInParts() throws {
        let transport = ScriptedTransport(replies: [
            versionReply, handleReply(id: 1), nameReply(id: 2, names: [[0x2E]]), nameReply(id: 3, names: [[0x2E]]),
        ])
        let session = try SFTPSession(transport: transport)
        var cursor = try session.openDirectory(bytes("/d"))
        _ = try session.readDirectory(&cursor)
        #expect(throws: SFTPError.invalidFileName([0x2E])) { try session.readDirectory(&cursor) }
    }

    @Test("Takes an empty part as the end, so a server cannot keep it reading forever")
    func takesAnEmptyPartAsTheEnd() throws {
        let transport = ScriptedTransport(replies: [versionReply, handleReply(id: 1), nameReply(id: 2, names: [])])
        let session = try SFTPSession(transport: transport)
        var cursor = try session.openDirectory(bytes("/d"))
        #expect(try session.readDirectory(&cursor) == nil)
    }

    @Test("Sets only the attributes it is given with SETSTAT")
    func setsOnlyTheGivenAttributes() throws {
        let transport = ScriptedTransport(replies: [versionReply, statusReply(id: 1, code: 0)])
        let session = try SFTPSession(transport: transport)
        let times = FileAttributes(times: FileAttributes.Times(accessed: 1, modified: 2))
        try session.setAttributes(times, of: bytes("/a"))
        #expect(transport.sent.last == Request.setStat(id: 1, path: bytes("/a"), attributes: times).encoded())
        #expect(Array(transport.sent.last![9 + 2..<9 + 2 + 4]) == [0x00, 0x00, 0x00, 0x08])
    }
}
