// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Remote directory", .timeLimit(.minutes(1)), .onOwnThreads)
struct RemoteDirectoryTests {
    private struct Stop: Error {}

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func path(_ text: String) throws -> FilePath {
        try #require(FilePath(absolute: bytes(text)))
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
            .appendingPathComponent("remote-directory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    @Test("Starts in the directory REALPATH gives for a dot")
    func startsAtHome() throws {
        let (source, transport) = try Self.scripted([nameReply(id: 1, names: [Self.bytes("/home/eloy")])])

        #expect(try source.home() == Self.path("/home/eloy"))
        #expect(transport.sent.last == Request.realPath(id: 1, path: [0x2E]).encoded())
    }

    @Test("Sends REALPATH what was typed, trimmed, with the home for a tilde", arguments: [
        ("/etc", "/etc"),
        ("  /etc/ \n", "/etc/"),
        ("", "."),
        (" \t\n", "."),
        ("docs", "docs"),
        ("~", "."),
        ("~/", "."),
        ("~/x", "x"),
        ("~x", "~x"),
        ("/a/~/b", "/a/~/b"),
    ])
    func resolvesTypedPath(text: String, sent: String) throws {
        let (source, transport) = try Self.scripted([nameReply(id: 1, names: [Self.bytes("/r")])])

        #expect(try source.resolve(typed: text) == Self.path("/r"))
        #expect(transport.sent.last == Request.realPath(id: 1, path: Self.bytes(sent)).encoded())
    }

    @Test("Sends nothing for a typed path with a NUL byte")
    func refusesTypedNUL() throws {
        let (source, transport) = try Self.scripted([nameReply(id: 1, names: [Self.bytes("/r")])])

        #expect(throws: BrowseFailure.invalidPath) {
            try source.resolve(typed: "/a\u{0}b")
        }
        #expect(transport.sent.count == 1)
    }

    @Test("Hands over the rows in the order and the batches of the server")
    func listsInBatches() throws {
        let (source, transport) = try Self.scripted([
            handleReply(id: 1),
            nameReply(id: 2, names: [Self.bytes("b"), Self.bytes(".")]),
            nameReply(id: 3, names: [Self.bytes("a"), Self.bytes("c\u{202E}")]),
            statusReply(id: 4, code: 1),
            statusReply(id: 5, code: 0),
        ])
        var batches: [[String]] = []

        try source.list(Self.path("/d")) { batches.append($0.map(\.displayName)) }

        #expect(batches == [["b"], ["a", "c\u{27E8}202E\u{27E9}"]])
        #expect(transport.sent[1] == Request.openDirectory(id: 1, path: Self.bytes("/d")).encoded())
        #expect(transport.sent.last == Request.close(id: 5, handle: [0xAB, 0xCD]).encoded())
    }

    @Test("Stops listing when the rows are not wanted, and closes the directory on the server")
    func stopsListing() throws {
        let (source, transport) = try Self.scripted([
            handleReply(id: 1),
            nameReply(id: 2, names: [Self.bytes("a")]),
            statusReply(id: 3, code: 0),
        ])

        #expect(throws: Stop.self) {
            try source.list(Self.path("/d")) { _ in throw Stop() }
        }
        #expect(transport.sent.last == Request.close(id: 3, handle: [0xAB, 0xCD]).encoded())
        #expect(!transport.isClosed)
    }

    @Test("Tells where a link leads from the attributes the server gives", arguments: [
        (attributesReply(id: 1, permissions: 0o040755), FileItem.LinkTarget.directory),
        (attributesReply(id: 1, permissions: 0o100644), .notDirectory),
        (attributesReply(id: 1, permissions: 0o120777), .notDirectory),
        ([0x69, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00], .notDirectory),
        (statusReply(id: 1, code: 2, message: "No such file"), .broken),
        (statusReply(id: 1, code: 3, message: "Permission denied"), .broken),
    ])
    func tellsLinkTarget(reply: [UInt8], target: FileItem.LinkTarget) throws {
        let (source, transport) = try Self.scripted([reply])

        #expect(try source.linkTarget(of: Self.path("/l")) == target)
        #expect(transport.sent.last == Request.stat(id: 1, path: Self.bytes("/l")).encoded())
        #expect(!transport.isClosed)
    }

    @Test("Passes on a broken conversation when asked where a link leads")
    func passesOnBrokenLinkReply() throws {
        let (source, transport) = try Self.scripted([nameReply(id: 1, names: [Self.bytes("/x")])])

        #expect(throws: SFTPError.unexpectedResponse) {
            try source.linkTarget(of: Self.path("/l"))
        }
        #expect(transport.isClosed)
    }

    @Test("Lists a directory of the real sftp-server, and follows its links")
    func listsRealDirectory() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hola\n".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("to-sub").path, withDestinationPath: "sub")
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("nowhere").path, withDestinationPath: "missing")
        let (source, session) = try Self.realServer()
        defer { session.close() }
        let path = try Self.path(directory.path)

        var items: [FileItem] = []
        try source.list(path) { items += $0 }

        let kinds = Dictionary(uniqueKeysWithValues: items.map { ($0.displayName, $0.kind) })
        #expect(kinds == ["notes.txt": .file, "sub": .directory, "to-sub": .link, "nowhere": .link])
        #expect(items.first { $0.displayName == "notes.txt" }?.size == 5)
        #expect(try source.linkTarget(of: path.appending(#require(FileName(Self.bytes("to-sub"))))) == .directory)
        #expect(try source.linkTarget(of: path.appending(#require(FileName(Self.bytes("nowhere"))))) == .broken)
        #expect(try source.linkTarget(of: path.appending(#require(FileName(Self.bytes("notes.txt"))))) == .notDirectory)
    }

    @Test("Resolves typed paths with the real sftp-server")
    func resolvesWithRealServer() throws {
        let (source, session) = try Self.realServer()
        defer { session.close() }
        let current = try #require(realpath(".", nil))
        defer { free(current) }
        let home = try Self.path(String(cString: current))

        #expect(try source.home() == home)
        #expect(try source.resolve(typed: "~") == home)
        #expect(try source.resolve(typed: " /tmp/ ") == Self.path("/private/tmp"))
    }
}
