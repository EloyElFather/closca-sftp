// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Line splitter")
struct LineSplitterTests {
    private func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    @Test("Returns each complete line without its line feed")
    func returnsCompleteLines() {
        var splitter = LineSplitter()

        #expect(splitter.append(bytes("one\ntwo\n")) == [bytes("one"), bytes("two")])
        #expect(splitter.finish() == nil)
    }

    @Test("Keeps an unfinished line until the rest arrives")
    func keepsUnfinishedLine() {
        var splitter = LineSplitter()

        #expect(splitter.append(bytes("on")) == [])
        #expect(splitter.append(bytes("e\ntw")) == [bytes("one")])
        #expect(splitter.append(bytes("o\n")) == [bytes("two")])
    }

    @Test("Drops the carriage return before a line feed, and no other")
    func dropsCarriageReturn() {
        var splitter = LineSplitter()

        #expect(splitter.append(bytes("a\r\nb\rc\n\r\n")) == [bytes("a"), bytes("b\rc"), []])
    }

    @Test("Drops a carriage return that arrived before its line feed did")
    func dropsCarriageReturnAcrossChunks() {
        var splitter = LineSplitter()

        #expect(splitter.append(bytes("a\r")) == [])
        #expect(splitter.append(bytes("\n")) == [bytes("a")])
    }

    @Test("Returns an empty line as empty")
    func returnsEmptyLines() {
        var splitter = LineSplitter()

        #expect(splitter.append(bytes("\n\n")) == [[], []])
    }

    @Test("Hands over what is left at the end, once")
    func handsOverRest() {
        var splitter = LineSplitter()

        #expect(splitter.append(bytes("one\ntail")) == [bytes("one")])
        #expect(splitter.finish() == bytes("tail"))
        #expect(splitter.finish() == nil)
    }

    @Test("Cuts a line that goes over the limit")
    func cutsLongLine() {
        var splitter = LineSplitter(maxLineLength: 4)

        #expect(splitter.append(bytes("abcdefghij\n")) == [bytes("abcd"), bytes("efgh"), bytes("ij")])
    }

    @Test("Leaves whole a line as long as the limit")
    func keepsLineOfExactlyTheLimit() {
        var splitter = LineSplitter(maxLineLength: 4)

        #expect(splitter.append(bytes("abcd\nabc\r\nef\n")) == [bytes("abcd"), bytes("abc"), bytes("ef")])
    }

    @Test("Never holds more than the limit")
    func neverHoldsMoreThanLimit() {
        var splitter = LineSplitter(maxLineLength: 4)
        let megabyte = 1024 * 1024

        let pieces = splitter.append([UInt8](repeating: UInt8(ascii: "x"), count: megabyte))
        let rest = splitter.finish() ?? []

        #expect(pieces.allSatisfy { $0.count == 4 })
        #expect(rest.count <= 4)
        #expect(pieces.count * 4 + rest.count == megabyte)
    }

    @Test("Cuts at 64 KiB unless told otherwise")
    func defaultLimit() {
        var splitter = LineSplitter()

        let pieces = splitter.append([UInt8](repeating: UInt8(ascii: "x"), count: 64 * 1024 + 1))

        #expect(pieces.map(\.count) == [64 * 1024])
        #expect(splitter.finish()?.count == 1)
    }
}
