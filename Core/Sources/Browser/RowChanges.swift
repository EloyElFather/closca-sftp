// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// What a table has to do to go from the rows it shows to the rows it has to show.
///
/// Rows are told apart by their name. Rows that stay have to keep their order; otherwise,
/// or when a name is twice, or when more rows change than a limit, the table draws all again.
public enum RowChanges: Equatable, Sendable {
    /// Nothing changed.
    case none

    /// Rows to take away by where they were, to put in by where they are, and to draw again by where they are.
    case rows(removed: IndexSet, inserted: IndexSet, changed: IndexSet)

    /// Draw every row again.
    case all

    /// The most rows that change one by one before drawing all again is the better choice.
    public static let defaultLimit = 1_000

    /// Finds what changed between two lists of rows, in time that grows with their length.
    public init(from old: [FileItem], to new: [FileItem], limit: Int = defaultLimit) {
        if old == new {
            self = .none
            return
        }
        // At least that many rows came or went, so it is all of them without looking at each.
        guard abs(new.count - old.count) <= limit else {
            self = .all
            return
        }
        guard let oldPlaces = Self.places(of: old), let newPlaces = Self.places(of: new) else {
            self = .all
            return
        }
        var removed = IndexSet()
        var changed = IndexSet()
        var lastKept = -1
        for (place, item) in old.enumerated() {
            guard let newPlace = newPlaces[item.name] else {
                removed.insert(place)
                continue
            }
            guard newPlace > lastKept else {
                self = .all
                return
            }
            lastKept = newPlace
            if new[newPlace] != item {
                changed.insert(newPlace)
            }
        }
        var inserted = IndexSet()
        for (place, item) in new.enumerated() where oldPlaces[item.name] == nil {
            inserted.insert(place)
        }
        guard removed.count + inserted.count + changed.count <= limit else {
            self = .all
            return
        }
        self = .rows(removed: removed, inserted: inserted, changed: changed)
    }

    // The place of each name, or nil if a name is twice.
    private static func places(of items: [FileItem]) -> [FileName: Int]? {
        var places: [FileName: Int] = [:]
        places.reserveCapacity(items.count)
        for (place, item) in items.enumerated() {
            guard places.updateValue(place, forKey: item.name) == nil else {
                return nil
            }
        }
        return places
    }
}
