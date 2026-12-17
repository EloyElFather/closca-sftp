// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import Testing
@testable import Browser

struct RowChangesTests {
    private static func item(_ name: String, mode: UInt32 = 0o100644, size: UInt64? = nil) throws -> FileItem {
        let name = try #require(FileName(Array(name.utf8)))
        return FileItem(name: name, attributes: FileAttributes(size: size, permissions: mode))
    }

    private static func items(_ names: String...) throws -> [FileItem] {
        try names.map { try item($0) }
    }

    @Test("Finds nothing to do when the rows are the same")
    func findsNothing() throws {
        let rows = try Self.items("a", "b")

        #expect(RowChanges(from: rows, to: rows) == .none)
        #expect(RowChanges(from: [], to: []) == .none)
    }

    @Test("Inserts the rows that came, wherever the order puts them")
    func insertsRows() throws {
        let changes = RowChanges(from: try Self.items("a", "c"), to: try Self.items("a", "b", "c", "d"))

        #expect(changes == .rows(removed: [], inserted: [1, 3], changed: []))
    }

    @Test("Inserts every row into an empty table, and removes every row of one that empties")
    func fillsAndEmpties() throws {
        let rows = try Self.items("a", "b", "c")

        #expect(RowChanges(from: [], to: rows) == .rows(removed: [], inserted: [0, 1, 2], changed: []))
        #expect(RowChanges(from: rows, to: []) == .rows(removed: [0, 1, 2], inserted: [], changed: []))
    }

    @Test("Removes the rows that went, by where they were")
    func removesRows() throws {
        let changes = RowChanges(from: try Self.items("a", "b", "c", "d"), to: try Self.items("a", "c"))

        #expect(changes == .rows(removed: [1, 3], inserted: [], changed: []))
    }

    @Test("Draws again a row that changed in place, by where it is now")
    func changesRows() throws {
        let before = try Self.items("a", "b", "c")
        var after = before
        after[2] = try Self.item("c", size: 10)

        #expect(RowChanges(from: before, to: after) == .rows(removed: [], inserted: [], changed: [2]))
    }

    @Test("Draws again a link once it is known where it leads")
    func changesResolvedLink() throws {
        let before = [try Self.item("a"), try Self.item("l", mode: 0o120777)]
        var after = before
        after[1].linkTarget = .notDirectory

        #expect(RowChanges(from: before, to: after) == .rows(removed: [], inserted: [], changed: [1]))
    }

    @Test("Removes, inserts and draws again at once, each by its own place")
    func mixesChanges() throws {
        let before = try Self.items("a", "b", "c", "e")
        var after = try Self.items("a", "c", "d", "e", "f")
        after[3] = try Self.item("e", size: 1)

        #expect(RowChanges(from: before, to: after) == .rows(removed: [1], inserted: [2, 4], changed: [3]))
    }

    @Test("Draws everything again when the rows that stay are in another order")
    func reloadsReordered() throws {
        #expect(RowChanges(from: try Self.items("a", "b", "c"), to: try Self.items("c", "b", "a")) == .all)
        #expect(RowChanges(from: try Self.items("a", "b"), to: try Self.items("b", "x", "a")) == .all)
    }

    @Test("Draws everything again when a name is twice in the same rows")
    func reloadsDuplicates() throws {
        #expect(RowChanges(from: try Self.items("a", "a"), to: try Self.items("a", "a", "b")) == .all)
        #expect(RowChanges(from: try Self.items("a"), to: try Self.items("a", "b", "b")) == .all)
    }

    @Test("Draws everything again when more rows change than the limit")
    func reloadsMany() throws {
        let before = try Self.items("a")
        let after = try Self.items("a", "b", "c", "d")

        #expect(RowChanges(from: before, to: after, limit: 2) == .all)
        #expect(RowChanges(from: before, to: after, limit: 3) == .rows(removed: [], inserted: [1, 2, 3], changed: []))
    }

    @Test("Finds one new row among a hundred thousand, quickly")
    func findsQuickly() throws {
        let before = try (0..<100_000).map { try Self.item(String(format: "file %06d", $0 * 2)) }
        var after = before
        after.insert(try Self.item("file 000001"), at: 1)
        let start = Date()

        let changes = RowChanges(from: before, to: after)

        // Room for a busy Mac: comparing every row with every other would take minutes.
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(changes == .rows(removed: [], inserted: [1], changed: []))
    }
}
