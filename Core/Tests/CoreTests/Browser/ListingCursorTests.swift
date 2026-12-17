// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Reading a folder a part at a time", .timeLimit(.minutes(1)), .onOwnThreads)
struct ListingCursorTests {
    private static func folder(files count: Int, prefix: String = "f") throws -> URL {
        let folder = try Fixtures.folder("listing")
        for index in 0..<count {
            try Data().write(to: folder.appendingPathComponent("\(prefix)-\(index)"))
        }
        return folder
    }

    private static func path(_ url: URL) -> FilePath {
        FilePath(absolute: Array(url.path.utf8))!
    }

    // Counts the descriptors of this program open on a path, as the system writes it.
    private static func descriptors(at url: URL) -> Int {
        let real = url.resolvingSymlinksInPath().path
        var wanted = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard realpath(real, &wanted) != nil else {
            return 0
        }
        let target = text(wanted)
        var count = 0
        for descriptor in 0..<getdtablesize() {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if fcntl(descriptor, F_GETPATH, &buffer) != -1, text(buffer) == target {
                count += 1
            }
        }
        return count
    }

    private static func text(_ characters: [CChar]) -> String {
        String(decoding: characters.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    // Reads a listing to its end and returns its parts.
    private static func readAll(_ source: any DirectorySource, _ cursor: ListingCursor, upTo limit: Int = 1_000) throws -> [[FileItem]] {
        var parts: [[FileItem]] = []
        while let part = try source.readListing(cursor, upTo: limit) {
            parts.append(part)
        }
        return parts
    }

    private static func names(_ parts: [[FileItem]]) -> [String] {
        parts.flatMap { $0 }.map { String(decoding: $0.name.bytes, as: UTF8.self) }
    }

    // MARK: This Mac

    @Test("Reads a folder of this Mac in parts of at most the limit, every name once, then says it ended")
    func readsAFolderOfThisMac() throws {
        let folder = try Self.folder(files: 2_500)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = LocalDirectory()

        let cursor = try source.openListing(Self.path(folder))
        let parts = try Self.readAll(source, cursor)
        let after = try source.readListing(cursor, upTo: 1_000)
        source.closeListing(cursor)

        #expect(parts.map(\.count) == [1_000, 1_000, 500])
        #expect(Set(Self.names(parts)) == Set((0..<2_500).map { "f-\($0)" }))
        #expect(Self.names(parts).count == 2_500)
        #expect(after == nil)
        #expect(parts.flatMap { $0 }.allSatisfy { $0.kind == .file })
    }

    @Test("Keeps a folder of this Mac open until its listing is closed, and only then")
    func closesAFolderOfThisMac() throws {
        let folder = try Self.folder(files: 3)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = LocalDirectory()

        let cursor = try source.openListing(Self.path(folder))
        _ = try source.readListing(cursor, upTo: 1)
        let whileOpen = Self.descriptors(at: folder)
        source.closeListing(cursor)

        #expect(whileOpen == 1)
        #expect(Self.descriptors(at: folder) == 0)
    }

    @Test("Keeps two listings of this Mac open at once apart")
    func keepsTwoListingsOfThisMacApart() throws {
        let first = try Self.folder(files: 10, prefix: "a")
        let second = try Self.folder(files: 10, prefix: "b")
        defer { [first, second].forEach { try? FileManager.default.removeItem(at: $0) } }
        let source = LocalDirectory()

        let one = try source.openListing(Self.path(first))
        let two = try source.openListing(Self.path(second))
        var fromOne: [[FileItem]] = []
        var fromTwo: [[FileItem]] = []
        while true {
            let a = try source.readListing(one, upTo: 3)
            let b = try source.readListing(two, upTo: 3)
            guard a != nil || b != nil else {
                break
            }
            fromOne += a.map { [$0] } ?? []
            fromTwo += b.map { [$0] } ?? []
        }
        source.closeListing(one)
        source.closeListing(two)

        #expect(Set(Self.names(fromOne)) == Set((0..<10).map { "a-\($0)" }))
        #expect(Set(Self.names(fromTwo)) == Set((0..<10).map { "b-\($0)" }))
    }

    @Test("Refuses to open a listing of what is not a folder of this Mac")
    func refusesAFileOfThisMac() throws {
        let folder = try Self.folder(files: 1)
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(throws: POSIXError(.ENOTDIR)) {
            try LocalDirectory().openListing(Self.path(folder.appendingPathComponent("f-0")))
        }
    }

    // MARK: The server

    @Test("Reads a folder of the server one READDIR at a time, every name once, then says it ended")
    func readsAFolderOfTheServer() throws {
        let folder = try Self.folder(files: 2_500)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bench = try SFTPServerBench()
        let source = RemoteDirectory(session: bench.session)

        let cursor = try source.openListing(Self.path(folder))
        var calls = 0
        var parts: [[FileItem]] = []
        while true {
            let before = bench.recorder.sent.filter { $0.first == 12 }.count
            let part = try source.readListing(cursor, upTo: 1_000)
            calls += 1
            #expect(bench.recorder.sent.filter { $0.first == 12 }.count == before + 1)
            guard let part else {
                break
            }
            parts.append(part)
        }
        let afterTheEnd = try source.readListing(cursor, upTo: 1_000)
        source.closeListing(cursor)

        #expect(parts.count > 1)
        #expect(Self.names(parts).count == 2_500)
        #expect(Set(Self.names(parts)) == Set((0..<2_500).map { "f-\($0)" }))
        #expect(afterTheEnd == nil)
        #expect(bench.recorder.sent.filter { $0.first == 12 }.count == calls)
    }

    @Test("Closes the folder on the server when its listing is closed")
    func closesAFolderOfTheServer() throws {
        let folder = try Self.folder(files: 3)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bench = try SFTPServerBench()
        let source = RemoteDirectory(session: bench.session)

        let cursor = try source.openListing(Self.path(folder))
        _ = try source.readListing(cursor, upTo: 1_000)
        let whileOpen = bench.recorder.sent.filter { $0.first == 4 }.count
        source.closeListing(cursor)

        #expect(whileOpen == 0)
        #expect(bench.recorder.sent.filter { $0.first == 4 }.count == 1)
    }

    @Test("Keeps two listings of the server open at once apart")
    func keepsTwoListingsOfTheServerApart() throws {
        let first = try Self.folder(files: 250, prefix: "a")
        let second = try Self.folder(files: 250, prefix: "b")
        defer { [first, second].forEach { try? FileManager.default.removeItem(at: $0) } }
        let bench = try SFTPServerBench()
        let source = RemoteDirectory(session: bench.session)

        let one = try source.openListing(Self.path(first))
        let two = try source.openListing(Self.path(second))
        var fromOne: [[FileItem]] = []
        var fromTwo: [[FileItem]] = []
        while true {
            let a = try source.readListing(one, upTo: 1_000)
            let b = try source.readListing(two, upTo: 1_000)
            guard a != nil || b != nil else {
                break
            }
            fromOne += a.map { [$0] } ?? []
            fromTwo += b.map { [$0] } ?? []
        }
        source.closeListing(one)
        source.closeListing(two)

        #expect(Self.names(fromOne).count == 250 && Set(Self.names(fromOne)) == Set((0..<250).map { "a-\($0)" }))
        #expect(Self.names(fromTwo).count == 250 && Set(Self.names(fromTwo)) == Set((0..<250).map { "b-\($0)" }))
    }

    @Test("Refuses a . the server sends twice in a listing read a part at a time")
    func refusesARepeatedDot() throws {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: [])), at: "/srv/a")
        server.extraNames = [[0x2E]]
        server.listBatch = 2
        let source = RemoteDirectory(session: try SFTPSession(transport: server.transport()))
        let cursor = try source.openListing(FilePath(absolute: Array("/srv".utf8))!)

        #expect(throws: SFTPError.invalidFileName([0x2E])) {
            while try source.readListing(cursor, upTo: 1_000) != nil {}
        }
    }

    @Test("Refuses to open a listing of a folder the server does not have")
    func refusesAMissingFolderOfTheServer() throws {
        let bench = try SFTPServerBench()

        #expect(throws: SFTPError.self) {
            try RemoteDirectory(session: bench.session).openListing(FilePath(absolute: Array("/nonexistent-\(UUID().uuidString)".utf8))!)
        }
    }

    // MARK: Following links

    @Test("Gives the attributes of what a link leads to, on this Mac and on the server")
    func givesWhatALinkLeadsTo() throws {
        let folder = try Self.folder(files: 0)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("hello".utf8).write(to: folder.appendingPathComponent("target"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "target")
        let link = Self.path(folder.appendingPathComponent("link"))
        let bench = try SFTPServerBench()

        let local = try LocalDirectory().targetAttributes(of: link)
        let remote = try RemoteDirectory(session: bench.session).targetAttributes(of: link)

        #expect(local.size == 5 && local.permissions.map { $0 & 0o170000 } == 0o100000)
        #expect(remote.size == 5 && remote.permissions.map { $0 & 0o170000 } == 0o100000)
    }

    // MARK: The source of the tests

    @Test("Reads a folder of the memory source in parts of at most the limit, and counts what it handed over")
    func readsTheMemorySource() throws {
        let source = MemorySource()
        for index in 0..<2_500 {
            source.addFile("/d/f-\(index)")
        }

        let cursor = try source.openListing(MemorySource.path("/d"))
        let open = source.openListings
        let parts = try Self.readAll(source, cursor, upTo: 700)
        source.closeListing(cursor)

        #expect(parts.map(\.count) == [700, 700, 700, 400])
        #expect(source.rowsHanded == 2_500)
        #expect(open == 1 && source.openListings == 0)
    }
}
