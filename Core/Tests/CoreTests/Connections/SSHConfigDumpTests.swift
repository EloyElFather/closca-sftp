// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Output of ssh -G")
struct SSHConfigDumpTests {
    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func pairs(_ text: String) throws -> [Pair] {
        try SSHConfigDump.parse(bytes(text)).map { Pair(key: $0.key, value: $0.value) }
    }

    private struct Pair: Equatable {
        let key: String
        let value: [UInt8]

        init(key: String, value: [UInt8]) {
            self.key = key
            self.value = value
        }

        init(_ key: String, _ value: String) {
            self.init(key: key, value: Array(value.utf8))
        }
    }

    @Test("Reads a line as a key and its value")
    func readsLine() throws {
        #expect(try Self.pairs("hostname 192.168.1.10\n") == [Pair("hostname", "192.168.1.10")])
    }

    @Test("Keeps the spaces inside a value")
    func keepsSpaces() throws {
        #expect(try Self.pairs("identityfile /Users/a/my keys/id\n") == [Pair("identityfile", "/Users/a/my keys/id")])
    }

    @Test("Keeps every line of a key that repeats, in order")
    func keepsRepeatedKeys() throws {
        let text = "identityfile /a\nuser root\nidentityfile /b\nidentityfile /c\n"

        #expect(try Self.pairs(text) == [
            Pair("identityfile", "/a"), Pair("user", "root"), Pair("identityfile", "/b"), Pair("identityfile", "/c"),
        ])
    }

    @Test("Takes a line without a value as an empty value")
    func takesEmptyValue() throws {
        #expect(try Self.pairs("user\nport 22\n") == [Pair("user", ""), Pair("port", "22")])
    }

    @Test("Keeps a carriage return inside a value, for its rule to refuse")
    func keepsCarriageReturn() throws {
        #expect(try Self.pairs("user x\ry\n") == [Pair("user", "x\ry")])
    }

    @Test("Keeps bytes that are not UTF-8 as bytes")
    func keepsRawBytes() throws {
        let pairs = try SSHConfigDump.parse(Self.bytes("user ") + [0xFF, 0xC3] + Self.bytes("\n"))

        #expect(pairs.map(\.key) == ["user"])
        #expect(pairs.map(\.value) == [[0xFF, 0xC3]])
    }

    @Test("Takes keys in capitals and digits, as ssh writes canonicalizePermittedcnames")
    func takesMixedCaseKeys() throws {
        #expect(try Self.pairs("canonicalizePermittedcnames none\nmacs2 x\n") == [
            Pair("canonicalizePermittedcnames", "none"), Pair("macs2", "x"),
        ])
    }

    @Test("Reads the last line without a line break")
    func readsLastLineWithoutBreak() throws {
        #expect(try Self.pairs("user root\nport 22") == [Pair("user", "root"), Pair("port", "22")])
    }

    @Test("Refuses a key that is not only letters and digits", arguments: [
        "host-name x\n", "user\tx\n", " user x\n", "us;er x\n", "\n", "user x\n\nport 22\n", "üser x\n",
    ])
    func refusesBadKey(text: String) {
        #expect(throws: ResolveError.outputMalformed) {
            try SSHConfigDump.parse(Self.bytes(text))
        }
    }

    @Test("Refuses an empty output")
    func refusesEmpty() {
        #expect(throws: ResolveError.outputMalformed) {
            try SSHConfigDump.parse([])
        }
    }

    @Test("Refuses more than 256 KiB, and takes 256 KiB exactly")
    func refusesTooMuch() throws {
        let line = Self.bytes("user root\n")
        var exact = Array(repeating: line, count: SSHConfigDump.maxLength / line.count).flatMap { $0 }
        exact += Self.bytes("u") + Array(repeating: UInt8(ascii: "x"), count: SSHConfigDump.maxLength - exact.count - 1)
        #expect(exact.count == 256 * 1024)

        #expect(try SSHConfigDump.parse(exact).count == SSHConfigDump.maxLength / line.count + 1)
        #expect(throws: ResolveError.outputTooLarge) {
            try SSHConfigDump.parse(exact + [UInt8(ascii: "x")])
        }
    }
}
