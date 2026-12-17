// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser

@Suite("Log buffer")
struct LogBufferTests {
    @Test("Keeps the last 5,000 lines")
    func keepsLastLines() {
        var log = LogBuffer()

        for number in 0..<6_000 {
            log.append("line \(number)", from: .ssh)
        }

        #expect(log.lines.count == 5_000)
        #expect(log.lines.first?.text == "line 1000")
        #expect(log.lines.last?.text == "line 5999")
    }

    @Test("Keeps as many lines and bytes as it is told to")
    func keepsWhatItIsTold() {
        var log = LogBuffer(maxLines: 3, maxBytes: 10)

        for number in 0..<5 {
            log.append("l\(number)", from: .ssh)
        }
        #expect(log.lines.map(\.text) == ["l2", "l3", "l4"])

        log.append("123456789", from: .ssh)
        #expect(log.lines.map(\.text) == ["123456789"])

        log.append("abcdefghijkl", from: .ssh)
        #expect(log.lines.map(\.text) == ["cdefghijkl"])
    }

    @Test("Keeps 1 MiB of text at most, the last of it")
    func keepsLastMebibyte() {
        var log = LogBuffer()
        let long = String(repeating: "x", count: 64 * 1024)

        for number in 0..<20 {
            log.append("\(number % 10)" + long, from: .ssh)
        }

        #expect(log.lines.reduce(0) { $0 + $1.text.utf8.count } <= LogBuffer.maxBytes)
        #expect(log.lines.count == 15)
        #expect(log.lines.last?.text.first == "9")
    }

    @Test("Keeps the end of a line longer than 1 MiB, whole characters only")
    func keepsEndOfHugeLine() {
        var log = LogBuffer()
        log.append("old", from: .event)

        log.append("ñ" + String(repeating: "é", count: 1 << 20) + "end", from: .ssh)

        #expect(log.lines.count == 1)
        let text = log.lines[0].text
        #expect(text.utf8.count <= LogBuffer.maxBytes)
        #expect(text.utf8.count > LogBuffer.maxBytes - 4)
        #expect(text.hasSuffix("end"))
        #expect(!text.contains("\u{FFFD}"))
    }

    @Test("Counts an empty line as one byte, so that empty lines without end cannot grow it without end")
    func countsEmptyLines() {
        var log = LogBuffer()

        for _ in 0..<LogBuffer.maxLines {
            log.append("", from: .ssh)
        }
        log.append(String(repeating: "y", count: LogBuffer.maxBytes - 4_000), from: .ssh)

        #expect(log.lines.count == 4_001)
    }

    @Test("Leaves out the oldest lines when the lines of another log no longer fit")
    func trimsWhenAddingLog() {
        var log = LogBuffer()
        for number in 0..<LogBuffer.maxLines {
            log.append("line \(number)", from: .ssh)
        }
        var more = LogBuffer()
        for number in 0..<10 {
            more.append("more \(number)", from: .ssh)
        }

        log.append(contentsOf: more)

        #expect(log.lines.count == LogBuffer.maxLines)
        #expect(log.lines.first?.text == "line 10")
        #expect(log.lines.last?.text == "more 9")
    }

    @Test("Never gives two lines the same number, also after leaving lines out")
    func numbersLinesOnce() {
        var log = LogBuffer()

        for number in 0..<6_000 {
            log.append("\(number)", from: number.isMultiple(of: 2) ? .ssh : .event)
        }
        var more = LogBuffer()
        more.append("a", from: .command)
        more.append("b", from: .ssh)
        log.append(contentsOf: more)

        let numbers = log.lines.map(\.id)
        #expect(Set(numbers).count == numbers.count)
        #expect(numbers == numbers.sorted())
        #expect(log.lines.suffix(2).map(\.text) == ["a", "b"])
        #expect(log.lines.suffix(2).map(\.source) == [.command, .ssh])
    }
}
