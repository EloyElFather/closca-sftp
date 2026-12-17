// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Remote file operations", .timeLimit(.minutes(1)), .onOwnThreads)
struct RemoteOperationsTests {
    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func name(_ text: String) throws -> FileName {
        try #require(FileName(bytes(text)))
    }

    private static func path(_ text: String) throws -> FilePath {
        try #require(FilePath(absolute: bytes(text)))
    }

    private static func path(_ url: URL) throws -> FilePath {
        try path(url.path)
    }

    private static func scripted(_ replies: [[UInt8]]) throws -> (RemoteDirectory, ScriptedTransport) {
        let transport = ScriptedTransport(replies: [versionReply] + replies)
        return (RemoteDirectory(session: try SFTPSession(transport: transport)), transport)
    }

    private static func realServer() throws -> (RemoteDirectory, SFTPSession) {
        let transport = try ProcessTransport(executableURL: URL(fileURLWithPath: "/usr/libexec/sftp-server"))
        endIfStuck(transport.process)
        let session = try SFTPSession(transport: transport)
        return (RemoteDirectory(session: session), session)
    }

    private static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-operations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    // Answers a REMOVE: refused for the paths named, OK for the rest.
    private static func removeReply(_ packet: [UInt8], refused: Set<String>) -> [UInt8] {
        guard case .remove(let id, let path)? = MemorySFTPServer.decode(packet) else {
            return []
        }
        var writer = ByteWriter()
        writer.writeUInt8(101)
        writer.writeUInt32(id)
        writer.writeUInt32(refused.contains(String(decoding: path, as: UTF8.self)) ? 3 : 0)
        writer.writeString([])
        writer.writeString([])
        return writer.bytes
    }

    @Test("Sends every REMOVE of many paths before the first answer, and gives the results in order")
    func removesManyAtOnce() throws {
        let paths = try (0..<100).map { try Self.path("/d/f\($0)") }
        let refused: Set<String> = ["/d/f3", "/d/f50", "/d/f99"]
        let transport = ScriptedTransport { packet in
            packet.first == 1 ? [versionReply] : []
        }
        nonisolated(unsafe) let source = RemoteDirectory(session: try SFTPSession(transport: transport))
        let results = Latch<[Result<Void, any Error>]>()
        Thread.detachNewThread {
            results.set(source.removeFiles(paths))
        }
        let deadline = Date().addingTimeInterval(20)
        while transport.sent.filter({ $0.first == 13 }).count < 100, Date() < deadline {
            usleep(10_000)
        }
        let sentBeforeAnswering = transport.sent.filter { $0.first == 13 }.count

        transport.release(transport.sent.filter { $0.first == 13 }.reversed().map { Self.removeReply($0, refused: refused) })
        let removed = try #require(results.wait(until: Date().addingTimeInterval(20)))

        #expect(sentBeforeAnswering == 100)
        #expect(removed.count == 100)
        for (index, result) in removed.enumerated() {
            if refused.contains("/d/f\(index)") {
                #expect(throws: SFTPError.status(code: .permissionDenied, message: [])) { try result.get() }
            } else {
                #expect(throws: Never.self) { try result.get() }
            }
        }
    }

    @Test("Says the connection is lost for every path whose removal had no answer when it broke")
    func losesTheRestWhenTheConnectionBreaks() throws {
        let paths = try (0..<20).map { try Self.path("/d/f\($0)") }
        let transport = ScriptedTransport { packet in
            packet.first == 1 ? [versionReply] : []
        }
        nonisolated(unsafe) let source = RemoteDirectory(session: try SFTPSession(transport: transport))
        let results = Latch<[Result<Void, any Error>]>()
        Thread.detachNewThread {
            results.set(source.removeFiles(paths))
        }
        let deadline = Date().addingTimeInterval(20)
        while transport.sent.filter({ $0.first == 13 }).count < 20, Date() < deadline {
            usleep(10_000)
        }
        // Five answers, then one for a request nobody made, which breaks the conversation after them.
        transport.release(transport.sent.filter { $0.first == 13 }.prefix(5).map { Self.removeReply($0, refused: []) } + [statusReply(id: 200, code: 0)])
        let removed = try #require(results.wait(until: Date().addingTimeInterval(20)))

        #expect(removed.prefix(5).allSatisfy { (try? $0.get()) != nil })
        #expect(removed.dropFirst(5).allSatisfy { result in
            if case .failure(let error) = result { return OperationFailure(error) == .browse(.connectionLost) }
            return false
        })
    }

    @Test("Removes many files on the real server, and refuses a directory among them")
    func removesManyOnTheRealServer() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<50 {
            try Data().write(to: directory.appendingPathComponent("f\(index)"))
        }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("sub"), withIntermediateDirectories: false)
        let (source, session) = try Self.realServer()
        defer { session.close() }

        let results = source.removeFiles(try (0..<50).map { try Self.path(directory.appendingPathComponent("f\($0)")) } + [try Self.path(directory.appendingPathComponent("sub"))])

        #expect(results.prefix(50).allSatisfy { (try? $0.get()) != nil })
        #expect((try? results[50].get()) == nil)
        #expect(Fixtures.names(in: directory) == ["sub"])
    }

    @Test("Refuses to rename a link onto a broken link, which OpenSSH would replace")
    func refusesRenameOfLinkOntoBrokenLink() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("link")
        let broken = directory.appendingPathComponent("broken")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "somewhere")
        try FileManager.default.createSymbolicLink(atPath: broken.path, withDestinationPath: "nowhere")
        let (source, session) = try Self.realServer()
        defer { session.close() }

        #expect(throws: OperationFailure.alreadyExists) {
            try source.rename(Self.path(link), to: Self.name("broken"))
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: broken.path) == "nowhere")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "somewhere")
    }

    @Test("Renames a file on the real server")
    func renamesFile() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("x".utf8).write(to: directory.appendingPathComponent("a"))
        let (source, session) = try Self.realServer()
        defer { session.close() }

        try source.rename(Self.path(directory.appendingPathComponent("a")), to: Self.name("año"))

        #expect(try Data(contentsOf: directory.appendingPathComponent("año")) == Data("x".utf8))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("a").path))
    }

    @Test("Sends no RENAME when the new name is taken")
    func sendsNoRenameOntoTakenName() throws {
        let (source, transport) = try Self.scripted([attributesReply(id: 1, permissions: 0o100644)])

        #expect(throws: OperationFailure.alreadyExists) {
            try source.rename(Self.path("/d/a"), to: Self.name("b"))
        }
        #expect(transport.sent.count == 2)
        #expect(transport.sent.last == Request.linkStat(id: 1, path: Self.bytes("/d/b")).encoded())
    }

    @Test("Asks for the new path again after a refusal, and says it is taken if it now exists")
    func explainsRefusalByAskingAgain() throws {
        let (source, transport) = try Self.scripted([
            statusReply(id: 1, code: 2),
            statusReply(id: 2, code: 2, message: "No such file"),
            attributesReply(id: 3, permissions: 0o120777),
        ])

        #expect(throws: OperationFailure.alreadyExists) {
            try source.rename(Self.path("/d/a"), to: Self.name("b"))
        }
        #expect(transport.sent[2] == Request.rename(id: 2, from: Self.bytes("/d/a"), to: Self.bytes("/d/b")).encoded())
    }

    @Test("Says a long name may be too long when the server refuses it and nothing has that name")
    func hintsAtLongName() throws {
        let long = String(repeating: "a", count: 256)
        let (source, _) = try Self.scripted([
            statusReply(id: 1, code: 2),
            statusReply(id: 2, code: 4, message: "Failure"),
            statusReply(id: 3, code: 2),
        ])

        #expect(throws: OperationFailure.refusedLongName(message: "Failure")) {
            try source.rename(Self.path("/d/a"), to: Self.name(long))
        }
    }

    @Test("Passes the refusal on as it is for a name of 255 bytes, or when the server says why", arguments: [
        (255, UInt8(4)),
        (300, UInt8(3)),
        (300, UInt8(2)),
    ])
    func passesRefusalOn(length: Int, code: UInt8) throws {
        let name = String(repeating: "a", count: length)
        let (source, _) = try Self.scripted([
            statusReply(id: 1, code: 2),
            statusReply(id: 2, code: code, message: "x"),
            statusReply(id: 3, code: 2),
        ])

        #expect(throws: SFTPError.status(code: StatusCode(rawValue: UInt32(code)), message: Self.bytes("x"))) {
            try source.rename(Self.path("/d/a"), to: Self.name(name))
        }
    }

    @Test("Passes on a refusal to look at the new name, without sending RENAME")
    func passesOnRefusalToLook() throws {
        let (source, transport) = try Self.scripted([statusReply(id: 1, code: 3, message: "Permission denied")])

        #expect(throws: SFTPError.status(code: .permissionDenied, message: Self.bytes("Permission denied"))) {
            try source.rename(Self.path("/d/a"), to: Self.name("b"))
        }
        #expect(transport.sent.count == 2)
    }

    @Test("Does not ask again when the conversation breaks")
    func doesNotAskAgainOnBrokenConversation() throws {
        let (source, transport) = try Self.scripted([statusReply(id: 1, code: 2)])

        #expect(throws: SFTPError.connectionClosed) {
            try source.rename(Self.path("/d/a"), to: Self.name("b"))
        }
        #expect(transport.sent.count == 3)
    }

    @Test("Refuses to make a directory where something exists, and says so")
    func refusesDirectoryWhereSomethingExists() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let taken = directory.appendingPathComponent("taken")
        try Data().write(to: taken)
        let (source, session) = try Self.realServer()
        defer { session.close() }

        try source.makeDirectory(Self.path(directory.appendingPathComponent("new")))
        #expect(throws: OperationFailure.alreadyExists) {
            try source.makeDirectory(Self.path(taken))
        }
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("new").path))
    }

    @Test("Makes a file on the server, and refuses one where something is, a broken link included, and says so")
    func makesFileAndRefusesTaken() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let taken = directory.appendingPathComponent("taken")
        let broken = directory.appendingPathComponent("broken")
        try Data("keep".utf8).write(to: taken)
        #expect(symlink("nowhere", broken.path) == 0)
        let (source, session) = try Self.realServer()
        defer { session.close() }

        try source.makeFile(Self.path(directory.appendingPathComponent("new.txt")))

        #expect(try source.linkAttributes(of: Self.path(directory.appendingPathComponent("new.txt"))).size == 0)
        #expect(throws: OperationFailure.alreadyExists) {
            try source.makeFile(Self.path(taken))
        }
        #expect(throws: OperationFailure.alreadyExists) {
            try source.makeFile(Self.path(broken))
        }
        #expect(try Data(contentsOf: taken) == Data("keep".utf8))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("nowhere").path))
    }

    @Test("Removes a link to a directory on the server and leaves what is inside")
    func removesLinkNotItsDirectory() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target")
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data().write(to: target.appendingPathComponent("kept"))
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target")
        let (source, session) = try Self.realServer()
        defer { session.close() }

        try source.removeFile(Self.path(link))

        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("kept").path))
        #expect(try source.linkAttributes(of: Self.path(target)).permissions.map { $0 & 0o170000 } == 0o040000)
    }

    @Test("Sets permissions, removes an empty directory and reads a link on the server")
    func performsOtherOperations() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("file")
        let empty = directory.appendingPathComponent("empty")
        let link = directory.appendingPathComponent("link")
        try Data().write(to: file)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "file")
        let (source, session) = try Self.realServer()
        defer { session.close() }

        try source.setPermissions(0o600, of: Self.path(file))
        try source.removeDirectory(Self.path(empty))

        #expect(try source.linkAttributes(of: Self.path(file)).permissions == 0o100600)
        #expect(!FileManager.default.fileExists(atPath: empty.path))
        #expect(try source.linkDestination(of: Self.path(link)) == Self.bytes("file"))
        #expect(FileMode.kind(of: try source.linkAttributes(of: Self.path(link)).permissions) == .link)
    }

    @Test("Has no Trash and cannot tell disks apart, without asking the server")
    func hasNoTrashNorDevices() throws {
        let (source, transport) = try Self.scripted([])

        #expect(try source.moveToTrash(Self.path("/d/a")) == .noTrash)
        #expect(try source.device(of: Self.path("/d")) == nil)
        #expect(transport.sent.count == 1)
    }
}
