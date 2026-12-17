// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

private func relative(_ text: String) -> RelativePath {
    RelativePath(text.split(separator: "/").map { name(String($0)) })
}

@Suite("Destination index: what is already where a copy writes", .timeLimit(.minutes(1)), .onOwnThreads)
struct DestinationIndexTests {
    private static func opened(_ bench: SFTPServerBench) -> Int {
        bench.recorder.sent.filter { $0.first == 11 }.count
    }

    private static func linkStats(_ bench: SFTPServerBench) -> Int {
        bench.recorder.sent.filter { $0.first == 7 }.count
    }

    private static func path(_ url: URL) -> FilePath {
        FilePath(absolute: Array(url.path.utf8))!
    }

    private static func folder(files count: Int, prefix: String) throws -> URL {
        let folder = try Fixtures.folder("index")
        for index in 0..<count {
            try Data(count: index).write(to: folder.appendingPathComponent("\(prefix)-\(index)"))
        }
        return folder
    }

    // MARK: The server

    @Test("Lists each folder of the server once for many questions, with the kind, size, date and owner of each name")
    func listsEachFolderOnce() throws {
        let folder = try Self.folder(files: 300, prefix: "f")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try Data("x".utf8).write(to: folder.appendingPathComponent("sub/x"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "sub")
        try Fixtures.setModified(folder.appendingPathComponent("f-7"), 1_600_000_000)
        let bench = try SFTPServerBench()
        let index = DestinationIndex(remote: bench.session, at: Self.path(folder))

        let seven = try index.entry(name("f-7"), in: RelativePath([]))
        for number in 0..<300 {
            #expect(try index.entry(name("f-\(number)"), in: RelativePath([]))?.size == UInt64(number))
        }
        for number in 0..<50 {
            #expect(try index.entry(name("missing-\(number)"), in: RelativePath([])) == nil)
        }
        let sub = try index.entry(name("sub"), in: RelativePath([]))
        let link = try index.entry(name("link"), in: RelativePath([]))
        let x = try index.entry(name("x"), in: relative("sub"))

        #expect(seven == DestinationEntry(kind: .file, size: 7, modified: 1_600_000_000, owner: FileAttributes.Owner(userID: getuid(), groupID: getgid()), identity: nil))
        #expect(sub?.kind == .directory)
        #expect(link?.kind == .link)
        #expect(x?.size == 1)
        #expect(Self.opened(bench) == 2)
        #expect(Self.linkStats(bench) == 0)
    }

    @Test("Says nothing is in a folder the server does not have, asking only once")
    func answersForAMissingFolder() throws {
        let folder = try Self.folder(files: 1, prefix: "f")
        defer { try? FileManager.default.removeItem(at: folder) }
        let bench = try SFTPServerBench()
        let index = DestinationIndex(remote: bench.session, at: Self.path(folder))

        for number in 0..<20 {
            #expect(try index.entry(name("f-\(number)"), in: relative("not/there")) == nil)
        }

        #expect(Self.opened(bench) == 1)
        #expect(Self.linkStats(bench) == 0)
    }

    @Test("Asks LSTAT name by name in a folder of the server it may not list")
    func asksNameByNameWhereItMayNotList() throws {
        let folder = try Self.folder(files: 3, prefix: "f")
        defer {
            chmod(folder.path, 0o700)
            try? FileManager.default.removeItem(at: folder)
        }
        chmod(folder.path, 0o300)
        let bench = try SFTPServerBench()
        let index = DestinationIndex(remote: bench.session, at: Self.path(folder))

        #expect(try index.entry(name("f-2"), in: RelativePath([]))?.size == 2)
        #expect(try index.entry(name("f-9"), in: RelativePath([])) == nil)

        #expect(Self.opened(bench) == 1)
        #expect(Self.linkStats(bench) == 2)
    }

    @Test("Asks LSTAT name by name when the names of a folder would pass its limit, counting a fixed cost for each")
    func asksNameByNamePastTheLimit() throws {
        let folder = try Self.folder(files: 300, prefix: "f")
        defer { try? FileManager.default.removeItem(at: folder) }
        let bench = try SFTPServerBench()
        // The names of 200 files with their fixed cost fit; those of 300 do not, though their bytes alone would.
        let index = DestinationIndex(remote: bench.session, at: Self.path(folder), bytesLimit: 200 * (DestinationIndex.perNameCost + 5))

        for number in 0..<30 {
            #expect(try index.entry(name("f-\(number)"), in: RelativePath([]))?.size == UInt64(number))
        }
        #expect(try index.entry(name("missing"), in: RelativePath([])) == nil)

        #expect(Self.linkStats(bench) == 31)
        #expect(Self.opened(bench) == 1)
    }

    @Test("Forgets the folders it listed first to make room for another, and lists them again if asked")
    func forgetsTheOldestFolders() throws {
        let first = try Self.folder(files: 100, prefix: "a")
        let second = try Self.folder(files: 100, prefix: "b")
        defer { [first, second].forEach { try? FileManager.default.removeItem(at: $0) } }
        let bench = try SFTPServerBench()
        let index = DestinationIndex(remote: bench.session, at: FilePath.root, bytesLimit: 150 * (DestinationIndex.perNameCost + 5))
        let one = RelativePath(Self.path(first).bytes.split(separator: 0x2F).map { FileName(Array($0))! })
        let two = RelativePath(Self.path(second).bytes.split(separator: 0x2F).map { FileName(Array($0))! })

        #expect(try index.entry(name("a-1"), in: one)?.size == 1)
        #expect(try index.entry(name("b-2"), in: two)?.size == 2)
        #expect(try index.entry(name("a-3"), in: one)?.size == 3)
        #expect(try index.entry(name("a-4"), in: one)?.size == 4)

        #expect(Self.opened(bench) == 3)
        #expect(Self.linkStats(bench) == 0)
    }

    @Test("Asks LSTAT name by name in a folder whose listing has a name it cannot use or is refused halfway, and closes it", arguments: [false, true])
    func asksNameByNameWhenTheListingIsBad(refused: Bool) throws {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: [1, 2, 3])), at: "/srv/good")
        if refused {
            server.refusesReadingFolders = true
        } else {
            server.extraNames = [Array("a/b".utf8)]
        }
        let session = try SFTPSession(transport: server.transport())
        let index = DestinationIndex(remote: session, at: FilePath(absolute: Array("/srv".utf8))!)

        let good = try index.entry(name("good"), in: RelativePath([]))
        let missing = try index.entry(name("missing"), in: RelativePath([]))

        #expect(good?.size == 3)
        #expect(missing == nil)
        #expect(server.requests.filter { if case .linkStat = $0 { return true }; return false }.count == 2)
        #expect(server.openHandles == 0)
    }

    @Test("Closes each folder of the server it lists")
    func closesWhatItLists() throws {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: [1])), at: "/srv/one")
        let index = DestinationIndex(remote: try SFTPSession(transport: server.transport()), at: FilePath(absolute: Array("/srv".utf8))!)

        #expect(try index.entry(name("one"), in: RelativePath([]))?.size == 1)

        #expect(server.openHandles == 0)
    }

    @Test("Passes on a broken conversation")
    func passesOnABrokenConversation() throws {
        let session = try SFTPSession(transport: ScriptedTransport(replies: [versionReply]))
        let index = DestinationIndex(remote: session, at: FilePath.root)

        #expect(throws: (any Error).self) {
            try index.entry(name("x"), in: RelativePath([]))
        }
    }

    // MARK: This Mac

    @Test("Answers for this Mac inside the open folder, with the identity of each file, and nothing for what is not there")
    func answersForThisMac() throws {
        let folder = try Fixtures.folder("index")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("abc".utf8).write(to: folder.appendingPathComponent("a"))
        try Fixtures.setModified(folder.appendingPathComponent("a"), 1_600_000_000)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("s"), withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("s/b"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("l").path, withDestinationPath: "s")
        #expect(mkfifo(folder.appendingPathComponent("p").path, 0o600) == 0)
        let root = try LocalFolder(opening: Array(folder.path.utf8))
        let index = DestinationIndex(local: root)

        let a = try index.entry(name("a"), in: RelativePath([]))
        let b = try index.entry(name("b"), in: relative("s"))
        let l = try index.entry(name("l"), in: RelativePath([]))

        #expect(a == DestinationEntry(kind: .file, size: 3, modified: 1_600_000_000, owner: nil, identity: try root.entry(named: name("a"))?.identity))
        #expect(b?.kind == .file && b?.identity == Fixtures.identity(folder.appendingPathComponent("s/b")))
        #expect(l?.kind == .link)
        #expect(try index.entry(name("p"), in: RelativePath([]))?.kind == .other)
        #expect(try index.entry(name("s"), in: RelativePath([]))?.kind == .directory)
        #expect(try index.entry(name("x"), in: RelativePath([])) == nil)
        #expect(try index.entry(name("x"), in: relative("missing/deeper")) == nil)
        do {
            _ = try index.entry(name("b"), in: relative("l"))
            Issue.record("A folder of the destination was opened through a link")
        } catch let error as CopyError {
            #expect(error == .local(ELOOP) || error == .local(ENOTDIR))
        }
    }
}
