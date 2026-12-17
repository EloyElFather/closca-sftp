// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Local directory", .timeLimit(.minutes(1)), .onOwnThreads)
struct LocalDirectoryTests {
    private struct Stop: Error {}

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func path(_ text: String) throws -> FilePath {
        try #require(FilePath(absolute: bytes(text)))
    }

    private static func name(_ text: String) throws -> FileName {
        try #require(FileName(bytes(text)))
    }

    // A directory of its own for each test, under its real path: the temporary folder is behind a link.
    private static func makeDirectory() throws -> URL {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-directory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        let real = try #require(realpath(made.path, nil))
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }

    // The descriptors of this program open on the directory at this path.
    private static func descriptors(at path: String) -> Int {
        openDescriptors(at: path).count
    }

    private static func openDescriptors(at path: String) -> [Int32] {
        var found: [Int32] = []
        for descriptor in 0..<getdtablesize() {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else {
                continue
            }
            let length = buffer.firstIndex(of: 0) ?? buffer.count
            if String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self) == path {
                found.append(descriptor)
            }
        }
        return found
    }

    private static func listAll(_ source: LocalDirectory, _ path: FilePath) throws -> [FileItem] {
        var items: [FileItem] = []
        try source.list(path) { items += $0 }
        return items
    }

    @Test("Lists files, directories, links and odd names with the attributes of each row itself")
    func listsRows() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let notes = directory.appendingPathComponent("notes.txt")
        try Data("hola\n".utf8).write(to: notes)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: notes.path)
        // Accessed and modified apart: FileManager would set both to the same date.
        var times = [timespec(tv_sec: 1_600_000_000, tv_nsec: 0), timespec(tv_sec: 1_700_000_000, tv_nsec: 0)]
        try #require(utimensat(AT_FDCWD, notes.path, &times, 0) == 0)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("to-sub").path, withDestinationPath: "sub")
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("nowhere").path, withDestinationPath: "missing")
        try Data().write(to: directory.appendingPathComponent("a\u{1B}b"))

        let items = try Self.listAll(LocalDirectory(), Self.path(directory.path))

        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.displayName, $0) })
        #expect(Set(byName.keys) == ["notes.txt", "sub", "to-sub", "nowhere", "a\u{241B}b"])
        #expect(byName["notes.txt"]?.kind == .file)
        #expect(byName["notes.txt"]?.size == 5)
        #expect(byName["notes.txt"]?.modified == 1_700_000_000)
        #expect(byName["notes.txt"]?.permissions == 0o100640)
        #expect(byName["notes.txt"]?.owner?.userID == getuid())
        #expect(byName["sub"]?.kind == .directory)
        #expect(byName["to-sub"]?.kind == .link)
        #expect(byName["to-sub"]?.size == 3)
        #expect(byName["to-sub"]?.linkTarget == .unresolved)
        #expect(byName["nowhere"]?.kind == .link)
        #expect(byName["a\u{241B}b"]?.name.bytes == [0x61, 0x1B, 0x62])
        #expect(byName["a\u{241B}b"]?.warnings == .suspiciousCharacters)
    }

    @Test("Hands over nothing for an empty directory")
    func listsEmptyDirectory() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var batches = 0

        try LocalDirectory().list(Self.path(directory.path)) { _ in batches += 1 }

        #expect(batches == 0)
    }

    @Test("Hands over 2,500 rows in batches of 1,000 at most")
    func listsInBatches() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for number in 0..<2500 {
            try Data().write(to: directory.appendingPathComponent("f\(number)"))
        }
        var sizes: [Int] = []
        var names = Set<String>()

        try LocalDirectory().list(Self.path(directory.path)) { batch in
            sizes.append(batch.count)
            names.formUnion(batch.map(\.displayName))
        }

        #expect(sizes == [1000, 1000, 500])
        #expect(names.count == 2500)
    }

    @Test("Stops listing when the rows are not wanted, and closes the directory")
    func stopsListing() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("a"))
        var openWhileListing = 0

        #expect(throws: Stop.self) {
            try LocalDirectory().list(Self.path(directory.path)) { _ in
                openWhileListing = Self.descriptors(at: directory.path)
                throw Stop()
            }
        }
        #expect(openWhileListing == 1)
        #expect(Self.descriptors(at: directory.path) == 0)
    }

    @Test("Closes the directory when it has listed it all")
    func closesAfterListing() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("a"))

        _ = try Self.listAll(LocalDirectory(), Self.path(directory.path))

        #expect(Self.descriptors(at: directory.path) == 0)
    }

    @Test("Fails with the error of the system for what cannot be listed")
    func failsToList() throws {
        let directory = try Self.makeDirectory()
        let locked = directory.appendingPathComponent("locked")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: directory)
        }
        try Data().write(to: directory.appendingPathComponent("file"))
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        let source = LocalDirectory()

        #expect(throws: POSIXError(.ENOENT)) {
            try source.list(Self.path(directory.path + "/missing")) { _ in }
        }
        #expect(throws: POSIXError(.ENOTDIR)) {
            try source.list(Self.path(directory.path + "/file")) { _ in }
        }
        #expect(throws: POSIXError(.EACCES)) {
            try source.list(Self.path(locked.path)) { _ in }
        }
    }

    @Test("Lists without attributes a directory that can be read but not entered")
    func listsUnenterableDirectory() throws {
        let directory = try Self.makeDirectory()
        let closed = directory.appendingPathComponent("closed")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false)
        try Data("hola\n".utf8).write(to: closed.appendingPathComponent("inside"))
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: closed.path)

        let items = try Self.listAll(LocalDirectory(), Self.path(closed.path))

        #expect(items.map(\.displayName) == ["inside"])
        #expect(items.first?.kind == .unknown)
        #expect(items.first?.size == nil)
        #expect(items.first?.permissions == nil)
    }

    @Test("Tells where a link leads by following it")
    func tellsLinkTarget() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("file"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("to-sub").path, withDestinationPath: "sub")
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("to-file").path, withDestinationPath: "file")
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("nowhere").path, withDestinationPath: "missing")
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("loop").path, withDestinationPath: "loop")
        let source = LocalDirectory()
        let path = try Self.path(directory.path)

        #expect(try source.linkTarget(of: path.appending(Self.name("to-sub"))) == .directory)
        #expect(try source.linkTarget(of: path.appending(Self.name("to-file"))) == .notDirectory)
        #expect(try source.linkTarget(of: path.appending(Self.name("nowhere"))) == .broken)
        #expect(try source.linkTarget(of: path.appending(Self.name("loop"))) == .broken)
    }

    @Test("Resolves what was typed against its home, without asking the disk", arguments: [
        ("~", "/Users/test"),
        ("~/", "/Users/test"),
        ("~/x", "/Users/test/x"),
        ("~/x//y/", "/Users/test/x/y"),
        ("~/../etc", "/Users/test/../etc"),
        ("", "/Users/test"),
        (" \t\n", "/Users/test"),
        ("/a//b/", "/a/b"),
        ("  /tmp  ", "/tmp"),
        ("/", "/"),
    ])
    func resolvesTypedPath(text: String, expected: String) throws {
        let source = try LocalDirectory(homePath: Self.path("/Users/test"))

        #expect(try source.resolve(typed: text) == Self.path(expected))
    }

    @Test("Refuses typed text that is not an absolute path", arguments: ["docs", "./docs", "~x", "~root/x", "/a\u{0}b"])
    func refusesTypedPath(text: String) throws {
        let source = try LocalDirectory(homePath: Self.path("/Users/test"))

        #expect(throws: BrowseFailure.invalidPath) {
            try source.resolve(typed: text)
        }
    }

    @Test("Starts in the home of the user unless told another")
    func startsAtHome() throws {
        #expect(try LocalDirectory().home() == Self.path(NSHomeDirectory()))
        #expect(try LocalDirectory(homePath: Self.path("/Users/test")).home() == Self.path("/Users/test"))
    }

    // Counts the calls of a watch, made on a thread of its own.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func add() {
            lock.lock()
            value += 1
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private static func eventually(seconds: TimeInterval = 30, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            usleep(5_000)
        }
        return true
    }

    @Test("Tells when a row is added to, renamed in or taken from a directory it watches, and closes it once cancelled")
    func watchesDirectory() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = Calls()
        let watch = try #require(LocalDirectory().watch(try Self.path(directory.path)) { calls.add() })
        let opened = Self.openDescriptors(at: directory.path)
        #expect(opened.count == 1)
        #expect(opened.allSatisfy { fcntl($0, F_GETFD) & FD_CLOEXEC != 0 })

        let first = directory.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: first)
        #expect(Self.eventually { calls.count > 0 })
        var seen = calls.count
        let second = directory.appendingPathComponent("b.txt")
        try FileManager.default.moveItem(at: first, to: second)
        #expect(Self.eventually { calls.count > seen })
        seen = calls.count
        try FileManager.default.removeItem(at: second)
        #expect(Self.eventually { calls.count > seen })

        watch.cancel()
        #expect(Self.eventually { Self.descriptors(at: directory.path) == 0 })
        seen = calls.count
        try Data("c".utf8).write(to: directory.appendingPathComponent("c.txt"))
        usleep(300_000)
        #expect(calls.count == seen)
        watch.cancel()
    }

    @Test("Tells when the directory it watches is moved or removed")
    func watchesDirectoryItself() throws {
        let parent = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let moved = parent.appendingPathComponent("moved")
        let removed = parent.appendingPathComponent("removed")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: false)
        let movedCalls = Calls()
        let removedCalls = Calls()
        let watches = [
            LocalDirectory().watch(try Self.path(moved.path)) { movedCalls.add() },
            LocalDirectory().watch(try Self.path(removed.path)) { removedCalls.add() },
        ]
        #expect(watches.allSatisfy { $0 != nil })

        try FileManager.default.moveItem(at: moved, to: parent.appendingPathComponent("elsewhere"))
        try FileManager.default.removeItem(at: removed)

        #expect(Self.eventually { movedCalls.count > 0 && removedCalls.count > 0 })
    }

    @Test("Closes the directory it watches once the watch is let go of")
    func closesWatchWhenReleased() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var watch = LocalDirectory().watch(try Self.path(directory.path)) {}
        #expect(watch != nil)
        #expect(Self.descriptors(at: directory.path) == 1)

        watch = nil

        #expect(Self.eventually { Self.descriptors(at: directory.path) == 0 })
    }

    @Test("Gives no watch for a file or for what is not there")
    func watchesOnlyDirectories() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("f")
        try Data().write(to: file)

        #expect(LocalDirectory().watch(try Self.path(file.path)) {} == nil)
        #expect(LocalDirectory().watch(try Self.path(directory.path + "/missing")) {} == nil)
        #expect(Self.descriptors(at: file.path) == 0)
    }
}
