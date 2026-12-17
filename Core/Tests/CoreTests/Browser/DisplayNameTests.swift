// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser

struct DisplayNameTests {
    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    @Test("Shows a plain name as it is, without a warning")
    func showsPlainName() {
        let shown = DisplayName.text(for: Self.bytes("notas.txt"))

        #expect(shown.text == "notas.txt")
        #expect(!shown.isSuspicious)
    }

    @Test("Shows each invisible character by its code, and warns", arguments: [
        ("exe\u{202E}gpj.", "exe\u{27E8}202E\u{27E9}gpj."),
        ("a\u{200B}b", "a\u{27E8}200B\u{27E9}b"),
        ("\u{FEFF}a", "\u{27E8}FEFF\u{27E9}a"),
        ("a\u{2028}b", "a\u{27E8}2028\u{27E9}b"),
        ("a\u{2029}b", "a\u{27E8}2029\u{27E9}b"),
        ("a\u{3164}b", "a\u{27E8}3164\u{27E9}b"),
        ("a\u{115F}b", "a\u{27E8}115F\u{27E9}b"),
        ("a\u{1160}b", "a\u{27E8}1160\u{27E9}b"),
        ("a\u{FFA0}b", "a\u{27E8}FFA0\u{27E9}b"),
        ("a\u{2066}b", "a\u{27E8}2066\u{27E9}b"),
        ("a\u{2069}b", "a\u{27E8}2069\u{27E9}b"),
        ("a\u{202A}b", "a\u{27E8}202A\u{27E9}b"),
        ("a\u{200E}b", "a\u{27E8}200E\u{27E9}b"),
        ("a\u{200F}b", "a\u{27E8}200F\u{27E9}b"),
        ("a\u{061C}b", "a\u{27E8}061C\u{27E9}b"),
        ("a\u{2060}b", "a\u{27E8}2060\u{27E9}b"),
        ("a\u{00AD}b", "a\u{27E8}00AD\u{27E9}b"),
        ("a\u{034F}b", "a\u{27E8}034F\u{27E9}b"),
        ("a\u{E0001}b", "a\u{27E8}E0001\u{27E9}b"),
    ])
    func showsInvisibleCharacter(name: String, text: String) {
        let shown = DisplayName.text(for: Self.bytes(name))

        #expect(shown.text == text)
        #expect(shown.isSuspicious)
    }

    @Test("Leaves the invisible characters that real text needs, without a warning", arguments: [
        "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}",
        "\u{2764}\u{FE0F}",
        "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}",
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
        "año 📁",
        "a b",
    ])
    func leavesNeededCharacters(name: String) {
        let shown = DisplayName.text(for: Self.bytes(name))

        #expect(shown.text == name)
        #expect(!shown.isSuspicious)
    }

    @Test("Shows controls and broken UTF-8 as String(displaying:) does, and warns", arguments: [
        ([0x61, 0x1B, 0x62], "a\u{241B}b"),
        ([0xFF, 0xFE], "\u{FFFD}\u{FFFD}"),
        ([0x61, 0x0A, 0x62], "a\u{240A}b"),
        ([0x61, 0x7F], "a\u{2421}"),
        ([0x61, 0xC2, 0x85], "a\u{FFFD}"),
    ] as [([UInt8], String)])
    func showsControls(bytes: [UInt8], text: String) {
        let shown = DisplayName.text(for: bytes)

        #expect(shown.text == text)
        #expect(shown.isSuspicious)
    }

    @Test("Warns about blanks that look like nothing or like a plain space, and leaves them", arguments: [
        "a\u{2800}b",
        "a\u{00A0}b",
        "a\u{3000}b",
        "a\u{2007}b",
        " a",
        "a ",
        " ",
    ])
    func warnsAboutBlanks(name: String) {
        let shown = DisplayName.text(for: Self.bytes(name))

        #expect(shown.text == name)
        #expect(shown.isSuspicious)
    }

    @Test("Handles a letter with hundreds of accents stacked on it")
    func handlesStackedAccents() {
        let name = "a" + String(repeating: "\u{0301}", count: 300)

        let shown = DisplayName.text(for: Self.bytes(name))

        #expect(shown.text == name)
        #expect(!shown.isSuspicious)
    }

    @Test("Leaves no invisible character in the text but the four that real text needs, and warns for every one it shows")
    func leavesNoInvisibleCharacter() {
        let ranges: [ClosedRange<UInt32>] = [0x0000...0x2FFFF, 0xE0000...0xE0FFF]
        var leftInvisible: [UInt32] = []
        var shownWithoutWarning: [UInt32] = []
        for value in ranges.joined() {
            guard let scalar = Unicode.Scalar(value) else {
                continue
            }
            let name = "a" + String(Character(scalar)) + "b"
            let shown = DisplayName.text(for: Self.bytes(name))
            if shown.text.unicodeScalars.contains(where: { Self.isInvisible($0) && !Self.isNeeded($0) }) {
                leftInvisible.append(value)
            }
            if shown.text != name, !shown.isSuspicious {
                shownWithoutWarning.append(value)
            }
        }

        #expect(leftInvisible.isEmpty, "\(leftInvisible.prefix(20).map { String($0, radix: 16) })")
        #expect(shownWithoutWarning.isEmpty, "\(shownWithoutWarning.prefix(20).map { String($0, radix: 16) })")
    }

    @Test("Takes apart only what is not drawn and every kind of space to compare names", arguments: [
        ("a\u{200D}b", "ab"),
        ("a\u{200C}b", "ab"),
        ("\u{2764}\u{FE0F}", "\u{2764}"),
        ("a\u{E0067}b", "ab"),
        ("a\u{27E8}200B\u{27E9}b", "a\u{27E8}200B\u{27E9}b"),
        ("a\u{00A0}b", "a b"),
        ("a\u{3000}b", "a b"),
        ("a\u{2800}b", "a b"),
        ("A", "A"),
    ])
    func makesSkeleton(text: String, skeleton: String) {
        #expect(DisplayName.skeleton(of: text) == skeleton)
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        let category = scalar.properties.generalCategory
        return category == .format || category == .control || scalar.properties.isDefaultIgnorableCodePoint
            || scalar.value == 0x2028 || scalar.value == 0x2029
    }

    private static func isNeeded(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x200C, 0x200D, 0xFE00...0xFE0F, 0xE0020...0xE007F: true
        default: false
        }
    }
}
