// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Testing
@testable import Browser

struct FilePathTests {
    private static func path(_ text: String) throws -> FilePath {
        try #require(FilePath(absolute: Array(text.utf8)))
    }

    private static func name(_ text: String) throws -> FileName {
        try #require(FileName(Array(text.utf8)))
    }

    @Test("Takes an absolute path, without repeated or trailing slashes", arguments: [
        ("/", "/"),
        ("/a", "/a"),
        ("/a/b", "/a/b"),
        ("/a/", "/a"),
        ("/a//b/", "/a/b"),
        ("//", "/"),
        ("///a///", "/a"),
        ("/a/../b", "/a/../b"),
        ("/./a", "/./a"),
        ("/a b/ñ", "/a b/ñ"),
    ])
    func takesAbsolutePath(text: String, normalized: String) throws {
        #expect(try Self.path(text).bytes == Array(normalized.utf8))
    }

    @Test("Refuses a path that is empty, relative or has a NUL byte", arguments: [
        [],
        Array("a/b".utf8),
        Array("~/a".utf8),
        [0x2F, 0x61, 0x00],
        [0x2F, 0x00, 0x2F],
    ] as [[UInt8]])
    func refusesPath(bytes: [UInt8]) {
        #expect(FilePath(absolute: bytes) == nil)
    }

    @Test("Goes up one directory, and no further than the root", arguments: [
        ("/a/b", "/a"),
        ("/a", "/"),
        ("/", "/"),
        ("/a/../b", "/a/.."),
    ])
    func goesUp(text: String, parent: String) throws {
        #expect(try Self.path(text).parent == Self.path(parent))
    }

    @Test("Joins a name to a directory with one slash", arguments: [
        ("/", "a", "/a"),
        ("/a", "b", "/a/b"),
        ("/a/b", ".c", "/a/b/.c"),
    ])
    func joinsName(directory: String, name: String, joined: String) throws {
        #expect(try Self.path(directory).appending(Self.name(name)) == Self.path(joined))
    }

    @Test("Gives the name of the last component, and none for the root or a dot", arguments: [
        ("/a/b", "b" as String?),
        ("/a", "a"),
        ("/", nil),
        ("/a/..", nil),
    ])
    func givesLastComponent(text: String, last: String?) throws {
        let expected = try last.map { try Self.name($0) }
        #expect(try Self.path(text).lastComponent == expected)
    }

    @Test("Tells the root apart")
    func tellsRoot() throws {
        #expect(FilePath.root.isRoot)
        #expect(FilePath.root == (try Self.path("/")))
        #expect(!(try Self.path("/a")).isRoot)
    }

    @Test("Shows a path as text that is safe to show")
    func showsPath() throws {
        let path = try #require(FilePath(absolute: Array("/a/exe\u{202E}gpj.".utf8) + [0x1B]))

        #expect(path.displayText == "/a/exe\u{27E8}202E\u{27E9}gpj.\u{241B}")
    }
}
