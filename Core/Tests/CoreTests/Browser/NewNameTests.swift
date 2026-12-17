// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser

struct NewNameTests {
    @Test("Takes away spaces and line breaks at either end", arguments: [NewName.Side.local, .remote])
    func trimsEnds(side: NewName.Side) throws {
        #expect(try NewName.validated("  notes.txt \n", on: side).bytes == Array("notes.txt".utf8))
        #expect(try NewName.validated("\tnotes\t", on: side).bytes == Array("notes".utf8))
    }

    @Test("Refuses names that cannot be file names", arguments: [
        ("", NewName.Problem.empty),
        ("   ", .empty),
        ("\n", .empty),
        (".", .dotOrDotDot),
        ("..", .dotOrDotDot),
        (" .. ", .dotOrDotDot),
        ("a/b", .slash),
        ("/", .slash),
        ("a\tb", .control),
        ("a\u{1B}b", .control),
        ("a\u{1F}b", .control),
        ("a\u{7F}", .control),
        ("a\u{85}b", .control),
        ("a\u{9F}b", .control),
        ("a\u{0}b", .control),
        ("a\rb", .control),
        ("a\u{2028}b", .invisible),
        ("a\u{2029}b", .invisible),
        ("a\u{202E}b", .invisible),
        ("a\u{200B}b", .invisible),
        ("a\u{A0}b", .invisible),
        ("a\u{FEFF}b", .invisible),
    ] as [(String, NewName.Problem)])
    func refusesBadNames(text: String, problem: NewName.Problem) {
        for side in [NewName.Side.local, .remote] {
            #expect(throws: problem) {
                try NewName.validated(text, on: side)
            }
        }
    }

    @Test("Takes characters of any script and emoji made of several, which show as what they are", arguments: [
        "año", "日本", "Ελλάδα", "👨\u{200D}👩\u{200D}👧", "a b",
    ])
    func acceptsOtherCharacters(text: String) throws {
        #expect(try NewName.validated(text, on: .remote).bytes == Array(text.utf8))
        #expect(try NewName.validated(text, on: .local).bytes == Array(text.utf8))
    }

    @Test("Keeps the bytes as typed, without changing how accents are written")
    func keepsBytesAsTyped() throws {
        #expect(try NewName.validated("caf\u{E9}", on: .remote).bytes == [0x63, 0x61, 0x66, 0xC3, 0xA9])
        #expect(try NewName.validated("cafe\u{301}", on: .remote).bytes == [0x63, 0x61, 0x66, 0x65, 0xCC, 0x81])
    }

    @Test("Counts the length on this Mac in UTF-16 units, as APFS does")
    func boundsLocalLength() throws {
        #expect(NewName.localUTF16Limit == 255)
        #expect(try NewName.validated(String(repeating: "日", count: 255), on: .local).bytes.count == 765)
        #expect(try NewName.validated(String(repeating: "a", count: 255), on: .local).bytes.count == 255)
        #expect(try NewName.validated(String(repeating: "😀", count: 127), on: .local).bytes.count == 508)
        #expect(throws: NewName.Problem.tooLong) {
            try NewName.validated(String(repeating: "a", count: 256), on: .local)
        }
        #expect(throws: NewName.Problem.tooLong) {
            try NewName.validated(String(repeating: "😀", count: 128), on: .local)
        }
    }

    @Test("Lets the server decide up to the longest name the app takes from it")
    func boundsRemoteLength() throws {
        #expect(NewName.usualServerByteLimit == 255)
        #expect(try NewName.validated(String(repeating: "a", count: 1_024), on: .remote).bytes.count == 1_024)
        #expect(try NewName.validated(String(repeating: "日", count: 300), on: .remote).bytes.count == 900)
        #expect(throws: NewName.Problem.tooLong) {
            try NewName.validated(String(repeating: "a", count: 1_025), on: .remote)
        }
    }
}
