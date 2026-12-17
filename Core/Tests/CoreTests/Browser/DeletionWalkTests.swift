// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Testing
@testable import Browser
@testable import Core

private func directoryAttributes() -> FileAttributes {
    FileAttributes(size: 64, permissions: 0o040755)
}

private func refusal(_ code: StatusCode) -> SFTPError {
    .status(code: code, message: Array("x".utf8))
}

// What a listing of the sources below keeps: whether it gave its one part.
private final class OnePart {
    var given = false
}

// Opens a listing that gives these rows once, then ends.
private func listing(_ path: FilePath) -> ListingCursor {
    ListingCursor(path: path, state: .other(OnePart()))
}

private func readOnce(_ cursor: ListingCursor, _ rows: [FileItem]) -> [FileItem]? {
    guard case .other(let state) = cursor.state, let part = state as? OnePart, !part.given else {
        return nil
    }
    part.given = true
    return rows
}

/// A tree with no end: every directory holds one directory `d`, and nothing can be deleted.
private final class DeepSource: DirectorySource, @unchecked Sendable {
    private let lock = NSLock()
    private var longest = 0

    /// The longest path listed so far, in bytes.
    var deepest: Int {
        lock.withLock { longest }
    }

    func home() throws -> FilePath { .root }
    func resolve(typed text: String) throws -> FilePath { .root }
    func list(_ path: FilePath, onBatch: ([FileItem]) throws -> Void) throws {
        lock.withLock { longest = max(longest, path.bytes.count) }
        try onBatch([FileItem(name: FileName(Array("d".utf8))!, attributes: directoryAttributes())])
    }
    func linkTarget(of path: FilePath) throws -> FileItem.LinkTarget { .directory }
    func linkAttributes(of path: FilePath) throws -> FileAttributes { directoryAttributes() }
    func rename(_ path: FilePath, to name: FileName) throws {}
    func makeDirectory(_ path: FilePath) throws {}
    func makeFile(_ path: FilePath) throws {}
    func removeFile(_ path: FilePath) throws { throw refusal(.permissionDenied) }
    func removeDirectory(_ path: FilePath) throws { throw refusal(.failure) }
    func setPermissions(_ bits: UInt32, of path: FilePath) throws {}
    func linkDestination(of path: FilePath) throws -> [UInt8] { [] }
    func moveToTrash(_ path: FilePath) throws -> TrashOutcome { .noTrash }
    func device(of path: FilePath) throws -> UInt64? { nil }
    func openListing(_ path: FilePath) throws -> ListingCursor {
        lock.withLock { longest = max(longest, path.bytes.count) }
        return listing(path)
    }
    func readListing(_ cursor: ListingCursor, upTo limit: Int) throws -> [FileItem]? {
        readOnce(cursor, [FileItem(name: FileName(Array("d".utf8))!, attributes: directoryAttributes())])
    }
    func closeListing(_ cursor: ListingCursor) {}
    func targetAttributes(of path: FilePath) throws -> FileAttributes { throw refusal(.operationUnsupported) }
}

/// A directory `/g` whose listing always holds a file `ghost` that the server then says is not there.
private final class GhostSource: DirectorySource, @unchecked Sendable {
    let directoryRemovable: Bool

    init(directoryRemovable: Bool) {
        self.directoryRemovable = directoryRemovable
    }

    func home() throws -> FilePath { .root }
    func resolve(typed text: String) throws -> FilePath { .root }
    func list(_ path: FilePath, onBatch: ([FileItem]) throws -> Void) throws {
        try onBatch([FileItem(name: FileName(Array("ghost".utf8))!, attributes: FileAttributes(size: 0, permissions: 0o100644))])
    }
    func linkTarget(of path: FilePath) throws -> FileItem.LinkTarget { .broken }
    func linkAttributes(of path: FilePath) throws -> FileAttributes {
        guard path.lastComponent == FileName(Array("g".utf8)) else {
            throw refusal(.noSuchFile)
        }
        return directoryAttributes()
    }
    func rename(_ path: FilePath, to name: FileName) throws {}
    func makeDirectory(_ path: FilePath) throws {}
    func makeFile(_ path: FilePath) throws {}
    func removeFile(_ path: FilePath) throws { throw refusal(.noSuchFile) }
    func removeDirectory(_ path: FilePath) throws {
        guard directoryRemovable else {
            throw refusal(.failure)
        }
    }
    func setPermissions(_ bits: UInt32, of path: FilePath) throws {}
    func linkDestination(of path: FilePath) throws -> [UInt8] { [] }
    func moveToTrash(_ path: FilePath) throws -> TrashOutcome { .noTrash }
    func device(of path: FilePath) throws -> UInt64? { nil }
    func openListing(_ path: FilePath) throws -> ListingCursor { listing(path) }
    func readListing(_ cursor: ListingCursor, upTo limit: Int) throws -> [FileItem]? {
        readOnce(cursor, [FileItem(name: FileName(Array("ghost".utf8))!, attributes: FileAttributes(size: 0, permissions: 0o100644))])
    }
    func closeListing(_ cursor: ListingCursor) {}
    func targetAttributes(of path: FilePath) throws -> FileAttributes { throw refusal(.operationUnsupported) }
}

@Suite("Deletion walk", .timeLimit(.minutes(1)), .onOwnThreads)
struct DeletionWalkTests {
    private static func path(_ text: String) -> FilePath {
        MemorySource.path(text)
    }

    /// Advances the walk until it ends, or fails the test after many rounds.
    @discardableResult
    private static func finish(_ walk: inout DeletionWalk, on source: any DirectorySource, rounds: Int = 100_000) throws -> Int {
        let stop = StopFlag()
        var count = 0
        while !walk.isFinished {
            count += 1
            guard count <= rounds else {
                Issue.record("The walk did not end after \(rounds) rounds")
                return count
            }
            try walk.advance(on: source, stop: stop)
        }
        return count
    }

    private static func walk(_ items: [String], in directory: String = "/", limits: DeletionWalk.Limits = .standard) -> DeletionWalk {
        DeletionWalk(items: items.map(path), in: path(directory), limits: limits)
    }

    @Test("Takes no longer for a round deep down a tree than near its top")
    func roundsStayShortDeepDown() throws {
        let source = DeepSource()
        var walk = DeletionWalk(items: [Self.path("/d")], in: .root, limits: DeletionWalk.Limits(budget: 0))
        let stop = StopFlag()
        var longest: Duration = .zero

        // Two thousand levels down: two bytes each.
        while source.deepest < 4_000 {
            let start = ContinuousClock.now
            try walk.advance(on: source, stop: stop)
            longest = max(longest, ContinuousClock.now - start)
        }

        #expect(longest < .milliseconds(300))
    }

    @Test("Leaves out a name the server lists but then says is not there, and ends", arguments: [false, true])
    func endsWithGhost(directoryRemovable: Bool) throws {
        let source = GhostSource(directoryRemovable: directoryRemovable)
        var walk = DeletionWalk(items: [Self.path("/g")], in: .root)

        try Self.finish(&walk, on: source, rounds: 100)

        #expect(walk.deleted == (directoryRemovable ? 1 : 0))
        #expect(walk.failureCount == (directoryRemovable ? 0 : 1))
    }

    @Test("Deletes a chosen row the listing calls a link as a link, even when LSTAT says directory")
    func deletesChosenLinkAsLink() throws {
        let source = MemorySource()
        source.addFile("/target/kept")
        source.addLink("/d/l", to: "/target")
        source.statsLinksAsDirectories = true
        var walk = DeletionWalk(items: [(Self.path("/d/l"), .link)], in: Self.path("/d"))

        try Self.finish(&walk, on: source)

        #expect(source.exists("/target/kept"))
        #expect(!source.exists("/d/l"))
        #expect(!source.log.contains(.openListing(Self.path("/d/l"))))
        #expect(walk.removedItems == [Self.path("/d/l")])
    }

    @Test("Counts a directory it cannot list as a failure, and ends")
    func countsUnlistableDirectory() throws {
        let source = MemorySource()
        source.addFile("/a/locked/x")
        source.addFile("/a/f")
        source.unreadable = [Self.path("/a/locked")]
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source, rounds: 1_000)

        #expect(walk.failures.contains(DeletionWalk.Failure(path: Self.path("/a/locked"), reason: .browse(.accessDenied))))
        #expect(source.exists("/a/locked/x"))
        #expect(!source.exists("/a/f"))
    }

    @Test("Says the connection is lost when listing the last directory finds it so")
    func losesConnectionListingLastDirectory() throws {
        let source = MemorySource()
        source.addDirectory("/a")
        var walk = Self.walk(["/a"])
        // The directory of the pane, then the attributes and the disk of /a: its listing is the fourth call.
        source.failAfter(calls: 3, with: SFTPError.connectionClosed)

        #expect(throws: OperationFailure.browse(.connectionLost)) {
            try Self.finish(&walk, on: source, rounds: 100)
        }
    }

    @Test("Lets go of what a directory kept once it is done with it, so the room does not shrink")
    func keepsRoomAcrossDirectories() throws {
        let source = MemorySource()
        var undeletable: Set<FilePath> = []
        for index in 0..<50 {
            let file = "/r/d\(index)/a-file-whose-name-is-rather-long"
            source.addFile(file)
            undeletable.insert(Self.path(file))
        }
        source.undeletable = undeletable
        var limits = DeletionWalk.Limits()
        limits.pendingBytes = 400
        limits.perNameCost = 0
        limits.failuresKept = 200
        var walk = Self.walk(["/r"], limits: limits)

        try Self.finish(&walk, on: source, rounds: 100_000)

        // Every directory is gone into and left not emptied; none is given up for want of room.
        #expect(!walk.failures.contains { $0.reason == .tooManyFailures })
        #expect(walk.failures.filter { $0.reason == .notEmptied }.count == 51)
    }

    @Test("Deletes a whole tree from the inside out, and counts what it deleted")
    func deletesTree() throws {
        let source = MemorySource()
        source.addFile("/a/f1")
        source.addFile("/a/sub/f2")
        source.addFile("/a/sub/deeper/f3")
        source.addFile("/b")
        var walk = Self.walk(["/a", "/b"])

        try Self.finish(&walk, on: source)

        #expect(walk.deleted == 7)
        #expect(walk.removedItems == [Self.path("/a"), Self.path("/b")])
        #expect(walk.failures.isEmpty)
        #expect(!source.exists("/a"))
        #expect(!source.exists("/b"))
        #expect(walk.current == nil)
    }

    @Test("Removes a link to a directory outside and leaves everything there")
    func neverEntersLink() throws {
        let source = MemorySource()
        source.addFile("/outside/kept")
        source.addLink("/a/link", to: "/outside")
        source.addFile("/a/f")
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source)

        #expect(!source.exists("/a"))
        #expect(source.exists("/outside/kept"))
        #expect(source.count { $0 == .openListing(Self.path("/a/link")) } == 0)
    }

    @Test("Removes a chosen link to a directory outside and leaves everything there")
    func removesChosenLink() throws {
        let source = MemorySource()
        source.addFile("/outside/kept")
        source.addLink("/a/link", to: "/outside")
        var walk = Self.walk(["/a/link"], in: "/a")

        try Self.finish(&walk, on: source)

        #expect(!source.exists("/a/link"))
        #expect(source.exists("/outside/kept"))
        #expect(walk.removedItems == [Self.path("/a/link")])
        #expect(source.count { $0 == .openListing(Self.path("/a/link")) } == 0)
    }

    @Test("Does not enter a link the listing calls a directory")
    func doesNotBelieveListing() throws {
        let source = MemorySource()
        source.addFile("/outside/kept")
        source.addLink("/a/link", to: "/outside")
        source.listsLinksAsDirectories = true
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source)

        #expect(!source.exists("/a"))
        #expect(source.exists("/outside/kept"))
        #expect(source.count { $0 == .openListing(Self.path("/a/link")) } == 0)
    }

    @Test("Asks what a row is when the listing does not say")
    func asksWhenListingDoesNotSay() throws {
        let source = MemorySource()
        source.addFile("/a/sub/f")
        source.addFile("/a/g")
        source.addLink("/a/link", to: "/outside")
        source.addFile("/outside/kept")
        source.listsWithoutTypes = true
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source)

        #expect(!source.exists("/a"))
        #expect(source.exists("/outside/kept"))
        #expect(source.count { $0 == .linkAttributes(Self.path("/a/g")) } == 1)
    }

    @Test("Deletes the rest when a file cannot be deleted, and says why the directories stay")
    func goesOnAfterFailure() throws {
        let source = MemorySource()
        source.addFile("/a/stuck")
        source.addFile("/a/f")
        source.addFile("/a/sub/g")
        source.undeletable = [Self.path("/a/stuck")]
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source)

        #expect(!source.exists("/a/f"))
        #expect(!source.exists("/a/sub"))
        #expect(source.exists("/a/stuck"))
        #expect(walk.failures == [
            DeletionWalk.Failure(path: Self.path("/a/stuck"), reason: .browse(.accessDenied)),
            DeletionWalk.Failure(path: Self.path("/a"), reason: .notEmptied),
        ])
        #expect(walk.removedItems.isEmpty)
        #expect(walk.deleted == 3)
    }

    @Test("Gets past more names that cannot be deleted than fit in one pass")
    func getsPastManyFailures() throws {
        let source = MemorySource()
        for index in 0..<50 {
            source.addFile(String(format: "/a/u%02d", index))
            source.undeletable.insert(Self.path(String(format: "/a/u%02d", index)))
        }
        for index in 0..<20 {
            source.addFile(String(format: "/a/x%02d", index))
        }
        var walk = Self.walk(["/a"], limits: DeletionWalk.Limits(pendingBytes: 200, perNameCost: 0))

        try Self.finish(&walk, on: source)

        #expect((0..<20).allSatisfy { !source.exists(String(format: "/a/x%02d", $0)) })
        #expect(walk.failureCount == 51)
        #expect(walk.peakPendingBytes <= 200)
    }

    @Test("Gives a deep directory room for its names under one with many pending")
    func givesDeepDirectoryRoom() throws {
        let source = MemorySource()
        for index in 1..<100 {
            source.addFile(String(format: "/a/s%03d/f", index))
        }
        // Rows are taken from the end of what was read: the deep directory, listed last, is emptied while the other 99 wait.
        source.addFile("/a/s000/d/d/d/d/f1")
        source.addFile("/a/s000/d/d/d/d/" + String(repeating: "n", count: 300))
        var walk = Self.walk(["/a"], limits: DeletionWalk.Limits(pendingBytes: 600, perNameCost: 0))

        try Self.finish(&walk, on: source)

        #expect(walk.failures.isEmpty)
        #expect(!source.exists("/a"))
        #expect(walk.peakPendingBytes <= 600)
    }

    @Test("Gives up a directory whose names that failed fill the room, and ends")
    func givesUpWhenFailuresFillRoom() throws {
        let source = MemorySource()
        for index in 0..<30 {
            source.addFile(String(format: "/a/u%02d", index))
            source.undeletable.insert(Self.path(String(format: "/a/u%02d", index)))
        }
        var walk = Self.walk(["/a"], limits: DeletionWalk.Limits(pendingBytes: 50, perNameCost: 0))

        try Self.finish(&walk, on: source)

        #expect(walk.failures.contains(DeletionWalk.Failure(path: Self.path("/a"), reason: .tooManyFailures)))
        #expect(walk.peakPendingBytes <= 50)
    }

    @Test("Cuts a long listing when its time is up")
    func cutsLongListing() throws {
        let source = MemorySource()
        source.batchSize = 10
        source.batchDelay = 0.01
        for index in 0..<10_000 {
            source.addFile("/a/f\(index)")
        }
        var walk = Self.walk(["/a"])
        let start = Date()

        for _ in 0..<4 {
            try walk.advance(on: source, stop: StopFlag())
        }

        // Four rounds of a tenth of a second, with room for a busy Mac: a pass that listed the whole
        // directory would take ten seconds.
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(walk.deleted > 0)
    }

    @Test("Keeps reading past names that failed, even when that takes longer than a round")
    func readsPastFailedNames() throws {
        let source = MemorySource()
        for index in 0..<100 {
            source.addFile(String(format: "/a/u%03d", index))
            source.undeletable.insert(Self.path(String(format: "/a/u%03d", index)))
        }
        for index in 0..<5 {
            source.addFile("/a/x\(index)")
        }
        source.batchSize = 10
        var walk = Self.walk(["/a"], limits: DeletionWalk.Limits(budget: 0.05))
        while walk.failureCount < 100 {
            try walk.advance(on: source, stop: StopFlag())
        }
        source.batchDelay = 0.02

        try Self.finish(&walk, on: source)

        #expect((0..<5).allSatisfy { !source.exists("/a/x\($0)") })
        #expect(walk.failures.allSatisfy { $0.reason != .tooManyFailures })
    }

    @Test("Stops a long round between two reads when told")
    func stopsALongRound() throws {
        let source = MemorySource()
        for index in 0..<500 {
            source.addFile(String(format: "/a/u%03d", index))
            source.undeletable.insert(Self.path(String(format: "/a/u%03d", index)))
        }
        source.batchSize = 1
        source.batchDelay = 0.02
        var walk = Self.walk(["/a"], limits: DeletionWalk.Limits(budget: 30))
        let stop = StopFlag()
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.1)
            stop.stop()
        }
        let start = Date()

        try walk.advance(on: source, stop: stop)

        // Stopped a tenth of a second in, with room for a busy Mac: reading every name would take ten seconds.
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(!walk.isFinished)
        #expect(walk.failures.allSatisfy { $0.reason != .tooManyFailures })
    }

    @Test("Keeps to the disk of the chosen directory when the disk of the folder cannot be read")
    func keepsToDiskOfChosenDirectory() throws {
        let source = MemorySource()
        source.addFile("/a/m/f")
        source.addFile("/a/x")
        source.devices = [Self.path("/a/m"): 2]
        source.unreadableDevices = [.root]
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source)

        #expect(source.exists("/a/m/f"))
        #expect(!source.exists("/a/x"))
        #expect(walk.failures.first == DeletionWalk.Failure(path: Self.path("/a/m"), reason: .otherDisk))
    }

    @Test("Never keeps more names than its limit, however big the directory")
    func boundsMemory() throws {
        let source = MemorySource()
        for index in 0..<50_000 {
            source.addFile("/big/file-\(index)")
        }
        var walk = Self.walk(["/big"], limits: DeletionWalk.Limits(pendingBytes: 64 * 1_024, perNameCost: 0))

        try Self.finish(&walk, on: source)

        #expect(!source.exists("/big"))
        #expect(walk.deleted == 50_001)
        #expect(walk.peakPendingBytes > 0)
        #expect(walk.peakPendingBytes <= 64 * 1_024)
    }

    @Test("Does not enter a directory whose path would be too long, and ends")
    func boundsDepth() throws {
        let source = MemorySource()
        source.addFile("/t" + String(repeating: "/d", count: 40) + "/f")
        var walk = Self.walk(["/t"], limits: DeletionWalk.Limits(pathBytes: 64))

        try Self.finish(&walk, on: source)

        #expect(walk.failures.first?.reason == .tooDeep)
        #expect(walk.failures.first.map { $0.path.bytes.count > 64 } == true)
        #expect(source.exists("/t"))
    }

    @Test("Stops an endless tree when told, with its memory bounded")
    func stopsEndlessTree() throws {
        let source = MemorySource()
        source.endless = true
        var walk = Self.walk(["/d"], limits: DeletionWalk.Limits(pendingBytes: 4 * 1_024, budget: 0, perNameCost: 0))
        let stop = StopFlag()

        for _ in 0..<2_000 {
            try walk.advance(on: source, stop: stop)
        }
        stop.stop()
        let calls = source.log.count
        try walk.advance(on: source, stop: stop)

        #expect(!walk.isFinished)
        #expect(source.log.count == calls)
        #expect(walk.deleted > 100)
        #expect(walk.peakPendingBytes <= 4 * 1_024)
    }

    @Test("Can be stopped when the server says it deletes and does not")
    func stopsServerThatKeeps() throws {
        let source = MemorySource()
        source.addFile("/k/a")
        source.addFile("/k/b")
        source.keepsDeleted = true
        var walk = Self.walk(["/k"], limits: DeletionWalk.Limits(budget: 0))
        let stop = StopFlag()

        for _ in 0..<500 {
            try walk.advance(on: source, stop: stop)
        }
        stop.stop()
        try walk.advance(on: source, stop: stop)

        #expect(!walk.isFinished)
        #expect(source.exists("/k/a"))
    }

    @Test("Keeps the first failures and counts all of them")
    func boundsFailures() throws {
        let source = MemorySource()
        for index in 0..<200 {
            source.addFile("/a/f\(index)")
            source.undeletable.insert(Self.path("/a/f\(index)"))
        }
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source)

        #expect(walk.failures.count == 20)
        #expect(walk.failureCount == 201)
    }

    @Test("Does not enter a directory on another disk")
    func staysOnItsDisk() throws {
        let source = MemorySource()
        source.addFile("/a/other/f")
        source.addFile("/a/x")
        source.devices = [Self.path("/a/other"): 2]
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source)

        #expect(source.exists("/a/other/f"))
        #expect(!source.exists("/a/x"))
        #expect(walk.failures.first == DeletionWalk.Failure(path: Self.path("/a/other"), reason: .otherDisk))
        #expect(source.count { $0 == .openListing(Self.path("/a/other")) } == 0)
    }

    @Test("Does not delete a chosen directory on another disk than the one it is in")
    func staysOnDiskOfDirectory() throws {
        let source = MemorySource()
        source.addFile("/mnt/f")
        source.devices = [Self.path("/mnt"): 2]
        var walk = Self.walk(["/mnt"])

        try Self.finish(&walk, on: source)

        #expect(source.exists("/mnt/f"))
        #expect(walk.failures == [DeletionWalk.Failure(path: Self.path("/mnt"), reason: .otherDisk)])
    }

    @Test("Stops when the connection is lost, and keeps the count of what it did")
    func stopsOnLostConnection() throws {
        let source = MemorySource()
        for index in 0..<300 {
            source.addFile("/a/f\(index)")
        }
        // The disk of the pane, the attributes and the disk of /a, its opening, its first part and a first batch.
        source.failAfter(calls: 6, with: SFTPError.connectionClosed)
        var walk = Self.walk(["/a"])

        #expect(throws: OperationFailure.browse(.connectionLost)) {
            try Self.finish(&walk, on: source)
        }
        #expect(walk.deleted > 0)
        #expect(walk.deleted < 300)
    }

    @Test("Hands back within its time, and asks the source at least once each time")
    func keepsToItsTime() throws {
        let quick = MemorySource()
        // Busy and not asleep: a busy Mac stretches a sleep of 2 ms far beyond a round, and then one call is all a round makes.
        quick.busyDelay = .milliseconds(2)
        for index in 0..<1_000 {
            quick.addFile("/a/f\(index)")
        }
        var walk = Self.walk(["/a"])
        let start = Date()

        try walk.advance(on: quick, stop: StopFlag())

        #expect(Date().timeIntervalSince(start) < 0.3)
        #expect(quick.log.count > 1)

        let slow = MemorySource()
        slow.callDelay = 0.2
        slow.addFile("/a/f")
        var slowWalk = Self.walk(["/a"])

        try slowWalk.advance(on: slow, stop: StopFlag())

        #expect(slow.log.count == 1)
    }

    @Test("Counts a chosen path that is already gone as deleted, without a failure")
    func countsGoneAsDeleted() throws {
        let source = MemorySource()
        var walk = Self.walk(["/gone"])

        try Self.finish(&walk, on: source)

        #expect(walk.removedItems == [Self.path("/gone")])
        #expect(walk.failures.isEmpty)
        #expect(walk.deleted == 0)
    }

    @Test("Lists a folder of names that cannot be deleted only once, and counts every failure")
    func listsAFolderOfFailuresOnce() throws {
        let source = MemorySource()
        for index in 0..<5_000 {
            source.addFile("/a/u\(index)")
            source.undeletable.insert(Self.path("/a/u\(index)"))
            source.addFile("/a/x\(index)")
        }
        var walk = Self.walk(["/a"], limits: DeletionWalk.Limits(failuresKept: 10_000))

        try Self.finish(&walk, on: source)

        #expect(source.count { $0 == .openListing(Self.path("/a")) } == 1)
        #expect(walk.failureCount == 5_001)
        #expect(walk.failures.last == DeletionWalk.Failure(path: Self.path("/a"), reason: .notEmptied))
        #expect((0..<5_000).allSatisfy { !source.exists("/a/x\($0)") })
        #expect(walk.deleted == 5_000)
    }

    @Test("Deletes the files of a folder, and the files chosen, a batch at a time")
    func deletesFilesInBatches() throws {
        let source = MemorySource()
        for index in 0..<600 {
            source.addFile("/a/f\(index)")
            source.addFile("/chosen/c\(index)")
        }
        source.addFile("/chosen/sub/g")
        var walk = DeletionWalk(
            items: [(Self.path("/a"), .directory)] + (0..<600).map { (Self.path("/chosen/c\($0)"), FileItem.Kind.file) }
                + [(Self.path("/chosen/sub"), .directory)],
            in: Self.path("/chosen")
        )

        try Self.finish(&walk, on: source)

        let batches = source.log.compactMap { if case .removeFiles(let paths) = $0 { return paths.count }; return nil }
        #expect(batches == [256, 256, 88, 256, 256, 88, 1])
        #expect(source.count { if case .removeFile = $0 { return true }; return false } == 0)
        #expect(walk.failures.isEmpty)
        #expect(walk.deleted == 1_203)
        #expect(walk.removedItems.count == 602)
        #expect(!source.exists("/a"))
        #expect(!source.exists("/chosen/sub"))
    }

    @Test("Counts a fixed cost for each name that failed, so a small room gives up after hundreds, not thousands")
    func countsAFixedCostPerName() throws {
        let source = MemorySource()
        for index in 0..<6_500 {
            let name = String(format: "/a/u%09d", index)
            source.addFile(name)
            source.undeletable.insert(Self.path(name))
        }
        var walk = Self.walk(["/a"], limits: DeletionWalk.Limits(pendingBytes: 64 * 1_024, failuresKept: 1_000))

        try Self.finish(&walk, on: source)

        #expect(walk.failures.contains(DeletionWalk.Failure(path: Self.path("/a"), reason: .tooManyFailures)))
        #expect((440...480).contains(walk.failureCount))
        #expect(walk.peakPendingBytes <= 64 * 1_024)
    }

    @Test("Keeps a bounded number of listings open, reads again the ones it closed, and deletes a tree of 2,000 levels")
    func boundsOpenListings() throws {
        let source = MemorySource()
        source.addFile("/t" + String(repeating: "/d", count: 2_000) + "/f")
        source.addFile("/t/g")
        var walk = Self.walk(["/t"], limits: DeletionWalk.Limits(budget: 0.05))
        let stop = StopFlag()
        var longest: Duration = .zero

        while !walk.isFinished {
            let start = ContinuousClock.now
            try walk.advance(on: source, stop: stop)
            longest = max(longest, ContinuousClock.now - start)
        }

        #expect(!source.exists("/t"))
        #expect(walk.failures.isEmpty)
        #expect(walk.deleted == 2_003)
        #expect(source.mostOpenListings <= 64)
        #expect(source.openListings == 0)
        #expect(longest < .milliseconds(300))
    }

    @Test("Reads a folder again when it is not empty after a read that deleted something, as when a name was missed")
    func readsAgainWhenNotEmpty() throws {
        let source = MemorySource()
        source.addFile("/a/f")
        source.spawns = [Self.path("/a/f"): Self.path("/a/late")]
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source)

        #expect(!source.exists("/a"))
        #expect(walk.failures.isEmpty)
        #expect(source.count { $0 == .openListing(Self.path("/a")) } == 2)
    }

    @Test("Does not go round for ever when names the server lists but cannot find fill the room")
    func endsWhenGhostsFillTheRoom() throws {
        let source = MemorySource()
        source.addDirectory("/a")
        source.ghosts = (0..<40).map { Self.path(String(format: "/a/g%02d", $0)) }
        var walk = Self.walk(["/a"], limits: DeletionWalk.Limits(pendingBytes: 90, perNameCost: 0))

        try Self.finish(&walk, on: source, rounds: 1_000)

        #expect(walk.isFinished)
    }

    @Test("Closes what it has open when given up, and then does nothing more")
    func doesNothingOnceGivenUp() throws {
        let source = MemorySource()
        source.addFile("/a/b/f")
        source.addFile("/c")
        var walk = Self.walk(["/a", "/c"], limits: DeletionWalk.Limits(budget: 0))
        while source.openListings < 2 {
            try walk.advance(on: source, stop: StopFlag())
        }
        let calls = source.log.count

        walk.giveUp(on: source)
        try walk.advance(on: source, stop: StopFlag())

        #expect(source.openListings == 0)
        #expect(walk.isFinished)
        #expect(walk.current == nil)
        #expect(source.log.filter { if case .closeListing = $0 { return false }; return true }.count == calls)
        #expect(source.exists("/c"))
    }

    @Test("Reads a folder again when something appeared in it while a folder inside was emptied")
    func readsAgainAfterAFolderInside() throws {
        let source = MemorySource()
        source.addFile("/a/s/f")
        source.spawns = [Self.path("/a/s/f"): Self.path("/a/late")]
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source)

        #expect(!source.exists("/a"))
        #expect(walk.failures.isEmpty)
        #expect(source.count { $0 == .openListing(Self.path("/a")) } == 2)
    }

    @Test("Says why a folder it emptied cannot be removed, and ends")
    func endsWhenAnEmptiedFolderStays() throws {
        let source = MemorySource()
        source.addFile("/a/f")
        source.undeletable = [Self.path("/a")]
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source, rounds: 100)

        #expect(walk.failures == [DeletionWalk.Failure(path: Self.path("/a"), reason: .browse(.accessDenied))])
        #expect(!source.exists("/a/f"))
        #expect(walk.deleted == 1)
    }

    @Test("Counts a folder that fails while it is read as a failure, closes it, and ends")
    func countsAFolderThatFailsWhileRead() throws {
        let source = MemorySource()
        source.addFile("/a/breaks/x")
        source.addFile("/a/f")
        source.failsReading = [Self.path("/a/breaks")]
        var walk = Self.walk(["/a"])

        try Self.finish(&walk, on: source, rounds: 1_000)

        #expect(walk.failures.contains(DeletionWalk.Failure(path: Self.path("/a/breaks"), reason: .browse(.accessDenied))))
        #expect(source.exists("/a/breaks/x"))
        #expect(!source.exists("/a/f"))
        #expect(source.openListings == 0)
    }

    @Test("Deletes a directory of this Mac with a link inside, and leaves what the link points to")
    func deletesLocalTreeWithLink() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("deletion-walk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        let real = try #require(realpath(made.path, nil))
        let directory = URL(fileURLWithPath: String(cString: real))
        free(real)
        defer { try? FileManager.default.removeItem(at: directory) }
        let victim = directory.appendingPathComponent("victim")
        let sibling = directory.appendingPathComponent("sibling")
        try FileManager.default.createDirectory(at: victim.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        try Data().write(to: sibling.appendingPathComponent("kept"))
        try Data().write(to: victim.appendingPathComponent("sub/f"))
        #expect(symlink("../sibling", victim.appendingPathComponent("link").path) == 0)
        let chosenLink = directory.appendingPathComponent("chosen-link")
        #expect(symlink("sibling", chosenLink.path) == 0)
        var walk = Self.walk([victim.path, chosenLink.path], in: directory.path)

        try Self.finish(&walk, on: LocalDirectory())

        #expect(!FileManager.default.fileExists(atPath: victim.path))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: chosenLink.path)) == nil)
        #expect(FileManager.default.fileExists(atPath: sibling.appendingPathComponent("kept").path))
        #expect(walk.failures.isEmpty)
    }

    @Test("Deletes a directory of the real sftp-server with a link inside, and leaves what the link points to")
    func deletesRemoteTreeWithLink() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deletion-walk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let victim = directory.appendingPathComponent("victim")
        let sibling = directory.appendingPathComponent("sibling")
        try FileManager.default.createDirectory(at: victim.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        try Data().write(to: sibling.appendingPathComponent("kept"))
        try Data().write(to: victim.appendingPathComponent("sub/f"))
        #expect(symlink("../sibling", victim.appendingPathComponent("link").path) == 0)
        let transport = try ProcessTransport(executableURL: URL(fileURLWithPath: "/usr/libexec/sftp-server"))
        endIfStuck(transport.process)
        let session = try SFTPSession(transport: transport)
        defer { session.close() }
        var walk = Self.walk([victim.path], in: directory.path)

        try Self.finish(&walk, on: RemoteDirectory(session: session))

        #expect(!FileManager.default.fileExists(atPath: victim.path))
        #expect(FileManager.default.fileExists(atPath: sibling.appendingPathComponent("kept").path))
        #expect(walk.failures.isEmpty)
    }
}
