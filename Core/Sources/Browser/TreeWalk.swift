// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// A path inside what a copy was given, as names already checked.
public struct RelativePath: Hashable, Sendable {
    public var components: [FileName]

    /// Creates a path from its names.
    public init(_ components: [FileName]) {
        self.components = components
    }

    /// Returns the path of a name inside this one.
    public func appending(_ name: FileName) -> RelativePath {
        RelativePath(components + [name])
    }
}

/// Why a walk leaves something out of a copy.
public enum SkipReason: Equatable, Sendable {
    /// A symbolic link inside a folder: it is never followed.
    case link
    /// A named pipe, a socket or a device.
    case special
    /// A file the Mac leaves on disks that are not its own (`.DS_Store`, `._*`): not uploaded.
    case excluded
    /// A name the app marks as suspicious: it does not make such names.
    case suspiciousName
    /// A name this Mac does not take: not UTF-8, or longer than 255 units of UTF-16.
    case notAllowedOnMac
    /// A folder below the deepest level a walk goes to.
    case tooDeep
    /// What could not be read, with why.
    case failed(OperationFailure)
}

/// What a walk gives, one at a time.
public enum WalkItem: Equatable, Sendable {
    /// A folder to make at the destination; what is inside it comes after it.
    case folder(RelativePath)
    /// A file to copy, with its row.
    case file(RelativePath, FileItem)
    /// Something left out, with why.
    case skipped(RelativePath, SkipReason)
}

/// Walks the folders a person chose, depth first, a part of a folder at a time.
///
/// It keeps no list of what is left: each level keeps its listing open and the part it read, so
/// what it holds grows with the depth, never with the size of a folder. A folder is entered only
/// once LSTAT also calls it a folder, so a link is never followed, even one a listing calls a folder;
/// a link chosen directly is followed once. Each call is one or a few requests, so a worker can do
/// other work between two calls.
public struct TreeWalk: Sendable {
    /// The deepest level a walk goes to; a folder below it is left out.
    public static let maxDepth = 64

    /// The most rows of this Mac it reads at once.
    static let partSize = 1_000

    /// Which way the copy goes, since each side refuses its own names.
    public enum Direction: Sendable {
        case download, upload
    }

    // One open folder: its listing, the part read and how much of it has been given.
    private struct Level: Sendable {
        let relative: RelativePath
        let cursor: ListingCursor
        var part: [FileItem] = []
        var position = 0
    }

    private let roots: [(name: FileName, kind: FileItem.Kind)]
    private let folder: FilePath
    private let direction: Direction
    private var nextRoot = 0
    private var levels: [Level] = []

    /// Creates a walk of the names chosen in a folder, with the kind each had in the listing.
    public init(roots: [(name: FileName, kind: FileItem.Kind)], in folder: FilePath, direction: Direction) {
        self.roots = roots
        self.folder = folder
        self.direction = direction
    }

    /// Returns what comes next, or `nil` once the walk has ended.
    ///
    /// - Throws: only `BrowseFailure.connectionLost`; anything else is a `.skipped(_, .failed)`.
    public mutating func next(on source: any DirectorySource) throws -> WalkItem? {
        while true {
            if let depth = levels.indices.last {
                if levels[depth].position < levels[depth].part.count {
                    let row = levels[depth].part[levels[depth].position]
                    levels[depth].position += 1
                    return try look(at: row, in: levels[depth].relative, on: source)
                }
                let level = levels[depth]
                let part: [FileItem]?
                do {
                    part = try source.readListing(level.cursor, upTo: Self.partSize)
                } catch {
                    source.closeListing(level.cursor)
                    levels.removeLast()
                    return .skipped(level.relative, .failed(try Self.failure(error)))
                }
                guard let part else {
                    source.closeListing(level.cursor)
                    levels.removeLast()
                    continue
                }
                levels[depth].part = part
                levels[depth].position = 0
                continue
            }
            guard nextRoot < roots.count else {
                return nil
            }
            let root = roots[nextRoot]
            nextRoot += 1
            return try start(root, on: source)
        }
    }

    /// Closes every listing the walk has open; it then gives nothing more.
    public mutating func giveUp(on source: any DirectorySource) {
        for level in levels.reversed() {
            source.closeListing(level.cursor)
        }
        levels = []
        nextRoot = roots.count
    }

    /// Leaves the folder it gave last, closing its listing, without giving what is inside it.
    ///
    /// It does nothing when that folder is not the deepest one it has open, the one it gave last.
    public mutating func leave(_ folder: RelativePath, on source: any DirectorySource) {
        guard let last = levels.last, last.relative == folder else {
            return
        }
        source.closeListing(last.cursor)
        levels.removeLast()
    }

    // Looks at a name chosen directly: a link is followed once, anything else is what LSTAT says.
    private mutating func start(_ root: (name: FileName, kind: FileItem.Kind), on source: any DirectorySource) throws -> WalkItem {
        let relative = RelativePath([root.name])
        if let reason = refusal(of: root.name) {
            return .skipped(relative, reason)
        }
        let path = folder.appending(root.name)
        guard root.kind == .link else {
            return try lookCloser(at: root.name, relative: relative, on: source)
        }
        let attributes: FileAttributes
        do {
            attributes = try source.targetAttributes(of: path)
        } catch {
            return .skipped(relative, .failed(try Self.failure(error)))
        }
        switch FileMode.kind(of: attributes.permissions) {
        case .directory:
            return try enter(relative, at: path, on: source)
        case .file:
            return .file(relative, FileItem(name: root.name, attributes: attributes))
        case .link, .other, .unknown:
            return .skipped(relative, .special)
        }
    }

    // Looks at a row of a listing.
    private mutating func look(at row: FileItem, in parent: RelativePath, on source: any DirectorySource) throws -> WalkItem {
        let relative = parent.appending(row.name)
        if let reason = refusal(of: row.name) {
            return .skipped(relative, reason)
        }
        switch row.kind {
        case .file:
            return .file(relative, row)
        case .link:
            return .skipped(relative, .link)
        case .other:
            return .skipped(relative, .special)
        case .directory, .unknown:
            return try lookCloser(at: row.name, relative: relative, on: source)
        }
    }

    // Asks LSTAT what a name is before entering it or giving it as a file.
    private mutating func lookCloser(at name: FileName, relative: RelativePath, on source: any DirectorySource) throws -> WalkItem {
        let path = path(of: relative)
        let attributes: FileAttributes
        do {
            attributes = try source.linkAttributes(of: path)
        } catch {
            return .skipped(relative, .failed(try Self.failure(error)))
        }
        switch FileMode.kind(of: attributes.permissions) {
        case .directory:
            return try enter(relative, at: path, on: source)
        case .file:
            return .file(relative, FileItem(name: name, attributes: attributes))
        case .link:
            return .skipped(relative, .link)
        case .other, .unknown:
            return .skipped(relative, .special)
        }
    }

    // Opens a folder and gives it; what is inside comes in the next calls.
    private mutating func enter(_ relative: RelativePath, at path: FilePath, on source: any DirectorySource) throws -> WalkItem {
        guard relative.components.count <= Self.maxDepth else {
            return .skipped(relative, .tooDeep)
        }
        let cursor: ListingCursor
        do {
            cursor = try source.openListing(path)
        } catch {
            return .skipped(relative, .failed(try Self.failure(error)))
        }
        levels.append(Level(relative: relative, cursor: cursor))
        return .folder(relative)
    }

    private func path(of relative: RelativePath) -> FilePath {
        relative.components.reduce(folder) { $0.appending($1) }
    }

    // Says why a name is left out: what each side refuses, and what the app marks.
    private func refusal(of name: FileName) -> SkipReason? {
        switch direction {
        case .upload:
            if name.bytes == Array(".DS_Store".utf8) || name.bytes.starts(with: Array("._".utf8)) {
                return .excluded
            }
        case .download:
            return MacName.refusal(of: name)
        }
        if DisplayName.text(for: name.bytes).isSuspicious {
            return .suspiciousName
        }
        return nil
    }

    // Explains an error of the source, or passes on a lost connection, which ends the walk.
    private static func failure(_ error: any Error) throws -> OperationFailure {
        let failure = OperationFailure(error)
        if failure == .browse(.connectionLost) {
            throw BrowseFailure.connectionLost
        }
        return failure
    }
}
