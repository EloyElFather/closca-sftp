// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("local-folder-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return folder
}

// The permissions a file made with all of them gets here: what the umask of this process lets through.
private func umaskedPermissions() throws -> UInt32 {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let probe = folder.appendingPathComponent("probe").path
    let descriptor = open(probe, O_CREAT | O_EXCL | O_WRONLY, 0o777)
    defer { close(descriptor) }
    var info = stat()
    fstat(descriptor, &info)
    return UInt32(info.st_mode) & 0o777
}

@Suite("Local folder: a folder of this Mac opened to copy into or out of")
struct LocalFolderTests {
    @Test("Opens the chosen folder through a symbolic link")
    func opensThroughALink() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = folder.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: real.appendingPathComponent("inside"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "real")

        let opened = try LocalFolder(opening: Array(folder.appendingPathComponent("link").path.utf8))

        #expect(try opened.entry(named: name("inside"))?.kind == .file)
        #expect(opened.path == Array(folder.appendingPathComponent("link").path.utf8))
    }

    @Test("Refuses to open a folder that is not there")
    func refusesAMissingFolder() throws {
        #expect(throws: CopyError.local(ENOENT)) {
            try LocalFolder(opening: Array("/nonexistent-\(UUID().uuidString)".utf8))
        }
    }

    @Test("Does not follow a symbolic link to a folder inside the chosen folder")
    func doesNotFollowALinkInside() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("real"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "real")
        let opened = try LocalFolder(opening: Array(folder.path.utf8))

        for creating in [false, true] {
            do {
                _ = try opened.folder(named: name("link"), creating: creating)
                Issue.record("A link to a folder was opened as a folder")
            } catch let error as CopyError {
                #expect(error == .local(ELOOP) || error == .local(ENOTDIR))
            }
        }
    }

    @Test("Makes a folder with what the umask allows, and opens one that is already there")
    func makesAFolder() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let opened = try LocalFolder(opening: Array(folder.path.utf8))

        let made = try opened.folder(named: name("new"), creating: true)
        try Data("y".utf8).write(to: folder.appendingPathComponent("new/inside"))
        let again = try opened.folder(named: name("new"), creating: true)

        let permissions = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("new").path)[.posixPermissions] as? Int
        #expect(permissions.map(UInt32.init) == (try umaskedPermissions()))
        #expect(try made.entry(named: name("inside"))?.kind == .file)
        #expect(try again.entry(named: name("inside"))?.kind == .file)
        #expect(made.path == Array(folder.appendingPathComponent("new").path.utf8))
    }

    @Test("Refuses to open a file as the chosen folder")
    func refusesAFileAsTheFolder() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("file")
        try Data("x".utf8).write(to: file)

        #expect(throws: CopyError.local(ENOTDIR)) {
            try LocalFolder(opening: Array(file.path.utf8))
        }
    }

    @Test("Says why it cannot look at a name of a folder it may not search, rather than saying nothing is there")
    func saysWhyItCannotLook() throws {
        let folder = try makeFolder()
        defer {
            chmod(folder.path, 0o700)
            try? FileManager.default.removeItem(at: folder)
        }
        try Data("x".utf8).write(to: folder.appendingPathComponent("file"))
        let opened = try LocalFolder(opening: Array(folder.path.utf8))
        chmod(folder.path, 0o600)

        #expect(throws: CopyError.local(EACCES)) {
            try opened.entry(named: name("file"))
        }
    }

    @Test("Refuses to open a folder that is not there unless it makes it")
    func refusesAMissingFolderInside() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let opened = try LocalFolder(opening: Array(folder.path.utf8))

        #expect(throws: CopyError.local(ENOENT)) {
            try opened.folder(named: name("missing"), creating: false)
        }
    }

    @Test("Tells a file, a folder, a link and a named pipe apart, with the identity stat gives")
    func tellsKindsApart() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("file")
        try Data("hello".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o640, .modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "file")
        #expect(mkfifo(folder.appendingPathComponent("pipe").path, 0o600) == 0)
        let opened = try LocalFolder(opening: Array(folder.path.utf8))

        let entry = try #require(try opened.entry(named: name("file")))
        var info = stat()
        stat(file.path, &info)
        #expect(entry.kind == .file)
        #expect(entry.size == 5)
        #expect(entry.permissions == 0o640)
        #expect(entry.modified == 1_600_000_000)
        #expect(entry.identity == LocalIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino))
        #expect(try opened.entry(named: name("folder"))?.kind == .folder)
        #expect(try opened.entry(named: name("link"))?.kind == .link)
        #expect(try opened.entry(named: name("pipe"))?.kind == .other)
        #expect(try opened.entry(named: name("missing")) == nil)
    }
}
