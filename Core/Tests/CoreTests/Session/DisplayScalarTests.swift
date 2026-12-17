// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

struct DisplayScalarTests {
    @Test("Tells control characters apart at each edge of their ranges", arguments: [
        (0x00, true),
        (0x1F, true),
        (0x20, false),
        (0x7E, false),
        (0x7F, true),
        (0x80, true),
        (0x9F, true),
        (0xA0, false),
    ] as [(UInt32, Bool)])
    func tellsControls(value: UInt32, isControl: Bool) throws {
        let scalar = try #require(Unicode.Scalar(value))
        #expect(DisplayScalar.isControl(scalar) == isControl)
    }

    @Test("Finds characters a person cannot see and blanks that are not the plain space", arguments: [
        "a\u{A0}b",
        "a\u{202E}b",
        "a\u{200B}",
        "a\u{2028}b",
        "a\u{2029}b",
        "a\u{2800}",
        "\u{FEFF}a",
        "a\u{AD}b",
    ])
    func findsHidden(text: String) {
        #expect(DisplayScalar.hasHidden(text))
    }

    @Test("Leaves alone text that only has what real text needs", arguments: [
        "a b",
        "",
        "Producción",
        "👩\u{200D}💻 web",
        "🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
        "🇪🇸",
        "می\u{200C}خواهم",
        "❤\u{FE0F}",
        "日本語",
    ])
    func leavesNeeded(text: String) {
        #expect(!DisplayScalar.hasHidden(text))
    }

    @Test("Takes the joiners, the emoji variation selectors and the tags as needed, and nothing next to them")
    func tellsNeeded() throws {
        for value: UInt32 in [0x200C, 0x200D, 0xFE00, 0xFE0F, 0xE0020, 0xE007F] {
            #expect(DisplayScalar.isNeeded(try #require(Unicode.Scalar(value))))
        }
        for value: UInt32 in [0x200B, 0x200E, 0xFDFF, 0xFE10, 0xE001F, 0xE0080] {
            #expect(!DisplayScalar.isNeeded(try #require(Unicode.Scalar(value))))
        }
    }

    @Test("Takes as blank every space separator and the blank braille pattern, and as not drawn the separators of lines")
    func tellsBlankAndNotDrawn() {
        #expect(DisplayScalar.looksBlank(" "))
        #expect(DisplayScalar.looksBlank("\u{3000}"))
        #expect(DisplayScalar.looksBlank("\u{2800}"))
        #expect(!DisplayScalar.looksBlank("a"))
        #expect(DisplayScalar.isNotDrawn("\u{2028}"))
        #expect(DisplayScalar.isNotDrawn("\u{2029}"))
        #expect(DisplayScalar.isNotDrawn("\u{202E}"))
        #expect(DisplayScalar.isNotDrawn("\u{115F}"))
        #expect(!DisplayScalar.isNotDrawn("a"))
        #expect(!DisplayScalar.isNotDrawn(" "))
    }
}
