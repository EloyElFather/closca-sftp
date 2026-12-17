// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("SFTP session against the real sftp-server", .timeLimit(.minutes(1)), .onOwnThreads)
struct SFTPSessionServerTests {
    private func connect() throws -> SFTPSession {
        let transport = try ProcessTransport(executableURL: URL(fileURLWithPath: "/usr/libexec/sftp-server"))
        endIfStuck(transport.process)
        return try SFTPSession(transport: transport)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sftp-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func list(_ directory: URL, with session: SFTPSession) throws -> [[DirectoryEntry]] {
        var batches: [[DirectoryEntry]] = []
        try session.listDirectory(Array(directory.path.utf8)) { batches.append($0) }
        return batches
    }

    // Sends one request without the session's waiting calls, the way a transfer does, and waits for its reply.
    private func ask(_ session: SFTPSession, _ makeRequest: (UInt32) -> Request) throws -> Response {
        let inbox = ReplyInbox()
        session.send(makeRequest, priority: .control, to: inbox, tag: 0)
        guard let reply = inbox.next(until: .now() + 30) else {
            throw SFTPError.connectionClosed
        }
        return try reply.result.get()
    }

    private func openFile(_ session: SFTPSession, _ path: String, _ flags: OpenFlags) throws -> [UInt8] {
        guard case .handle(_, let handle) = try ask(session, { .open(id: $0, path: Array(path.utf8), flags: flags, attributes: FileAttributes()) }) else {
            throw SFTPError.unexpectedResponse
        }
        return handle
    }

    @Test("Writes a file, reads it back the same, and says the end of the file once past it")
    func writesAndReadsAFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("data").path
        let session = try connect()
        defer { session.close() }
        let data = (0..<100_000).map { UInt8(truncatingIfNeeded: $0 * 7) }

        let writing = try openFile(session, path, [.write, .create, .truncate])
        #expect(try ask(session) { .write(id: $0, handle: writing, offset: 0, data: data) }.statusCode == .ok)
        #expect(try ask(session) { .fsync(id: $0, handle: writing) }.statusCode == .ok)
        guard case .attributes(_, let attributes) = try ask(session, { .fileStat(id: $0, handle: writing) }) else {
            Issue.record("FSTAT did not answer with attributes")
            return
        }
        #expect(attributes.size == 100_000)
        _ = try ask(session) { .close(id: $0, handle: writing) }

        let reading = try openFile(session, path, [.read])
        guard case .data(_, let back) = try ask(session, { .read(id: $0, handle: reading, offset: 0, length: 261_120) }) else {
            Issue.record("READ did not answer with data")
            return
        }
        #expect(back == data)
        #expect(try ask(session) { .read(id: $0, handle: reading, offset: 100_000, length: 10) }.statusCode == .endOfFile)
    }

    @Test("Replaces a file that exists with posix-rename")
    func replacesWithPosixRename() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let new = directory.appendingPathComponent("new")
        let old = directory.appendingPathComponent("old")
        try Data("new".utf8).write(to: new)
        try Data("old".utf8).write(to: old)
        let session = try connect()
        defer { session.close() }

        #expect(session.supports("posix-rename@openssh.com", version: "1"))
        #expect(try ask(session) { .posixRename(id: $0, from: Array(new.path.utf8), to: Array(old.path.utf8)) }.statusCode == .ok)
        #expect(try Data(contentsOf: old) == Data("new".utf8))
        #expect(!FileManager.default.fileExists(atPath: new.path))
    }

    @Test("Takes the limits of OpenSSH: reads and writes of 255 KiB")
    func takesTheLimitsOfOpenSSH() throws {
        let session = try connect()
        defer { session.close() }
        #expect(try session.limits() == SFTPLimits(readLength: 261_120, writeLength: 261_120, openFiles: 64))
    }

    @Test("Resolves a symbolic link to the path it points to")
    func resolvesSymbolicLink() throws {
        let session = try connect()
        defer { session.close() }

        #expect(try session.realPath(Array("/tmp".utf8)) == Array("/private/tmp".utf8))
    }

    @Test("Lists the files of a directory with their sizes and permissions")
    func listsDirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.txt")
        let folder = directory.appendingPathComponent("año")
        try Data("hola\n".utf8).write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: folder.path)
        let session = try connect()
        defer { session.close() }

        let entries = try list(directory, with: session).flatMap { $0 }

        let attributes = Dictionary(uniqueKeysWithValues: entries.map {
            (String(decoding: $0.name.bytes, as: UTF8.self), $0.attributes)
        })
        #expect(Set(attributes.keys) == ["notes.txt", "año"])
        #expect(attributes["notes.txt"]?.size == 5)
        #expect(attributes["notes.txt"]?.permissions == 0o100640)
        #expect(attributes["año"]?.permissions == 0o040750)
    }

    @Test("Lists an empty directory as no entries")
    func listsEmptyDirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try connect()
        defer { session.close() }

        #expect(try list(directory, with: session).isEmpty)
    }

    @Test("Lists a directory with more files than fit in one reply")
    func listsLargeDirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<300 {
            try Data().write(to: directory.appendingPathComponent("file-\(index)"))
        }
        let session = try connect()
        defer { session.close() }

        let batches = try list(directory, with: session)

        let names = Set(batches.flatMap { $0 }.map { String(decoding: $0.name.bytes, as: UTF8.self) })
        #expect(batches.count > 1)
        #expect(names == Set((0..<300).map { "file-\($0)" }))
    }

    @Test("Reports a directory that does not exist, and keeps working")
    func reportsMissingDirectory() throws {
        let session = try connect()
        defer { session.close() }
        let missing = Array("/nonexistent-\(UUID().uuidString)".utf8)

        do {
            try session.listDirectory(missing) { _ in }
            Issue.record("Listing a missing directory did not fail")
        } catch SFTPError.status(let code, _) {
            #expect(code == .noSuchFile)
        }

        #expect(try session.realPath(Array("/tmp".utf8)) == Array("/private/tmp".utf8))
    }

    @Test("Follows a link to a directory when asked for its attributes")
    func followsLinkToDirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target")
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let session = try connect()
        defer { session.close() }

        let attributes = try session.attributes(of: Array(link.path.utf8))

        #expect(attributes.permissions.map { $0 & 0o170000 } == 0o040000)
    }

    @Test("Reports a broken link as a refusal, and keeps working")
    func reportsBrokenLink() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("broken")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: directory.appendingPathComponent("missing")
        )
        let session = try connect()
        defer { session.close() }

        do {
            _ = try session.attributes(of: Array(link.path.utf8))
            Issue.record("Asking for a broken link did not fail")
        } catch SFTPError.status(let code, _) {
            #expect(code == .noSuchFile)
        }

        #expect(try session.realPath(Array("/tmp".utf8)) == Array("/private/tmp".utf8))
    }

    private func path(_ url: URL) -> [UInt8] {
        Array(url.path.utf8)
    }

    @Test("Refuses to rename a file onto one that exists, and leaves both as they were")
    func refusesRenameOntoFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = directory.appendingPathComponent("a")
        let new = directory.appendingPathComponent("b")
        try Data("a".utf8).write(to: old)
        try Data("b".utf8).write(to: new)
        let session = try connect()
        defer { session.close() }

        do {
            try session.rename(path(old), to: path(new))
            Issue.record("Renaming onto a file that exists did not fail")
        } catch SFTPError.status(let code, _) {
            #expect(code == .failure)
        }

        #expect(try Data(contentsOf: old) == Data("a".utf8))
        #expect(try Data(contentsOf: new) == Data("b".utf8))
    }

    @Test("Pins that OpenSSH replaces a broken link when renaming a link onto it")
    func pinsRenameOfLinkOntoBrokenLink() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("link")
        let broken = directory.appendingPathComponent("broken")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "somewhere")
        try FileManager.default.createSymbolicLink(atPath: broken.path, withDestinationPath: "nowhere")
        let session = try connect()
        defer { session.close() }

        try session.rename(path(link), to: path(broken))

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: broken.path) == "somewhere")
    }

    @Test("Removes a link to a directory and leaves what is inside the directory")
    func removesLinkNotItsDirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target")
        let inside = target.appendingPathComponent("kept")
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data().write(to: inside)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target")
        let session = try connect()
        defer { session.close() }

        try session.remove(path(link))

        #expect(!FileManager.default.fileExists(atPath: link.path))
        #expect(FileManager.default.fileExists(atPath: inside.path))
    }

    @Test("Refuses to remove a directory that is not empty")
    func refusesRemoveOfFullDirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let full = directory.appendingPathComponent("full")
        try FileManager.default.createDirectory(at: full, withIntermediateDirectories: false)
        try Data().write(to: full.appendingPathComponent("x"))
        let session = try connect()
        defer { session.close() }

        #expect(throws: SFTPError.self) {
            try session.removeDirectory(path(full))
        }
        #expect(FileManager.default.fileExists(atPath: full.path))
    }

    @Test("Makes a directory and removes it once it is empty")
    func makesAndRemovesDirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let new = directory.appendingPathComponent("new")
        let session = try connect()
        defer { session.close() }

        try session.makeDirectory(path(new))
        let attributes = try session.linkAttributes(of: path(new))
        try session.removeDirectory(path(new))

        #expect(attributes.permissions.map { $0 & 0o170000 } == 0o040000)
        #expect(!FileManager.default.fileExists(atPath: new.path))
    }

    @Test("Makes an empty file, with the permissions the umask gives")
    func makesFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let new = directory.appendingPathComponent("new.txt")
        let reference = directory.appendingPathComponent("reference")
        let made = open(reference.path, O_WRONLY | O_CREAT | O_EXCL, 0o666)
        try #require(made >= 0)
        close(made)
        let session = try connect()
        defer { session.close() }

        try session.makeFile(path(new))

        let attributes = try FileManager.default.attributesOfItem(atPath: new.path)
        let expected = try FileManager.default.attributesOfItem(atPath: reference.path)
        #expect(attributes[.type] as? FileAttributeType == .typeRegular)
        #expect(attributes[.size] as? Int == 0)
        #expect(attributes[.posixPermissions] as? Int == expected[.posixPermissions] as? Int)
    }

    @Test("Never makes a file over one that is there")
    func neverMakesFileOverFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("file")
        try Data("keep".utf8).write(to: file)
        let session = try connect()
        defer { session.close() }

        #expect(throws: SFTPError.self) {
            try session.makeFile(path(file))
        }
        #expect(try Data(contentsOf: file) == Data("keep".utf8))
    }

    @Test("Never follows a link when making a file, broken or not")
    func neverFollowsLinkWhenMakingFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kept = directory.appendingPathComponent("kept")
        let toKept = directory.appendingPathComponent("to-kept")
        let broken = directory.appendingPathComponent("broken")
        try Data("keep".utf8).write(to: kept)
        try FileManager.default.createSymbolicLink(atPath: toKept.path, withDestinationPath: "kept")
        try FileManager.default.createSymbolicLink(atPath: broken.path, withDestinationPath: "nowhere")
        let session = try connect()
        defer { session.close() }

        #expect(throws: SFTPError.self) {
            try session.makeFile(path(toKept))
        }
        #expect(throws: SFTPError.self) {
            try session.makeFile(path(broken))
        }
        #expect(try Data(contentsOf: kept) == Data("keep".utf8))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("nowhere").path))
    }

    @Test("Sets the permissions of a file")
    func setsPermissions() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("file")
        try Data().write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let session = try connect()
        defer { session.close() }

        try session.setPermissions(0o600, of: path(file))

        #expect(try session.linkAttributes(of: path(file)).permissions == 0o100600)
    }

    @Test("Tells a link from what it points to, and reads where it points")
    func readsLinkItself() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("target"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target")
        let session = try connect()
        defer { session.close() }

        let attributes = try session.linkAttributes(of: path(link))

        #expect(attributes.permissions.map { $0 & 0o170000 } == 0o120000)
        #expect(try session.readLink(path(link)) == Array("target".utf8))
    }
}

private extension Response {
    var statusCode: StatusCode? {
        if case .status(_, let code, _, _) = self {
            return code
        }
        return nil
    }
}
