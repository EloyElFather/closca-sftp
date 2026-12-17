// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Test("Accepts names that stay inside their directory", arguments: [
    Array("notes.txt".utf8),
    Array(".hidden".utf8),
    Array("...".utf8),
    Array("a..b".utf8),
    Array("with space".utf8),
    Array("back\\slash".utf8),
    Array("año".utf8),
    [0xFF, 0xFE, 0x41],
] as [[UInt8]])
func acceptsSafeFileNames(bytes: [UInt8]) {
    #expect(FileName(bytes)?.bytes == bytes)
}

@Test("Refuses names that are empty, point elsewhere or hide a separator", arguments: [
    [],
    [0x2E],
    [0x2E, 0x2E],
    [0x2F],
    Array("a/b".utf8),
    Array("../etc/passwd".utf8),
    Array("/etc/passwd".utf8),
    Array("trailing/".utf8),
    [0x00],
    [0x61, 0x00, 0x62],
] as [[UInt8]])
func refusesUnsafeFileNames(bytes: [UInt8]) {
    #expect(FileName(bytes) == nil)
}

@Test("Accepts a name of 1,024 bytes and refuses a longer one")
func boundsFileNameLength() {
    #expect(FileName.maxLength == 1_024)
    #expect(FileName([UInt8](repeating: 0x61, count: 1_024)) != nil)
    #expect(FileName([UInt8](repeating: 0x61, count: 1_025)) == nil)
}

@Test("Takes names with the same bytes as one name, and names with other bytes as another, in a set too")
func comparesFileNamesByBytes() throws {
    let first = try #require(FileName(Array("notes.txt".utf8)))
    let same = try #require(FileName(Array("notes.txt".utf8)))
    let other = try #require(FileName(Array("notes.txT".utf8)))

    #expect(first == same)
    #expect(first != other)
    #expect(Set([first, same, other]) == [first, other])
    #expect([first: 1][same] == 1)
    #expect([first: 1][other] == nil)
}
