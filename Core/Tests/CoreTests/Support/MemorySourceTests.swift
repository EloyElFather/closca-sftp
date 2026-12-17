// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Memory source", .timeLimit(.minutes(1)), .onOwnThreads)
struct MemorySourceTests {
    private static func path(_ text: String) -> FilePath {
        MemorySource.path(text)
    }

    private static func name(_ text: String) -> FileName {
        FileName(Array(text.utf8))!
    }

    private static func rows(_ source: MemorySource, _ text: String) throws -> [FileItem] {
        var rows: [FileItem] = []
        try source.list(path(text)) { rows += $0 }
        return rows
    }

    private static func names(_ rows: [FileItem]) -> [String] {
        rows.map(\.displayName)
    }

    @Test("Lists rows in the order they were added, in batches, with the kind of each")
    func listsInOrder() throws {
        let source = MemorySource()
        source.batchSize = 2
        source.addFile("/a/z")
        source.addDirectory("/a/y")
        source.addLink("/a/x", to: "/a/y")
        var batches: [[FileItem]] = []

        try source.list(Self.path("/a")) { batches.append($0) }

        #expect(batches.map(\.count) == [2, 1])
        #expect(Self.names(batches.flatMap { $0 }) == ["z", "y", "x"])
        #expect(batches.flatMap { $0 }.map(\.kind) == [.file, .directory, .link])
    }

    @Test("Can list links as directories while their attributes say link")
    func listsLinksAsDirectories() throws {
        let source = MemorySource()
        source.addLink("/a/link", to: "/elsewhere")
        source.listsLinksAsDirectories = true

        #expect(try Self.rows(source, "/a").map(\.kind) == [.directory])
        #expect(FileMode.kind(of: try source.linkAttributes(of: Self.path("/a/link")).permissions) == .link)
    }

    @Test("Can list rows without their type")
    func listsWithoutTypes() throws {
        let source = MemorySource()
        source.addDirectory("/a/sub")
        source.listsWithoutTypes = true

        #expect(try Self.rows(source, "/a").map(\.kind) == [.unknown])
        #expect(FileMode.kind(of: try source.linkAttributes(of: Self.path("/a/sub")).permissions) == .directory)
    }

    @Test("Refuses to remove what is undeletable, and keeps it")
    func refusesUndeletable() throws {
        let source = MemorySource()
        source.addFile("/a/f")
        source.undeletable = [Self.path("/a/f")]

        #expect(throws: SFTPError.status(code: .permissionDenied, message: Array("Permission denied".utf8))) {
            try source.removeFile(Self.path("/a/f"))
        }
        #expect(source.exists("/a/f"))
    }

    @Test("Can say it removes and keep everything")
    func keepsDeleted() throws {
        let source = MemorySource()
        source.addFile("/a/f")
        source.keepsDeleted = true

        try source.removeFile(Self.path("/a/f"))

        #expect(source.exists("/a/f"))
    }

    @Test("Removes files and empty directories, and refuses the rest as a server would")
    func removes() throws {
        let source = MemorySource()
        source.addFile("/a/f")
        source.addDirectory("/a/empty")
        source.addFile("/a/full/x")

        try source.removeFile(Self.path("/a/f"))
        try source.removeDirectory(Self.path("/a/empty"))

        #expect(!source.exists("/a/f"))
        #expect(!source.exists("/a/empty"))
        #expect(throws: SFTPError.status(code: .failure, message: Array("Failure".utf8))) {
            try source.removeDirectory(Self.path("/a/full"))
        }
        #expect(throws: SFTPError.status(code: .permissionDenied, message: Array("Permission denied".utf8))) {
            try source.removeFile(Self.path("/a/full"))
        }
        #expect(throws: SFTPError.status(code: .noSuchFile, message: Array("No such file".utf8))) {
            try source.removeFile(Self.path("/a/f"))
        }
    }

    @Test("Tells the disk of each path, and nothing when it cannot tell disks apart")
    func tellsDevices() throws {
        let source = MemorySource()
        source.addDirectory("/a/other")
        #expect(try source.device(of: Self.path("/a")) == nil)

        source.devices = [Self.path("/a/other"): 2]

        #expect(try source.device(of: Self.path("/a")) == 1)
        #expect(try source.device(of: Self.path("/a/other")) == 2)
    }

    @Test("Waits before each batch, and cannot read the disk of some paths")
    func waitsBeforeBatches() throws {
        let source = MemorySource()
        source.batchSize = 1
        source.batchDelay = 0.02
        source.addFile("/a/f")
        source.addFile("/a/g")
        source.devices = [:]
        source.unreadableDevices = [Self.path("/a/f")]
        let start = Date()

        _ = try Self.rows(source, "/a")

        #expect(Date().timeIntervalSince(start) >= 0.04)
        #expect(throws: SFTPError.self) {
            _ = try source.device(of: Self.path("/a/f"))
        }
        #expect(try source.device(of: Self.path("/a/g")) == 1)
    }

    @Test("Waits before every call")
    func waits() throws {
        let source = MemorySource()
        source.callDelay = 0.05
        let start = Date()

        _ = try source.linkAttributes(of: .root)

        #expect(Date().timeIntervalSince(start) >= 0.05)
    }

    @Test("Throws the error given once the calls run out")
    func failsAfterCalls() throws {
        let source = MemorySource()
        source.failAfter(calls: 2, with: SFTPError.connectionClosed)

        _ = try source.linkAttributes(of: .root)
        _ = try source.linkAttributes(of: .root)

        #expect(throws: SFTPError.connectionClosed) {
            _ = try source.linkAttributes(of: .root)
        }
    }

    @Test("Holds a call until its gate opens, and fails it as a broken conversation when the gate says so")
    func holdsCalls() throws {
        let source = MemorySource()
        source.addDirectory("/d")
        source.addLink("/l", to: "/d")
        let gate = source.hold(.linkTarget(Self.path("/l")))
        let answer = Latch<Result<FileItem.LinkTarget, BrowseFailure>>()
        let thread = Thread {
            answer.set(Result { try source.linkTarget(of: Self.path("/l")) }.mapError(BrowseFailure.init))
        }
        thread.start()
        let deadline = Date().addingTimeInterval(20)
        while source.log.isEmpty, Date() < deadline {
            usleep(1_000)
        }

        #expect(source.log == [.linkTarget(Self.path("/l"))])
        #expect(answer.wait(until: Date()) == nil)
        #expect(try source.linkAttributes(of: Self.path("/d")).permissions == 0o040755)

        gate.set(true)
        #expect(answer.wait(until: Date().addingTimeInterval(20)) == .success(.directory))

        let failing = source.hold(.list(Self.path("/d")))
        failing.set(false)
        #expect(throws: BrowseFailure.connectionLost) {
            try source.list(Self.path("/d")) { _ in }
        }
    }

    @Test("Has, in an endless tree, a directory and ten files in every directory, and never empties one")
    func isEndless() throws {
        let source = MemorySource()
        source.endless = true

        let deep = "/d/d/d/d"
        #expect(Self.names(try Self.rows(source, deep)) == ["d"] + (0..<10).map { "f\($0)" })
        try source.removeFile(Self.path(deep + "/f3"))
        #expect(try Self.rows(source, deep).count == 10)
        #expect(throws: SFTPError.self) {
            try source.removeDirectory(Self.path(deep))
        }
    }

    @Test("Refuses to list a directory that is unreadable")
    func refusesUnreadable() throws {
        let source = MemorySource()
        source.addFile("/a/f")
        source.unreadable = [Self.path("/a")]

        #expect(throws: SFTPError.status(code: .permissionDenied, message: Array("Permission denied".utf8))) {
            try source.list(Self.path("/a")) { _ in }
        }
    }

    @Test("Refuses to make or rename into a directory that is read-only")
    func refusesReadOnly() throws {
        let source = MemorySource()
        source.addFile("/a/f")
        source.readOnly = [Self.path("/a")]

        #expect(throws: SFTPError.status(code: .permissionDenied, message: Array("Permission denied".utf8))) {
            try source.makeDirectory(Self.path("/a/new"))
        }
        #expect(throws: SFTPError.status(code: .permissionDenied, message: Array("Permission denied".utf8))) {
            try source.rename(Self.path("/a/f"), to: Self.name("g"))
        }
    }

    @Test("Renames with everything inside, and never onto something that exists")
    func renames() throws {
        let source = MemorySource()
        source.addFile("/a/dir/inner/x")
        source.addFile("/a/taken")

        try source.rename(Self.path("/a/dir"), to: Self.name("moved"))

        #expect(source.exists("/a/moved/inner/x"))
        #expect(!source.exists("/a/dir"))
        #expect(Self.names(try Self.rows(source, "/a")) == ["moved", "taken"])
        #expect(throws: OperationFailure.alreadyExists) {
            try source.rename(Self.path("/a/moved"), to: Self.name("taken"))
        }
        try source.makeDirectory(Self.path("/a/new"))
        #expect(throws: OperationFailure.alreadyExists) {
            try source.makeDirectory(Self.path("/a/new"))
        }
    }

    @Test("Makes an empty file, never where something is nor in a directory that is read-only")
    func makesFile() throws {
        let source = MemorySource()
        source.addFile("/a/taken")
        source.addDirectory("/locked")
        source.readOnly = [Self.path("/locked")]

        try source.makeFile(Self.path("/a/new"))

        #expect(try source.linkAttributes(of: Self.path("/a/new")) == FileAttributes(size: 0, permissions: 0o100644))
        #expect(throws: OperationFailure.alreadyExists) {
            try source.makeFile(Self.path("/a/taken"))
        }
        #expect(throws: SFTPError.status(code: .permissionDenied, message: Array("Permission denied".utf8))) {
            try source.makeFile(Self.path("/locked/new"))
        }
        #expect(source.log.contains(.makeFile(Self.path("/a/new"))))
    }

    @Test("Sets the permissions of a file, and reads where a link points")
    func setsPermissionsAndReadsLinks() throws {
        let source = MemorySource()
        source.addFile("/a/f", mode: 0o644)
        source.addLink("/a/l", to: "f")

        try source.setPermissions(0o100600, of: Self.path("/a/f"))

        #expect(source.mode(of: "/a/f") == 0o600)
        #expect(try source.linkDestination(of: Self.path("/a/l")) == Array("f".utf8))
        #expect(try source.moveToTrash(Self.path("/a/f")) == .noTrash)
        source.hasTrash = true
        #expect(try source.moveToTrash(Self.path("/a/f")) == .trashed)
        #expect(!source.exists("/a/f"))
    }

    @Test("Can give attributes without permissions, and have paths without a Trash")
    func hidesPermissionsAndTrash() throws {
        let source = MemorySource()
        source.addFile("/a/f")
        source.addFile("/a/g")
        source.hasTrash = true
        source.hidesPermissions = [Self.path("/a/f")]
        source.noTrash = [Self.path("/a/f")]

        #expect(try source.linkAttributes(of: Self.path("/a/f")).permissions == nil)
        #expect(try source.linkAttributes(of: Self.path("/a/g")).permissions == 0o100644)
        #expect(try source.moveToTrash(Self.path("/a/f")) == .noTrash)
        #expect(source.exists("/a/f"))
        source.undeletable = [Self.path("/a/g")]
        #expect(throws: SFTPError.self) {
            _ = try source.moveToTrash(Self.path("/a/g"))
        }
    }

    @Test("Writes down what it was asked, in order")
    func writesDownCalls() throws {
        let source = MemorySource()
        source.addFile("/a/f")

        _ = try source.linkAttributes(of: Self.path("/a/f"))
        try source.removeFile(Self.path("/a/f"))

        #expect(source.log == [.linkAttributes(Self.path("/a/f")), .removeFile(Self.path("/a/f"))])
    }
}
