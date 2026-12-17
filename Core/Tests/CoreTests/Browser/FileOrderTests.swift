// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Testing
@testable import Browser

struct FileOrderTests {
    private static func item(
        _ name: String,
        permissions: UInt32? = 0o100644,
        size: UInt64? = nil,
        modified: UInt32? = nil,
        target: FileItem.LinkTarget? = nil
    ) throws -> FileItem {
        try item(bytes: Array(name.utf8), permissions: permissions, size: size, modified: modified, target: target)
    }

    private static func item(
        bytes: [UInt8],
        permissions: UInt32? = 0o100644,
        size: UInt64? = nil,
        modified: UInt32? = nil,
        target: FileItem.LinkTarget? = nil
    ) throws -> FileItem {
        let name = try #require(FileName(bytes))
        let times = modified.map { FileAttributes.Times(accessed: 0, modified: $0) }
        var item = FileItem(name: name, attributes: FileAttributes(size: size, permissions: permissions, times: times))
        if let target {
            item.linkTarget = target
        }
        return item
    }

    private static func names(_ items: [FileItem]) -> [String] {
        items.map(\.displayName)
    }

    private static func mixed() throws -> [FileItem] {
        [
            try item("archivo10"),
            try item("zeta", permissions: 0o040755),
            try item("b"),
            try item("archivo2"),
            try item("enlace", permissions: 0o120777, target: .directory),
            try item("roto", permissions: 0o120777, target: .broken),
            try item("B"),
            try item("alfa", permissions: 0o040755),
        ]
    }

    @Test("Puts directories first, then sorts names as the Finder does")
    func sortsByName() throws {
        let sorted = Self.names(FileOrder(column: .name, ascending: true).sorted(try Self.mixed()))

        #expect(Array(sorted.prefix(3)) == ["alfa", "enlace", "zeta"])
        let files = Array(sorted.dropFirst(3))
        #expect(files.count == 5)
        #expect(files.first == "archivo2")
        #expect(files.dropFirst().first == "archivo10")
        let upper = try #require(files.firstIndex(of: "B"))
        let lower = try #require(files.firstIndex(of: "b"))
        #expect(abs(upper - lower) == 1)
        #expect(files.last == "roto")
    }

    @Test("Keeps directories first when sorting backwards, and reverses each group")
    func sortsByNameBackwards() throws {
        let forward = Self.names(FileOrder(column: .name, ascending: true).sorted(try Self.mixed()))

        let backward = Self.names(FileOrder(column: .name, ascending: false).sorted(try Self.mixed()))

        #expect(Array(backward.prefix(3)) == forward.prefix(3).reversed())
        #expect(Array(backward.dropFirst(3)) == forward.dropFirst(3).reversed())
    }

    @Test("Sorts by size with the sizes it does not know last, both ways", arguments: [true, false])
    func sortsBySize(ascending: Bool) throws {
        let items = [
            try Self.item("c", size: 30),
            try Self.item("x"),
            try Self.item("a", size: 10),
            try Self.item("d", permissions: 0o040755),
            try Self.item("b", size: 20),
            try Self.item("y"),
        ]

        let sorted = Self.names(FileOrder(column: .size, ascending: ascending).sorted(items))

        #expect(sorted == (ascending ? ["d", "a", "b", "c", "x", "y"] : ["d", "c", "b", "a", "x", "y"]))
    }

    @Test("Sorts by date with the dates it does not know last, both ways", arguments: [true, false])
    func sortsByDate(ascending: Bool) throws {
        let items = [
            try Self.item("y"),
            try Self.item("new", modified: 300),
            try Self.item("old", modified: 100),
            try Self.item("x"),
            try Self.item("same b", modified: 200),
            try Self.item("same a", modified: 200),
        ]

        let sorted = Self.names(FileOrder(column: .modified, ascending: ascending).sorted(items))

        #expect(sorted == (ascending
            ? ["old", "same a", "same b", "new", "x", "y"]
            : ["new", "same a", "same b", "old", "x", "y"]))
    }

    @Test("Sorts by the permission bits, with the modes it does not know last", arguments: [true, false])
    func sortsByPermissions(ascending: Bool) throws {
        let items = [
            try Self.item("open", permissions: 0o100777),
            try Self.item("none", permissions: nil),
            try Self.item("private", permissions: 0o100600),
            try Self.item("link", permissions: 0o120644),
        ]

        let sorted = Self.names(FileOrder(column: .permissions, ascending: ascending).sorted(items))

        #expect(sorted == (ascending ? ["private", "link", "open", "none"] : ["open", "link", "private", "none"]))
    }

    @Test("Sorts names that look the same by their bytes, whatever order they come in")
    func sortsLookalikesByBytes() throws {
        let items = [
            try Self.item(bytes: [0x61, 0xFF]),
            try Self.item(bytes: [0x61, 0xFE]),
            try Self.item(bytes: [0x61, 0xC0]),
            try Self.item("a\u{FFFD}"),
        ]
        let order = FileOrder(column: .name, ascending: true)
        let expected = order.sorted(items).map(\.name.bytes)

        #expect(expected == expected.sorted { $0.lexicographicallyPrecedes($1) })
        for _ in 0..<100 {
            #expect(order.sorted(items.shuffled()).map(\.name.bytes) == expected)
        }
    }

    @Test("Keeps every item when sorting, in every order", arguments: [FileOrder.Column.name, .size, .modified, .permissions])
    func keepsItems(column: FileOrder.Column) throws {
        let items = try Self.mixed()
        for ascending in [true, false] {
            let sorted = FileOrder(column: column, ascending: ascending).sorted(items)

            #expect(Set(sorted.map(\.name)) == Set(items.map(\.name)))
            #expect(sorted.count == items.count)
        }
    }

    @Test("Merges new rows into sorted ones in the same order a whole sort gives", arguments: [
        FileOrder(column: .name, ascending: true),
        FileOrder(column: .name, ascending: false),
        FileOrder(column: .size, ascending: true),
        FileOrder(column: .size, ascending: false),
        FileOrder(column: .modified, ascending: true),
        FileOrder(column: .modified, ascending: false),
        FileOrder(column: .permissions, ascending: true),
        FileOrder(column: .permissions, ascending: false),
    ])
    func mergesInOrder(order: FileOrder) throws {
        var generator = SystemRandomNumberGenerator()
        let modes: [UInt32?] = [0o100644, 0o100600, 0o040755, 0o120777, nil]
        let rows = try (0..<400).map { number in
            try Self.item(
                "row \(number % 37) \(number)",
                permissions: modes[number % modes.count],
                size: number % 5 == 0 ? nil : UInt64(number % 11),
                modified: number % 7 == 0 ? nil : UInt32(number % 13),
                target: number % modes.count == 3 ? [.directory, .broken, .unresolved][number % 3] : nil
            )
        }
        for split in [0, 1, 150, 399, 400] {
            let shuffled = rows.shuffled(using: &generator)
            let sorted = order.sorted(Array(shuffled.prefix(split)))

            let merged = order.merging(sorted, with: Array(shuffled.dropFirst(split)))

            #expect(merged.map(\.name) == order.sorted(rows).map(\.name))
        }
    }

    @Test("Names each column with a word that can be kept and read back")
    func namesColumns() {
        #expect(FileOrder.Column.allCases.map(\.rawValue) == ["name", "size", "modified", "permissions"])
        #expect(FileOrder.Column.allCases.allSatisfy { FileOrder.Column(rawValue: $0.rawValue) == $0 })
        #expect(FileOrder.Column(rawValue: "owner") == nil)
    }
}
