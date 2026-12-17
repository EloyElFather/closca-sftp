// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Test("Shows plain text as it is")
func displaysPlainText() {
    #expect(String(displaying: Array("notes.txt".utf8)) == "notes.txt")
}

@Test("Shows text outside ASCII as it is")
func displaysUnicodeText() {
    #expect(String(displaying: [0x61, 0xC3, 0xB1, 0x6F, 0x20, 0xF0, 0x9F, 0x93, 0x81]) == "año 📁")
}

@Test("Shows bytes that are not valid UTF-8 as the replacement character")
func displaysInvalidUTF8() {
    #expect(String(displaying: [0x61, 0xFF, 0x62]) == "a\u{FFFD}b")
}

@Test("Shows an escape sequence as symbols instead of sending it to the terminal")
func displaysEscapeSequence() {
    #expect(String(displaying: [0x1B, 0x5B, 0x33, 0x31, 0x6D, 0x78]) == "\u{241B}[31mx")
}

@Test("Shows each control character as its symbol", arguments: [
    (0x00, "\u{2400}"),
    (0x07, "\u{2407}"),
    (0x08, "\u{2408}"),
    (0x0A, "\u{240A}"),
    (0x0D, "\u{240D}"),
    (0x1F, "\u{241F}"),
    (0x7F, "\u{2421}"),
] as [(UInt8, String)])
func displaysControlCharacters(byte: UInt8, expected: String) {
    #expect(String(displaying: [0x61, byte, 0x62]) == "a" + expected + "b")
}

@Test("Shows the control characters above ASCII as the replacement character")
func displaysHighControlCharacters() {
    #expect(String(displaying: [0x61, 0xC2, 0x85, 0xC2, 0x9B, 0x62]) == "a\u{FFFD}\u{FFFD}b")
}

@Test("Leaves the first character after the control range alone")
func displaysNonBreakingSpace() {
    #expect(String(displaying: [0xC2, 0xA0]) == "\u{00A0}")
}

@Test(
    "Lets no control character through",
    arguments: Array(0x00...0x1F) + [0x7F] + Array(0x80...0x9F) as [UInt32]
)
func letsNoControlCharacterThrough(value: UInt32) throws {
    let scalar = try #require(Unicode.Scalar(value))

    let text = String(displaying: Array(String(Character(scalar)).utf8))

    #expect(text.unicodeScalars.count == 1)
    #expect(text.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control })
}

@Test("Splits text into lines, each one safe to show", arguments: [
    ("a\nb", ["a", "b"]),
    ("a\n", ["a"]),
    ("a\n\nb\n\n", ["a", "", "b", ""]),
    ("\n", [""]),
    ("", []),
    ("\u{1B}[2Jx", ["\u{241B}[2Jx"]),
    ("a\r\nb", ["a\u{240D}", "b"]),
] as [(String, [String])])
func displaysLines(text: String, expected: [String]) {
    #expect(String.lines(displaying: Array(text.utf8)) == expected)
}

@Test("Lets no line feed through when it splits text into lines")
func linesHaveNoLineFeed() {
    let lines = String.lines(displaying: Array("one\ntwo\u{0B}\nthree\n".utf8))

    #expect(lines.count == 3)
    #expect(lines.allSatisfy { line in line.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control } })
}

@Test("Keeps whole a text of twenty lines")
func clipsNothingOfTwentyLines() {
    let lines = (1...20).map { "line \($0)" }

    let clipped = ClippedLines(displaying: Array(lines.joined(separator: "\n").utf8))

    #expect(clipped.lines == lines)
    #expect(clipped.leftOut == 0)
    #expect(clipped.lines { "(\($0) left out)" } == lines)
}

@Test("Keeps the first lines and the last one of a longer text, and counts the ones left out")
func clipsMiddleLines() {
    let lines = (1...25).map { "line \($0)" }

    let clipped = ClippedLines(displaying: Array(lines.joined(separator: "\n").utf8))

    #expect(clipped.lines == Array(lines.prefix(18)) + ["line 25"])
    #expect(clipped.leftOut == 6)
    #expect(clipped.lines { "(\($0) left out)" } == Array(lines.prefix(18)) + ["(6 left out)", "line 25"])
}

@Test("Cuts a line longer than two hundred characters, and says so with an ellipsis")
func clipsLongLines() {
    let fits = String(repeating: "a", count: 200)

    let clipped = ClippedLines(displaying: Array((fits + "\n" + String(repeating: "b", count: 300)).utf8))

    #expect(clipped.lines == [fits, String(repeating: "b", count: 200) + "…"])
}

@Test("Counts the marks piled on a letter towards the length of a line")
func clipsPiledMarks() {
    let piled = "a" + String(repeating: "\u{301}", count: 500)

    let clipped = ClippedLines(displaying: Array(piled.utf8))

    #expect(clipped.lines.first?.unicodeScalars.count == 201)
}

@Test("Makes the controls of the lines it keeps visible")
func clipsSafely() {
    #expect(ClippedLines(displaying: Array("a\u{1B}[2Jb\n".utf8)).lines == ["a\u{241B}[2Jb"])
}

@Test("Shows the line and paragraph separators of Unicode as their codes, so they cannot start a line")
func showsUnicodeSeparators() {
    #expect(String(displaying: Array("a\u{2028}b\u{2029}c".utf8)) == "a⟨2028⟩b⟨2029⟩c")
}
