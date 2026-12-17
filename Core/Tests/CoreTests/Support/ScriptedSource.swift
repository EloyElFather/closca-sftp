// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Browser
@testable import Core

/// A directory source with prepared directories, waits and failures, that writes down what it was asked.
final class ScriptedSource: DirectorySource, @unchecked Sendable {
    /// One thing the source was asked, in the order it was asked.
    enum Call: Equatable, Sendable {
        case home
        case resolve(String)
        case list(FilePath)
        /// The one listing stopped taking rows.
        case cut(FilePath)
        case linkTarget(FilePath)
    }

    private struct Listing {
        var batches: [[FileItem]]
        var failure: BrowseFailure?
    }

    private struct Watcher {
        let number: Int
        let path: FilePath
        let onChange: @Sendable () -> Void
    }

    private struct Hold {
        let path: FilePath
        let batch: Int
        let gate: Latch<Bool>
        let reached = Latch<Bool>()
    }

    // Guards everything below, which the test sets on its thread and the worker reads on its own.
    private let lock = NSLock()
    private var homePath: FilePath
    private var homeFailure: BrowseFailure?
    private var listings: [FilePath: Listing] = [:]
    private var targets: [FilePath: Result<FileItem.LinkTarget, BrowseFailure>] = [:]
    private var resolutions: [String: Result<FilePath, BrowseFailure>] = [:]
    private var holds: [Hold] = []
    private var calls: [Call] = []
    private var watchers: [Watcher] = []
    private var watchesMade = 0
    private var spans: [(path: FilePath, start: Date, end: Date)] = []
    private var delays: (batch: TimeInterval, link: TimeInterval) = (0, 0)

    /// Creates a source whose home is the path given.
    init(home: FilePath) {
        homePath = home
    }

    private func locked<Result>(_ body: () throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Makes a directory with these rows, in one batch, or in none if there are no rows.
    func set(_ path: FilePath, _ items: [FileItem]) {
        set(path, batches: items.isEmpty ? [] : [items])
    }

    /// Makes a directory that hands over these batches and then ends, or fails if given a failure.
    func set(_ path: FilePath, batches: [[FileItem]], then failure: BrowseFailure? = nil) {
        locked { listings[path] = Listing(batches: batches, failure: failure) }
    }

    /// Makes a directory that cannot be opened.
    func fail(_ path: FilePath, with failure: BrowseFailure) {
        set(path, batches: [], then: failure)
    }

    /// Makes asking for the home directory fail.
    func failHome(with failure: BrowseFailure) {
        locked { homeFailure = failure }
    }

    /// Tells where the link at this path leads, or that asking fails.
    func setLinkTarget(_ path: FilePath, _ target: Result<FileItem.LinkTarget, BrowseFailure>) {
        locked { targets[path] = target }
    }

    /// Tells what typed text resolves to.
    func setResolution(_ text: String, _ result: Result<FilePath, BrowseFailure>) {
        locked { resolutions[text] = result }
    }

    /// Waits this long before each batch and each link.
    func setDelays(batch: TimeInterval = 0, link: TimeInterval = 0) {
        locked { delays = (batch, link) }
    }

    /// Holds the listing of a path before the batch of this index (the count of batches: before it ends) until the gate opens.
    func hold(_ path: FilePath, beforeBatch batch: Int) -> Latch<Bool> {
        let gate = Latch<Bool>()
        locked { holds.append(Hold(path: path, batch: batch, gate: gate)) }
        return gate
    }

    /// Waits, blocking, until a listing comes to this hold, for 20 seconds at most; tells whether it came.
    func waitUntilHeld(_ path: FilePath, beforeBatch batch: Int) -> Bool {
        guard let reached = locked({ holds.first { $0.path == path && $0.batch == batch }?.reached }) else {
            return false
        }
        return reached.wait(until: Date().addingTimeInterval(20)) ?? false
    }

    /// Tells whoever watches this directory that it changed, as the system would.
    func changed(_ path: FilePath) {
        let found = locked { watchers.filter { $0.path == path } }
        for watcher in found {
            watcher.onChange()
        }
    }

    /// When each listing of this path began and ended, in order, for those that ended.
    func listingSpans(of path: FilePath) -> [(start: Date, end: Date)] {
        locked { spans.filter { $0.path == path }.map { ($0.start, $0.end) } }
    }

    /// The directories watched, one for each watch that was not cancelled, in the order they were made.
    var watched: [FilePath] {
        locked { watchers.map(\.path) }
    }

    /// What the source was asked, in order.
    var log: [Call] {
        locked { calls }
    }

    /// How many times it was asked this.
    func count(of call: Call) -> Int {
        locked { calls.filter { $0 == call }.count }
    }

    /// How many links it was asked about.
    var linkCalls: Int {
        locked {
            calls.filter {
                if case .linkTarget = $0 { return true }
                return false
            }.count
        }
    }

    private func record(_ call: Call) {
        locked { calls.append(call) }
    }

    private func wait(_ path: FilePath, before batch: Int) {
        let found = locked { holds.filter { $0.path == path && $0.batch == batch } }
        for hold in found {
            hold.reached.set(true)
            _ = hold.gate.wait(until: Date().addingTimeInterval(20))
        }
    }

    func home() throws -> FilePath {
        record(.home)
        return try locked {
            if let homeFailure {
                throw homeFailure
            }
            return homePath
        }
    }

    func resolve(typed text: String) throws -> FilePath {
        record(.resolve(text))
        let result = locked { resolutions[text] }
        if let result {
            return try result.get()
        }
        guard let path = FilePath(absolute: Array(text.utf8)) else {
            throw BrowseFailure.invalidPath
        }
        return path
    }

    func list(_ path: FilePath, onBatch: ([FileItem]) throws -> Void) throws {
        record(.list(path))
        let start = Date()
        defer {
            let end = Date()
            locked { spans.append((path, start, end)) }
        }
        guard let listing = locked({ listings[path] }) else {
            throw BrowseFailure.notFound
        }
        let delay = locked { delays.batch }
        for (index, batch) in listing.batches.enumerated() {
            wait(path, before: index)
            if delay > 0 {
                Thread.sleep(forTimeInterval: delay)
            }
            do {
                try onBatch(batch)
            } catch {
                record(.cut(path))
                throw error
            }
        }
        wait(path, before: listing.batches.count)
        if let failure = listing.failure {
            throw failure
        }
    }

    func watch(_ path: FilePath, onChange: @escaping @Sendable () -> Void) -> FolderWatch? {
        let number = locked {
            watchesMade += 1
            watchers.append(Watcher(number: watchesMade, path: path, onChange: onChange))
            return watchesMade
        }
        return FolderWatch { [weak self] in
            self?.forget(number)
        }
    }

    private func forget(_ watch: Int) {
        locked { watchers.removeAll { $0.number == watch } }
    }

    func linkTarget(of path: FilePath) throws -> FileItem.LinkTarget {
        record(.linkTarget(path))
        let (target, delay) = locked { (targets[path], delays.link) }
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
        return try target?.get() ?? .broken
    }

    // The operations are not scripted: the pane tests that use this source never change files.
    private static let notScripted = BrowseFailure.other("not scripted")

    func linkAttributes(of path: FilePath) throws -> FileAttributes {
        throw Self.notScripted
    }

    func openListing(_ path: FilePath) throws -> ListingCursor {
        throw Self.notScripted
    }

    func readListing(_ cursor: ListingCursor, upTo limit: Int) throws -> [FileItem]? {
        throw Self.notScripted
    }

    func closeListing(_ cursor: ListingCursor) {}

    func targetAttributes(of path: FilePath) throws -> FileAttributes {
        throw Self.notScripted
    }

    func rename(_ path: FilePath, to name: FileName) throws {
        throw Self.notScripted
    }

    func makeDirectory(_ path: FilePath) throws {
        throw Self.notScripted
    }

    func makeFile(_ path: FilePath) throws {
        throw Self.notScripted
    }

    func removeFile(_ path: FilePath) throws {
        throw Self.notScripted
    }

    func removeDirectory(_ path: FilePath) throws {
        throw Self.notScripted
    }

    func setPermissions(_ bits: UInt32, of path: FilePath) throws {
        throw Self.notScripted
    }

    func linkDestination(of path: FilePath) throws -> [UInt8] {
        throw Self.notScripted
    }

    func moveToTrash(_ path: FilePath) throws -> TrashOutcome {
        throw Self.notScripted
    }

    func device(of path: FilePath) throws -> UInt64? {
        throw Self.notScripted
    }
}
