// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Deletes chosen files and directories, emptying each directory from the inside out, a few calls at a time.
///
/// A server only removes empty directories, so a full one is emptied first: its listing stays open
/// between rounds and is read a part at a time, and the files of each part go away a batch at a
/// time, with one call for the whole batch. A directory is read once; it is read again only if
/// removing it fails after a reading that deleted something, as when a name was missed or added
/// meanwhile, or if its listing was closed to make room. Nothing is entered that LSTAT does not call
/// a directory, because listing a directory follows a link: entering a link to `/var/www` would
/// delete what is in `/var/www`.
///
/// It is a value that goes into each job of the worker and comes out of it, so that other jobs,
/// such as navigating, run between two of its steps. Its memory is bounded however the tree is:
/// names kept for later take `pendingBytes` at most, each counted with `perNameCost`; no more than
/// `openListings` directories stay open; and a path longer than `pathBytes` is not entered. A tree
/// without end, or a server that says it deletes and does not, is stopped by whoever runs it, who
/// then gives the walk up so that it closes what it has open.
public struct DeletionWalk: Sendable {
    /// How much a walk keeps and how long each round takes.
    public struct Limits: Sendable {
        /// The most bytes of names kept at once: those found and not yet deleted, and those that could not be deleted.
        public var pendingBytes = 16 * 1_024 * 1_024
        /// The longest path of a directory that is entered.
        public var pathBytes = 16 * 1_024
        /// The most failures kept to be shown; all of them are counted.
        public var failuresKept = 20
        /// The time a round takes before it hands back, after one call at least.
        public var budget: TimeInterval = 0.1
        /// What keeping a name costs besides its bytes: the entry, its set and its row.
        public var perNameCost = 128
        /// The most directories kept open between rounds; those above are read again later.
        public var openListings = 64
        /// The most files removed with one call.
        public var removalBatch = 256

        public static let standard = Limits()
    }

    /// A path that could not be deleted, and why.
    public struct Failure: Equatable, Sendable {
        public let path: FilePath
        public let reason: OperationFailure
    }

    /// How many files and directories were deleted.
    public private(set) var deleted = 0

    /// The chosen paths that no longer exist, in the order they were chosen.
    public private(set) var removedItems: [FilePath] = []

    /// The first failures, `failuresKept` at most.
    public private(set) var failures: [Failure] = []

    /// How many failures there were in all.
    public private(set) var failureCount = 0

    /// The chosen path being deleted now, or `nil` before the first one and once the walk is over.
    public private(set) var current: FilePath?

    /// The most bytes of names kept at once so far, for the tests.
    private(set) var peakPendingBytes = 0

    /// Tells whether every chosen path has been dealt with.
    public var isFinished: Bool {
        nextItem == items.count && levels.isEmpty
    }

    /// The most rows read from a directory at once.
    static let partSize = 1_000

    // One row read and not dealt with yet.
    private struct Entry: Sendable {
        let name: FileName
        let kind: FileItem.Kind

        var mayBeDirectory: Bool {
            Self.mayBeDirectory(kind)
        }

        // Whether LSTAT is asked before deciding: a directory may be entered, and what the listing does not say is asked.
        static func mayBeDirectory(_ kind: FileItem.Kind) -> Bool {
            kind == .directory || kind == .unknown
        }
    }

    // A directory being emptied.
    private struct Level: Sendable {
        let path: FilePath
        let device: UInt64?
        let isChosen: Bool
        // Its listing, open between rounds, or `nil` when it is to be opened, from the start.
        var cursor: ListingCursor?
        // Rows of the part read, directories first: they are taken from the end, so files go first.
        var pending: [Entry] = []
        var pendingBytes = 0
        // Names that later readings leave out: those that could not be deleted, and those the
        // server listed but then said were not there.
        var failed: Set<FileName> = []
        var failedBytes = 0
        // Whether a name in it could not be deleted, which leaves it not empty.
        var hasFailed = false
        // Whether this reading deleted something or dealt with a directory inside.
        var progressed = false
    }

    private let items: [(path: FilePath, kind: FileItem.Kind)]
    private let directory: FilePath
    private let limits: Limits
    private var nextItem = 0
    private var levels: [Level] = []
    private var directoryDevice: UInt64??
    // The bytes of names every level keeps, with their fixed cost, kept up to date at each change:
    // adding them up at each step would cost the depth of the tree, which can be thousands of levels.
    private var keptBytes = 0

    /// Creates a walk that deletes these paths, all of them in this directory, whose kind is not known.
    public init(items: [FilePath], in directory: FilePath, limits: Limits = .standard) {
        self.init(items: items.map { ($0, .unknown) }, in: directory, limits: limits)
    }

    /// Creates a walk that deletes these paths, all of them in this directory, with the kind the listing gave them.
    ///
    /// The listing is believed when it says a path is not a directory: it is deleted as a file, and never entered.
    public init(items: [(path: FilePath, kind: FileItem.Kind)], in directory: FilePath, limits: Limits = .standard) {
        self.items = items
        self.directory = directory
        self.limits = limits
    }

    /// Runs steps until the budget is spent (at least one call), the walk ends or `stop` is set.
    ///
    /// - Throws: `OperationFailure.browse(.connectionLost)` only; any other error is a failure of one path, and the walk goes on.
    public mutating func advance(on source: any DirectorySource, stop: StopFlag) throws {
        let deadline = Date().addingTimeInterval(limits.budget)
        var stepped = false
        while !isFinished, !stop.isStopped, !stepped || Date() < deadline {
            try step(on: source)
            stepped = true
        }
        if isFinished {
            current = nil
        }
    }

    /// Closes every directory the walk has open; it then deletes nothing more.
    public mutating func giveUp(on source: any DirectorySource) {
        for level in levels.reversed() {
            if let cursor = level.cursor {
                source.closeListing(cursor)
            }
        }
        levels = []
        keptBytes = 0
        nextItem = items.count
        current = nil
    }

    // MARK: Steps

    // Does one thing: starts the next chosen paths, reads a part, deals with a directory, or removes a batch of files.
    private mutating func step(on source: any DirectorySource) throws {
        guard let top = levels.indices.last else {
            if directoryDevice == nil {
                // Not being able to read it only means it is unknown: a lost connection shows in the next call.
                directoryDevice = .some((try? source.device(of: directory)) ?? nil)
                return
            }
            try startNext(on: source)
            return
        }
        guard let last = levels[top].pending.last else {
            try read(top, on: source)
            return
        }
        guard last.mayBeDirectory else {
            var batch: [FilePath] = []
            while batch.count < limits.removalBatch, let entry = levels[top].pending.last, !entry.mayBeDirectory {
                levels[top].pending.removeLast()
                release(entry, from: top)
                batch.append(levels[top].path.appending(entry.name))
            }
            try removeFiles(batch, in: top, on: source)
            return
        }
        levels[top].pending.removeLast()
        release(last, from: top)
        let path = levels[top].path.appending(last.name)
        // The listing is not believed: some servers give the attributes of what a link points to.
        guard let attributes = try ask(path, in: top, { try source.linkAttributes(of: path) }) else {
            return
        }
        if FileMode.kind(of: attributes.permissions) == .directory {
            try enter(path, from: top, on: source)
        } else {
            try removeFiles([path], in: top, on: source)
        }
    }

    // Looks at the next chosen path, and deletes it or starts emptying it; chosen files go a batch at a time.
    private mutating func startNext(on source: any DirectorySource) throws {
        let item = items[nextItem]
        switch item.kind {
        case .directory, .unknown:
            nextItem += 1
            current = item.path
            guard let attributes = try ask(item.path, in: nil, { try source.linkAttributes(of: item.path) }) else {
                return
            }
            if FileMode.kind(of: attributes.permissions) == .directory {
                try enter(item.path, from: nil, on: source)
            } else {
                try removeFiles([item.path], in: nil, on: source)
            }
        case .file, .link, .other:
            var batch: [FilePath] = []
            while batch.count < limits.removalBatch, nextItem < items.count, !Entry.mayBeDirectory(items[nextItem].kind) {
                batch.append(items[nextItem].path)
                nextItem += 1
            }
            current = batch.last
            try removeFiles(batch, in: nil, on: source)
        }
    }

    // Starts emptying a directory, unless its path is too long or it is on another disk.
    private mutating func enter(_ path: FilePath, from parent: Int?, on source: any DirectorySource) throws {
        guard path.bytes.count <= limits.pathBytes else {
            fail(path, .tooDeep, in: parent)
            return
        }
        guard let device = try ask(path, in: parent, { try source.device(of: path) }) else {
            return
        }
        let parentDevice = parent.map { levels[$0].device } ?? directoryDevice ?? nil
        if let device, let parentDevice, device != parentDevice {
            fail(path, .otherDisk, in: parent)
            return
        }
        levels.append(Level(path: path, device: device, isChosen: parent == nil))
    }

    // Reads the next part of a directory, opening it if it is not open, and keeps the rows that fit.
    private mutating func read(_ index: Int, on source: any DirectorySource) throws {
        makeRoom(for: index, on: source)
        if levels[index].cursor == nil {
            closeListings(above: index, on: source)
            do {
                levels[index].cursor = try source.openListing(levels[index].path)
            } catch {
                let level = leaveLevel(on: source)
                try settle(level.path, error, in: levels.indices.last)
                return
            }
        }
        let room = limits.pendingBytes - keptBytes
        let part: [FileItem]?
        do {
            part = try source.readListing(levels[index].cursor!, upTo: min(Self.partSize, max(1, room / (limits.perNameCost + 1))))
        } catch {
            let level = leaveLevel(on: source)
            try settle(level.path, error, in: levels.indices.last)
            return
        }
        guard let part else {
            close(index, on: source)
            try finishReading(index, on: source)
            return
        }
        var found: [Entry] = []
        var bytes = 0
        var cut = false
        for row in part where !levels[index].failed.contains(row.name) {
            let cost = limits.perNameCost + row.name.bytes.count
            guard bytes + cost <= room else {
                cut = true
                break
            }
            found.append(Entry(name: row.name, kind: row.kind))
            bytes += cost
        }
        if cut {
            // What did not fit is read again later, from the start; what is done by then is gone.
            close(index, on: source)
            if found.isEmpty {
                // Not even one more name fits: the names that failed take the whole room.
                let level = leaveLevel(on: source)
                fail(level.path, .tooManyFailures, in: levels.indices.last)
                return
            }
        }
        levels[index].pending = found.filter(\.mayBeDirectory) + found.filter { !$0.mayBeDirectory }
        levels[index].pendingBytes = bytes
        keptBytes += bytes
        notePeak()
    }

    // Deals with a directory read to its end: removed if nothing in it failed, read again if removing it fails after a reading that deleted something.
    private mutating func finishReading(_ index: Int, on source: any DirectorySource) throws {
        let level = levels[index]
        guard !level.hasFailed else {
            leaveLevel(on: source)
            fail(level.path, .notEmptied, in: levels.indices.last)
            return
        }
        do {
            try source.removeDirectory(level.path)
        } catch {
            if level.progressed {
                // A name may have been missed while names were deleted, or added meanwhile: the next reading finds it.
                levels[index].progressed = false
                return
            }
            leaveLevel(on: source)
            try settle(level.path, error, in: levels.indices.last)
            return
        }
        leaveLevel(on: source)
        deleted += 1
        if level.isChosen {
            removedItems.append(level.path)
        }
    }

    // MARK: Deleting

    // Removes a batch of files with one call. The server answers in order, so once the connection is lost no later path went.
    private mutating func removeFiles(_ paths: [FilePath], in level: Int?, on source: any DirectorySource) throws {
        for (path, result) in zip(paths, source.removeFiles(paths)) {
            switch result {
            case .success:
                deleted += 1
                if let level {
                    levels[level].progressed = true
                } else {
                    removedItems.append(path)
                }
            case .failure(let error):
                try settle(path, error, in: level)
            }
        }
    }

    // MARK: Failures

    // Runs a call and returns its result, or `nil` after dealing with its error as a failure of the path.
    private mutating func ask<Result>(_ path: FilePath, in level: Int?, _ call: () throws -> Result) throws -> Result? {
        do {
            return try call()
        } catch {
            try settle(path, error, in: level)
            return nil
        }
    }

    // Deals with the error of a call about a path: a lost connection ends the walk, a path already
    // gone counts as done, and anything else is a failure of the path.
    private mutating func settle(_ path: FilePath, _ error: any Error, in level: Int?) throws {
        let reason = OperationFailure(error)
        switch reason {
        case .browse(.connectionLost):
            throw reason
        case .browse(.notFound):
            if let level {
                // Gone, or listed by a server that cannot find it: left out of the next readings,
                // or a server that keeps listing it would keep the walk going for ever.
                leaveOut(path, in: level)
            } else {
                removedItems.append(path)
            }
        default:
            fail(path, reason, in: level)
        }
    }

    // Writes a failure down and leaves its name out of the next readings of its directory.
    private mutating func fail(_ path: FilePath, _ reason: OperationFailure, in level: Int?) {
        failureCount += 1
        if failures.count < limits.failuresKept {
            failures.append(Failure(path: path, reason: reason))
        }
        guard let level else {
            return
        }
        levels[level].hasFailed = true
        leaveOut(path, in: level)
    }

    // Leaves the name of a path out of the next readings of its directory.
    private mutating func leaveOut(_ path: FilePath, in level: Int) {
        guard let name = path.lastComponent else {
            return
        }
        // The name was counted already, among the rows read or in the directory just left, and was taken off the count:
        // it is counted again, and a reading that then leaves no room for one more name gives the directory up.
        let cost = limits.perNameCost + name.bytes.count
        levels[level].failed.insert(name)
        levels[level].failedBytes += cost
        keptBytes += cost
        notePeak()
    }

    // MARK: Memory and open directories

    // Takes a row off the count once it is taken from the part read.
    private mutating func release(_ entry: Entry, from index: Int) {
        let cost = limits.perNameCost + entry.name.bytes.count
        levels[index].pendingBytes -= cost
        keptBytes -= cost
    }

    // Stops emptying the deepest directory: closes it, takes what it kept off the count and tells its parent.
    @discardableResult
    private mutating func leaveLevel(on source: any DirectorySource) -> Level {
        close(levels.indices.last!, on: source)
        let level = levels.removeLast()
        keptBytes -= level.pendingBytes + level.failedBytes
        if let parent = levels.indices.last {
            levels[parent].progressed = true
        }
        return level
    }

    // Closes the listing of a level; the rows it kept go too, and the next reading starts again.
    private mutating func close(_ index: Int, on source: any DirectorySource) {
        if let cursor = levels[index].cursor {
            source.closeListing(cursor)
            levels[index].cursor = nil
        }
        keptBytes -= levels[index].pendingBytes
        levels[index].pending = []
        levels[index].pendingBytes = 0
    }

    // Closes the listings of the levels above, the highest first, until a longest name fits: they are read again later.
    private mutating func makeRoom(for index: Int, on source: any DirectorySource) {
        for above in levels.indices where above < index
            && limits.pendingBytes - keptBytes < FileName.maxLength + limits.perNameCost && levels[above].cursor != nil {
            close(above, on: source)
        }
    }

    // Closes the listings of the levels above, the highest first, until one more may be opened.
    private mutating func closeListings(above index: Int, on source: any DirectorySource) {
        var open = levels.filter { $0.cursor != nil }.count
        for above in levels.indices where above < index && open >= limits.openListings && levels[above].cursor != nil {
            close(above, on: source)
            open -= 1
        }
    }

    private mutating func notePeak() {
        peakPendingBytes = max(peakPendingBytes, keptBytes)
    }
}
