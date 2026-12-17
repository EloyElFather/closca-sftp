// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import Testing
@testable import Browser

struct FileItemTests {
    private static func item(_ name: String, permissions: UInt32? = 0o100644) throws -> FileItem {
        let name = try #require(FileName(Array(name.utf8)))
        return FileItem(name: name, attributes: FileAttributes(permissions: permissions))
    }

    private static func marked(_ names: [String]) throws -> [String] {
        try FileItem.markingLookalikes(names.map { try item($0) })
            .filter { $0.warnings.contains(.looksLikeAnother) }
            .map(\.displayName)
    }

    @Test("Takes every field it is given from the attributes")
    func takesAttributes() throws {
        let name = try #require(FileName(Array("notas.txt".utf8)))
        let attributes = FileAttributes(
            size: 1234,
            owner: FileAttributes.Owner(userID: 501, groupID: 20),
            permissions: 0o100644,
            times: FileAttributes.Times(accessed: 10, modified: 20)
        )

        let item = FileItem(name: name, attributes: attributes)

        #expect(item.name == name)
        #expect(item.id == name)
        #expect(item.displayName == "notas.txt")
        #expect(item.kind == .file)
        #expect(item.linkTarget == nil)
        #expect(item.size == 1234)
        #expect(item.modified == 20)
        #expect(item.permissions == 0o100644)
        #expect(item.owner == FileAttributes.Owner(userID: 501, groupID: 20))
        #expect(item.warnings.isEmpty)
        #expect(!item.isHidden)
        #expect(!item.opensAsDirectory)
    }

    @Test("Takes a file the server says nothing about for one of unknown kind")
    func takesEmptyAttributes() throws {
        let item = try Self.item("a", permissions: nil)

        #expect(item.kind == .unknown)
        #expect(item.linkTarget == nil)
        #expect(item.size == nil)
        #expect(item.modified == nil)
        #expect(item.permissions == nil)
        #expect(item.owner == nil)
        #expect(!item.opensAsDirectory)
    }

    @Test("Opens a directory, and a link only once it is known to lead to one", arguments: [
        (0o040755, nil, true),
        (0o120777, FileItem.LinkTarget.unresolved, false),
        (0o120777, .directory, true),
        (0o120777, .notDirectory, false),
        (0o120777, .broken, false),
        (0o100644, nil, false),
        (0o060660, nil, false),
    ] as [(UInt32, FileItem.LinkTarget?, Bool)])
    func opensDirectories(permissions: UInt32, target: FileItem.LinkTarget?, opens: Bool) throws {
        var item = try Self.item("a", permissions: permissions)
        #expect(item.linkTarget == (permissions == 0o120777 ? .unresolved : nil))

        if let target {
            item.linkTarget = target
        }

        #expect(item.opensAsDirectory == opens)
    }

    @Test("Takes a name that starts with a dot for a hidden one", arguments: [
        (".bashrc", true),
        ("..a", true),
        ("a.b", false),
        ("a.", false),
    ])
    func tellsHidden(name: String, hidden: Bool) throws {
        #expect(try Self.item(name).isHidden == hidden)
    }

    @Test("Takes the extension from after the last dot that does not start the name", arguments: [
        ("photo.JPG", "JPG"),
        ("archive.tar.gz", "gz"),
        (".config.json", "json"),
        (".bashrc", nil),
        ("noext", nil),
        ("trailing.", nil),
        ("a.b\u{202E}c", nil),
        ("main.c++", "c++"),
        ("old.bak_1-2", "bak_1-2"),
        ("a.b c", nil),
        ("a.ñ", nil),
        ("a.b\u{301}", nil),
        ("a." + String(repeating: "x", count: 16), String(repeating: "x", count: 16)),
        ("a." + String(repeating: "x", count: 17), nil),
    ] as [(String, String?)])
    func takesExtension(name: String, fileExtension: String?) throws {
        #expect(try Self.item(name).fileExtension == fileExtension)
    }

    @Test("Writes the bytes of the name in hexadecimal, two digits each")
    func writesHexName() throws {
        #expect(try Self.item("a\u{1B}b\u{E9}").hexName == "61 1b 62 c3 a9")
    }

    @Test("Warns about a name with characters that are not what they look like")
    func warnsAboutSuspiciousName() throws {
        let item = try Self.item("exe\u{202E}gpj.")

        #expect(item.displayName == "exe\u{27E8}202E\u{27E9}gpj.")
        #expect(item.warnings == .suspiciousCharacters)
    }

    @Test("Marks every name of a directory that looks like another one", arguments: [
        (["ab", "a\u{200D}b"], ["ab", "a\u{200D}b"]),
        (["\u{E9}", "e\u{301}"], ["\u{E9}", "e\u{301}"]),
        (["a b", "a\u{00A0}b"], ["a b", "a\u{00A0}b"]),
        (["a b", "a\u{2800}b"], ["a b", "a\u{2800}b"]),
        (["a", "A"], []),
        (["a", "b", "c"], []),
        (["x", "ab", "a\u{200C}b", "a\u{200D}b"], ["ab", "a\u{200C}b", "a\u{200D}b"]),
        (["a\u{200B}b", "ab"], []),
        (["ab", "ab"], ["ab", "ab"]),
    ])
    func marksLookalikes(names: [String], marked: [String]) throws {
        #expect(try Self.marked(names) == marked)
    }

    @Test("Takes the mark away from a name that no longer looks like another one")
    func unmarksLookalikes() throws {
        let pair = FileItem.markingLookalikes([try Self.item("ab"), try Self.item("a\u{200D}b")])

        let alone = FileItem.markingLookalikes([pair[0]])

        #expect(pair[0].warnings == .looksLikeAnother)
        #expect(alone[0].warnings.isEmpty)
    }

    @Test("Keeps the other warning of a name it marks")
    func keepsOtherWarning() throws {
        let items = FileItem.markingLookalikes([try Self.item("a\u{00A0}b"), try Self.item("a b")])

        #expect(items[0].warnings == [.suspiciousCharacters, .looksLikeAnother])
        #expect(items[1].warnings == .looksLikeAnother)
    }

    @Test("Marks nothing in a hundred thousand different names, quickly")
    func marksQuickly() throws {
        let items = try (0..<100_000).map { try Self.item("file \($0).txt") }
        let start = Date()

        let marked = FileItem.markingLookalikes(items)

        // Room for a busy Mac: comparing every name with every other would take minutes.
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(!marked.contains { $0.warnings.contains(.looksLikeAnother) })
        #expect(marked.map(\.name) == items.map(\.name))
    }
}
