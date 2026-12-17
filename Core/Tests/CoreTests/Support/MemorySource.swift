// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Browser
@testable import Core

/// A directory source that keeps a tree of directories, files and links in memory, with switches to make it lie, fail, wait or never end.
///
/// It answers as an OpenSSH server would: refusals are `SFTPError.status` with the code a server
/// sends, and a broken conversation is whatever `failAfter(calls:with:)` was given.
final class MemorySource: DirectorySource, @unchecked Sendable {
    /// One thing the source was asked, in the order it was asked.
    enum Call: Equatable, Sendable {
        case list(FilePath)
        case linkAttributes(FilePath)
        case rename(FilePath, FileName)
        case makeDirectory(FilePath)
        case makeFile(FilePath)
        case removeFile(FilePath)
        case removeDirectory(FilePath)
        case setPermissions(UInt32, FilePath)
        case linkDestination(FilePath)
        case moveToTrash(FilePath)
        case device(FilePath)
        case linkTarget(FilePath)
        case openListing(FilePath)
        case readListing(FilePath)
        case closeListing(FilePath)
        case targetAttributes(FilePath)
        case removeFiles([FilePath])
    }

    private enum Node {
        case directory
        case file(mode: UInt32)
        case link(destination: [UInt8])
        /// A named pipe.
        case special
    }

    // What an open listing keeps: the directory it lists once links are followed, its names when it was opened, and how far it has read.
    private final class Reading {
        let directory: FilePath
        let names: [FileName]
        var position = 0

        init(directory: FilePath, names: [FileName]) {
            self.directory = directory
            self.names = names
        }
    }

    private struct Entry {
        var node: Node
        var order: Int
    }

    /// The most rows handed over at once.
    var batchSize = 1_000
    /// Lists links as directories, as a server that follows links in its listing would.
    var listsLinksAsDirectories = false
    /// Lists rows without their type, as a server that sends no permissions would.
    var listsWithoutTypes = false
    /// Paths whose removal the server refuses.
    var undeletable: Set<FilePath> = []
    /// Directories where nothing can be made or renamed into.
    var readOnly: Set<FilePath> = []
    /// Directories that cannot be listed.
    var unreadable: Set<FilePath> = []
    /// Directories that open but cannot be read a part at a time.
    var failsReading: Set<FilePath> = []
    /// Files that make another appear when they are removed, as someone writing in the directory meanwhile.
    var spawns: [FilePath: FilePath] = [:]
    /// Files the listings read a part at a time give, and that are not there for anything else.
    var ghosts: [FilePath] = []
    /// Says it removes, and keeps everything.
    var keepsDeleted = false
    /// Every directory holds a directory `d` and ten files, at any depth, without end.
    var endless = false
    /// Moves to a Trash instead of saying there is none.
    var hasTrash = false
    /// The disk of each path, 1 for those not given; `nil` cannot tell disks apart, as the server.
    var devices: [FilePath: UInt64]?
    /// Waits this long at the start of every call.
    var callDelay: TimeInterval = 0
    /// Keeps each call busy this long, by the clock: unlike a sleep, a busy Mac does not stretch it.
    var busyDelay: Duration = .zero
    /// Waits this long before each batch of a listing.
    var batchDelay: TimeInterval = 0
    /// Paths whose disk cannot be read.
    var unreadableDevices: Set<FilePath> = []
    /// Paths whose attributes come without permissions.
    var hidesPermissions: Set<FilePath> = []
    /// Gives the permissions of these paths without the bits of their kind, as a server may.
    var hidesTypes: Set<FilePath> = []
    /// Answers LSTAT of a link to a directory as a directory, as a server whose LSTAT follows links would.
    var statsLinksAsDirectories = false
    /// Paths on a disk without a Trash, when it has one.
    var noTrash: Set<FilePath> = []

    // Guards everything below, which the test sets on its thread and the worker reads on its own.
    private let lock = NSLock()
    private let root: FilePath
    private var entries: [FilePath: Entry] = [:]
    // The names in each directory, with the order they were added in.
    private var children: [FilePath: [FileName: Int]] = [:]
    private var nextOrder = 0
    private var deletedVirtual: Set<FilePath> = []
    private var calls: [Call] = []
    private var holds: [(call: Call, gate: Latch<Bool>)] = []
    private var failure: (after: Int, error: any Error & Sendable)?
    private var handed = 0
    private var openReadings = 0
    // How many links the tree has had: with none, a path needs no following.
    private var links = 0
    private var mostOpenReadings = 0

    /// Creates a source with an empty directory at the root given, which is also its home.
    init(root: FilePath = .root) {
        self.root = root
        entries[root] = Entry(node: .directory, order: 0)
        children[root] = [:]
    }

    private func locked<Result>(_ body: () throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Building the tree

    /// Adds a directory, and the directories above it that are missing.
    func addDirectory(_ text: String) {
        locked { add(Self.path(text), .directory) }
    }

    /// Adds a file with these permission bits, and the directories above it that are missing.
    func addFile(_ text: String, mode: UInt32 = 0o644) {
        locked { add(Self.path(text), .file(mode: mode & 0o7777)) }
    }

    /// Adds a link that points to this text, and the directories above it that are missing.
    func addLink(_ text: String, to destination: String) {
        locked { add(Self.path(text), .link(destination: Array(destination.utf8))) }
    }

    /// Adds a named pipe, and the directories above it that are missing.
    func addSpecial(_ text: String) {
        locked { add(Self.path(text), .special) }
    }

    /// How many rows the listings read a part at a time have handed over.
    var rowsHanded: Int {
        locked { handed }
    }

    /// How many listings read a part at a time are open.
    var openListings: Int {
        locked { openReadings }
    }

    /// The most listings read a part at a time that were open at once.
    var mostOpenListings: Int {
        locked { mostOpenReadings }
    }

    /// Makes every call after these many throw this error.
    func failAfter(calls count: Int, with error: any Error & Sendable) {
        locked { failure = (count, error) }
    }

    /// Holds every call like this one, once written down, until the gate opens, for 20 seconds at most: opened with
    /// `true` the call goes on, with `false` it fails as a broken conversation does.
    func hold(_ call: Call) -> Latch<Bool> {
        let gate = Latch<Bool>()
        locked { holds.append((call, gate)) }
        return gate
    }

    /// Takes away what is at this path, as another program would.
    func takeAway(_ text: String) {
        locked { remove(Self.path(text)) }
    }

    /// Tells whether something is at this path.
    func exists(_ text: String) -> Bool {
        locked { entries[Self.path(text)] != nil }
    }

    /// The permission bits of the file at this path.
    func mode(of text: String) -> UInt32? {
        locked {
            guard case .file(let mode) = entries[Self.path(text)]?.node else {
                return nil
            }
            return mode
        }
    }

    /// What the source was asked, in order.
    var log: [Call] {
        locked { calls }
    }

    /// How many calls it was asked of this kind.
    func count(where matches: (Call) -> Bool) -> Int {
        locked { calls.filter(matches).count }
    }

    static func path(_ text: String) -> FilePath {
        FilePath(absolute: Array(text.utf8))!
    }

    private func add(_ path: FilePath, _ node: Node) {
        // The directories above that are missing, from the highest down, without recursion: a tree can be thousands of levels deep.
        var missing: [FilePath] = []
        var above = path.parent
        while entries[above] == nil {
            missing.append(above)
            above = above.parent
        }
        for directory in missing.reversed() {
            addOne(directory, .directory)
        }
        addOne(path, node)
    }

    private func addOne(_ path: FilePath, _ node: Node) {
        guard let name = path.lastComponent else {
            return
        }
        if case .link = node {
            links += 1
        }
        nextOrder += 1
        entries[path] = Entry(node: node, order: nextOrder)
        children[path.parent, default: [:]][name] = nextOrder
        if case .directory = node {
            children[path] = children[path] ?? [:]
        }
    }

    // MARK: Asking

    // Writes the call down, waits for its gates, waits, and throws the error given once the calls run out.
    private func begin(_ call: Call) throws {
        let (delay, error, gates) = locked { () -> (TimeInterval, (any Error)?, [Latch<Bool>]) in
            calls.append(call)
            let gates = holds.filter { $0.call == call }.map(\.gate)
            if let failure, calls.count > failure.after {
                return (callDelay, failure.error, gates)
            }
            return (callDelay, nil, gates)
        }
        for gate in gates where gate.wait(until: Date().addingTimeInterval(20)) == false {
            throw BrowseFailure.connectionLost
        }
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
        let busy = locked { busyDelay }
        if busy > .zero {
            let end = ContinuousClock.now + busy
            while ContinuousClock.now < end {}
        }
        if let error {
            throw error
        }
    }

    private static func refusal(_ code: StatusCode, _ text: String) -> SFTPError {
        .status(code: code, message: Array(text.utf8))
    }

    private static func attributes(of node: Node, inListing: Bool, linksAsDirectories: Bool) -> FileAttributes {
        switch node {
        case .directory:
            return FileAttributes(size: 64, permissions: 0o040755)
        case .file(let mode):
            return FileAttributes(size: 0, permissions: 0o100000 | mode)
        case .link(let destination):
            let permissions: UInt32 = inListing && linksAsDirectories ? 0o040755 : 0o120777
            return FileAttributes(size: UInt64(destination.count), permissions: permissions)
        case .special:
            return FileAttributes(size: 0, permissions: 0o010644)
        }
    }

    // In an endless tree, a path is a directory if every name in it is `d`, and a file if only its last name is not.
    private func virtualNode(_ path: FilePath) -> Node? {
        guard endless, !deletedVirtual.contains(path) else {
            return nil
        }
        let names = path.bytes.split(separator: 0x2F).map(Array.init)
        guard names.dropLast().allSatisfy({ $0 == [0x64] }) else {
            return nil
        }
        if names.last == [0x64] || names.isEmpty {
            return .directory
        }
        return names.last.map { String(decoding: $0, as: UTF8.self) }.flatMap {
            $0.hasPrefix("f") && Int($0.dropFirst()).map { (0..<10).contains($0) } == true ? .file(mode: 0o644) : nil
        }
    }

    private func node(_ path: FilePath) -> Node? {
        entries[path]?.node ?? virtualNode(path)
    }

    // Follows the links on the way to the last name, as a system does; the last one only if asked.
    private func real(_ path: FilePath, followingLast: Bool) -> FilePath {
        guard links > 0 else {
            return path
        }
        let names = path.bytes.split(separator: 0x2F).map(Array.init)
        var current = FilePath.root
        for (index, bytes) in names.enumerated() {
            guard let name = FileName(bytes) else {
                return path
            }
            var next = current.appending(name)
            var hops = 0
            while index < names.count - 1 || followingLast, hops < 8,
                  case .link(let destination)? = entries[next]?.node, let target = FilePath(absolute: destination) {
                next = target
                hops += 1
            }
            current = next
        }
        return current
    }

    func home() throws -> FilePath {
        root
    }

    func resolve(typed text: String) throws -> FilePath {
        guard let path = FilePath(absolute: Array(text.utf8)) else {
            throw BrowseFailure.invalidPath
        }
        return path
    }

    func list(_ path: FilePath, onBatch: ([FileItem]) throws -> Void) throws {
        try begin(.list(path))
        // The names are taken now and the rows made a batch at a time, so a listing cut short costs little.
        let names: [FileName] = try locked {
            guard case .directory = node(path) else {
                throw Self.refusal(.noSuchFile, "No such file")
            }
            guard !unreadable.contains(path) else {
                throw Self.refusal(.permissionDenied, "Permission denied")
            }
            if endless {
                return (["d"] + (0..<10).map { "f\($0)" }).map { FileName(Array($0.utf8))! }
            }
            return (children[path] ?? [:]).sorted { $0.value < $1.value }.map(\.key)
        }
        let delay = locked { batchDelay }
        var start = 0
        while start < names.count {
            if delay > 0 {
                Thread.sleep(forTimeInterval: delay)
            }
            let rows: [FileItem] = locked {
                names[start..<min(start + batchSize, names.count)].compactMap { name in
                    node(path.appending(name)).map { FileItem(name: name, attributes: listed($0)) }
                }
            }
            if !rows.isEmpty {
                try onBatch(rows)
            }
            start += batchSize
        }
    }

    func openListing(_ path: FilePath) throws -> ListingCursor {
        try begin(.openListing(path))
        return try locked {
            let directory = real(path, followingLast: true)
            guard case .directory = node(directory) else {
                throw Self.refusal(.noSuchFile, "No such file")
            }
            guard !unreadable.contains(directory) else {
                throw Self.refusal(.permissionDenied, "Permission denied")
            }
            let names = endless
                ? (["d"] + (0..<10).map { "f\($0)" }).map { FileName(Array($0.utf8))! }
                : ghosts.filter { $0.parent == directory }.compactMap(\.lastComponent)
                    + (children[directory] ?? [:]).sorted { $0.value < $1.value }.map(\.key)
            openReadings += 1
            mostOpenReadings = max(mostOpenReadings, openReadings)
            return ListingCursor(path: path, state: .other(Reading(directory: directory, names: names)))
        }
    }

    func readListing(_ cursor: ListingCursor, upTo limit: Int) throws -> [FileItem]? {
        try begin(.readListing(cursor.path))
        guard case .other(let state) = cursor.state, let reading = state as? Reading else {
            throw Self.refusal(.failure, "Failure")
        }
        if locked({ failsReading.contains(reading.directory) }) {
            throw Self.refusal(.permissionDenied, "Permission denied")
        }
        let delay = locked { batchDelay }
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
        return locked {
            guard reading.position < reading.names.count else {
                return nil
            }
            let end = min(reading.position + min(limit, batchSize), reading.names.count)
            let rows = reading.names[reading.position..<end].compactMap { name in
                let path = reading.directory.appending(name)
                if ghosts.contains(path) {
                    return FileItem(name: name, attributes: listed(.file(mode: 0o644)))
                }
                return node(path).map { FileItem(name: name, attributes: listed($0)) }
            }
            reading.position = end
            handed += rows.count
            return rows
        }
    }

    func closeListing(_ cursor: ListingCursor) {
        locked {
            calls.append(.closeListing(cursor.path))
            if case .other = cursor.state {
                openReadings -= 1
            }
        }
        cursor.state = .closed
    }

    func targetAttributes(of path: FilePath) throws -> FileAttributes {
        try begin(.targetAttributes(path))
        return try locked {
            guard let found = node(real(path, followingLast: true)) else {
                throw Self.refusal(.noSuchFile, "No such file")
            }
            return Self.attributes(of: found, inListing: false, linksAsDirectories: false)
        }
    }

    private func listed(_ node: Node) -> FileAttributes {
        var attributes = Self.attributes(of: node, inListing: true, linksAsDirectories: listsLinksAsDirectories)
        if listsWithoutTypes {
            attributes.permissions = nil
        }
        return attributes
    }

    func linkTarget(of path: FilePath) throws -> FileItem.LinkTarget {
        try begin(.linkTarget(path))
        return locked {
            guard case .link(let destination) = node(path),
                  let target = FilePath(absolute: destination), let found = node(target) else {
                return .broken
            }
            if case .directory = found {
                return .directory
            }
            return .notDirectory
        }
    }

    func linkAttributes(of path: FilePath) throws -> FileAttributes {
        try begin(.linkAttributes(path))
        return try locked {
            guard let found = node(real(path, followingLast: false)) else {
                throw Self.refusal(.noSuchFile, "No such file")
            }
            var attributes = Self.attributes(of: found, inListing: false, linksAsDirectories: false)
            if hidesPermissions.contains(path) {
                attributes.permissions = nil
            }
            if statsLinksAsDirectories, case .link = found {
                attributes.permissions = 0o040755
            }
            if hidesTypes.contains(path) {
                attributes.permissions = attributes.permissions.map { $0 & 0o7777 }
            }
            return attributes
        }
    }

    func rename(_ path: FilePath, to name: FileName) throws {
        try begin(.rename(path, name))
        try locked {
            let target = path.parent.appending(name)
            guard let entry = entries[path] else {
                throw Self.refusal(.noSuchFile, "No such file")
            }
            guard !readOnly.contains(path.parent) else {
                throw Self.refusal(.permissionDenied, "Permission denied")
            }
            guard entries[target] == nil else {
                throw OperationFailure.alreadyExists
            }
            // Moves the entry and everything under it.
            let prefix = path.bytes + [0x2F]
            for (old, moved) in entries where old == path || old.bytes.starts(with: prefix) {
                let new = FilePath(absolute: target.bytes + old.bytes.dropFirst(path.bytes.count))!
                entries[old] = nil
                entries[new] = moved
                if let names = children.removeValue(forKey: old) {
                    children[new] = names
                }
            }
            entries[target] = entry
            let order = children[path.parent]?.removeValue(forKey: path.lastComponent!)
            children[path.parent, default: [:]][name] = order ?? entry.order
        }
    }

    func makeFile(_ path: FilePath) throws {
        try begin(.makeFile(path))
        try locked {
            guard node(path.parent) != nil else {
                throw Self.refusal(.noSuchFile, "No such file")
            }
            guard !readOnly.contains(path.parent) else {
                throw Self.refusal(.permissionDenied, "Permission denied")
            }
            guard node(path) == nil else {
                throw OperationFailure.alreadyExists
            }
            add(path, .file(mode: 0o644))
        }
    }

    func makeDirectory(_ path: FilePath) throws {
        try begin(.makeDirectory(path))
        try locked {
            guard node(path.parent) != nil else {
                throw Self.refusal(.noSuchFile, "No such file")
            }
            guard !readOnly.contains(path.parent) else {
                throw Self.refusal(.permissionDenied, "Permission denied")
            }
            guard node(path) == nil else {
                throw OperationFailure.alreadyExists
            }
            add(path, .directory)
        }
    }

    func removeFile(_ path: FilePath) throws {
        try begin(.removeFile(path))
        try locked { try removeLocked(path) }
    }

    func removeFiles(_ paths: [FilePath]) -> [Result<Void, any Error>] {
        do {
            try begin(.removeFiles(paths))
        } catch {
            return paths.map { _ in .failure(error) }
        }
        return locked {
            paths.map { path in Result { try removeLocked(path) } }
        }
    }

    // Removes what is not a directory, as REMOVE does, with the lock taken.
    private func removeLocked(_ path: FilePath) throws {
        guard let found = node(path) else {
            throw Self.refusal(.noSuchFile, "No such file")
        }
        if case .directory = found {
            throw Self.refusal(.permissionDenied, "Permission denied")
        }
        guard !undeletable.contains(path) else {
            throw Self.refusal(.permissionDenied, "Permission denied")
        }
        guard !keepsDeleted else {
            return
        }
        remove(path)
        if let late = spawns.removeValue(forKey: path) {
            add(late, .file(mode: 0o644))
        }
    }

    func removeDirectory(_ path: FilePath) throws {
        try begin(.removeDirectory(path))
        try locked {
            guard case .directory = node(path) else {
                throw Self.refusal(.noSuchFile, "No such file")
            }
            guard !undeletable.contains(path) else {
                throw Self.refusal(.permissionDenied, "Permission denied")
            }
            guard !endless, children[path]?.isEmpty ?? true else {
                throw Self.refusal(.failure, "Failure")
            }
            guard !keepsDeleted else {
                return
            }
            remove(path)
        }
    }

    private func remove(_ path: FilePath) {
        if entries.removeValue(forKey: path) == nil {
            deletedVirtual.insert(path)
        }
        children[path] = nil
        if let name = path.lastComponent {
            children[path.parent]?.removeValue(forKey: name)
        }
    }

    func setPermissions(_ bits: UInt32, of path: FilePath) throws {
        try begin(.setPermissions(bits, path))
        try locked {
            guard let entry = entries[path] else {
                throw Self.refusal(.noSuchFile, "No such file")
            }
            if case .file = entry.node {
                entries[path]?.node = .file(mode: bits & 0o7777)
            }
        }
    }

    func linkDestination(of path: FilePath) throws -> [UInt8] {
        try begin(.linkDestination(path))
        return try locked {
            guard case .link(let destination) = node(path) else {
                throw Self.refusal(.badMessage, "Bad message")
            }
            return destination
        }
    }

    func moveToTrash(_ path: FilePath) throws -> TrashOutcome {
        try begin(.moveToTrash(path))
        return try locked {
            guard !undeletable.contains(path) else {
                throw Self.refusal(.permissionDenied, "Permission denied")
            }
            guard entries[path] != nil else {
                throw BrowseFailure.notFound
            }
            guard hasTrash, !noTrash.contains(path) else {
                return .noTrash
            }
            remove(path)
            return .trashed
        }
    }

    func device(of path: FilePath) throws -> UInt64? {
        try begin(.device(path))
        return try locked {
            guard !unreadableDevices.contains(path) else {
                throw Self.refusal(.permissionDenied, "Permission denied")
            }
            return devices.map { $0[path] ?? 1 }
        }
    }
}
