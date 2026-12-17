// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// How the rows of a pane are sorted: what leads to a directory first, then by one column.
public struct FileOrder: Equatable, Sendable {
    /// What the rows are sorted by, with a name that can be kept and read back.
    public enum Column: String, CaseIterable, Sendable {
        case name, size, modified
        /// The permission bits of the mode, without its type.
        case permissions
    }

    public var column: Column
    public var ascending: Bool

    /// Creates an order by a column, ascending unless told otherwise.
    public init(column: Column = .name, ascending: Bool = true) {
        self.column = column
        self.ascending = ascending
    }

    /// Returns the rows sorted.
    ///
    /// Names are compared as the Finder compares them (`archivo2` before `archivo10`), and
    /// names that look the same by their bytes, so that the order never depends on the
    /// order the rows came in. A value the server did not send goes last, in both
    /// directions, and rows with the same value go by name.
    public func sorted(_ items: [FileItem]) -> [FileItem] {
        items.sorted(by: precedes)
    }

    /// Returns rows already in this order together with others, sorting only the others.
    ///
    /// Gives the same rows as sorting them all, with less work when the others are few.
    public func merging(_ sorted: [FileItem], with others: [FileItem]) -> [FileItem] {
        let others = self.sorted(others)
        if others.isEmpty {
            return sorted
        }
        if sorted.isEmpty {
            return others
        }
        var merged: [FileItem] = []
        merged.reserveCapacity(sorted.count + others.count)
        var first = sorted.startIndex
        var second = others.startIndex
        while first < sorted.endIndex, second < others.endIndex {
            if precedes(others[second], sorted[first]) {
                merged.append(others[second])
                second += 1
            } else {
                merged.append(sorted[first])
                first += 1
            }
        }
        merged += sorted[first...]
        merged += others[second...]
        return merged
    }

    private func precedes(_ first: FileItem, _ second: FileItem) -> Bool {
        if first.opensAsDirectory != second.opensAsDirectory {
            return first.opensAsDirectory
        }
        let order: ComparisonResult
        switch column {
        case .name:
            return Self.byName(first, second) == (ascending ? .orderedAscending : .orderedDescending)
        case .size:
            order = compare(first.size, second.size)
        case .modified:
            order = compare(first.modified, second.modified)
        case .permissions:
            order = compare(first.permissions.map { $0 & 0o7777 }, second.permissions.map { $0 & 0o7777 })
        }
        if order != .orderedSame {
            return order == .orderedAscending
        }
        return Self.byName(first, second) == .orderedAscending
    }

    // Compares two values in the direction of the order, with a missing one after any other.
    private func compare<Value: Comparable>(_ first: Value?, _ second: Value?) -> ComparisonResult {
        switch (first, second) {
        case (nil, nil):
            return .orderedSame
        case (nil, _):
            return .orderedDescending
        case (_, nil):
            return .orderedAscending
        case let (first?, second?):
            if first == second {
                return .orderedSame
            }
            return (first < second) == ascending ? .orderedAscending : .orderedDescending
        }
    }

    // Compares two names as the Finder does, and by their bytes when they look the same.
    private static func byName(_ first: FileItem, _ second: FileItem) -> ComparisonResult {
        let order = first.displayName.localizedStandardCompare(second.displayName)
        if order != .orderedSame {
            return order
        }
        if first.name.bytes == second.name.bytes {
            return .orderedSame
        }
        return first.name.bytes.lexicographicallyPrecedes(second.name.bytes) ? .orderedAscending : .orderedDescending
    }
}
