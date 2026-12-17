// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Recent lines")
struct RecentLinesTests {
    private static func line(_ byte: UInt8, count: Int) -> [UInt8] {
        [UInt8](repeating: byte, count: count)
    }

    @Test("Keeps nothing before the first line")
    func startsEmpty() {
        #expect(RecentLines().lines == [])
    }

    @Test("Keeps the lines in the order they came")
    func keepsOrder() {
        var recent = RecentLines()

        recent.append([0x61])
        recent.append([])
        recent.append([0x62, 0x63])

        #expect(recent.lines == [[0x61], [], [0x62, 0x63]])
    }

    @Test("Keeps 64 KiB and drops the oldest line when one more byte comes")
    func dropsOldestLine() {
        var recent = RecentLines()
        recent.append(Self.line(0x61, count: 32 * 1024))
        recent.append(Self.line(0x62, count: 32 * 1024))
        #expect(recent.lines.count == 2)

        recent.append([0x63])

        #expect(recent.lines == [Self.line(0x62, count: 32 * 1024), [0x63]])
    }

    @Test("Drops as many old lines as the new one needs")
    func dropsSeveralLines() {
        var recent = RecentLines()
        for _ in 0..<3 {
            recent.append(Self.line(0x61, count: 20 * 1024))
        }

        recent.append(Self.line(0x62, count: 30 * 1024))

        #expect(recent.lines == [Self.line(0x61, count: 20 * 1024), Self.line(0x62, count: 30 * 1024)])
    }

    @Test("Keeps a line of 64 KiB by itself")
    func keepsLargestLine() {
        var recent = RecentLines()
        recent.append([0x61])

        recent.append(Self.line(0x62, count: 64 * 1024))

        #expect(recent.lines == [Self.line(0x62, count: 64 * 1024)])
    }

    @Test("Keeps the end of a line that does not fit by itself")
    func keepsEndOfLongerLine() {
        var recent = RecentLines()
        recent.append([0x61])

        recent.append([0x62] + Self.line(0x63, count: 64 * 1024 - 1) + [0x64])

        #expect(recent.lines == [Self.line(0x63, count: 64 * 1024 - 1) + [0x64]])
    }

    @Test("Counts an empty line as one byte, so that empty lines cannot pile up without end")
    func countsEmptyLines() {
        var recent = RecentLines()
        recent.append([0x61])
        for _ in 1..<(64 * 1024) {
            recent.append([])
        }
        #expect(recent.lines.count == 64 * 1024)
        #expect(recent.lines.first == [0x61])

        recent.append([])

        #expect(recent.lines.count == 64 * 1024)
        #expect(recent.lines.first == [])
    }

    @Test("Keeps the last 64 KiB however many lines come")
    func keepsLastLinesOfMany() {
        var recent = RecentLines()

        for number in 0..<100_000 {
            recent.append([UInt8(truncatingIfNeeded: number)])
        }

        let expected = ((100_000 - 64 * 1024)..<100_000).map { [UInt8(truncatingIfNeeded: $0)] }
        #expect(recent.lines == expected)
    }
}
