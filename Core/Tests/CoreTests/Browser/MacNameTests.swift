// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser
@testable import Core

struct MacNameTests {
    @Test("Takes a plain name, and one of any script")
    func takesPlainNames() {
        #expect(MacName.refusal(of: FileName(Array("notes.txt".utf8))!) == nil)
        #expect(MacName.refusal(of: FileName(Array("año 日本.md".utf8))!) == nil)
    }

    @Test("Refuses bytes that are not UTF-8")
    func refusesBrokenUTF8() {
        #expect(MacName.refusal(of: FileName([0x62, 0x61, 0x64, 0xFF])!) == .notAllowedOnMac)
        #expect(MacName.refusal(of: FileName([0x61, 0xC3])!) == .notAllowedOnMac)
    }

    @Test("Refuses a name of 256 units of UTF-16 and takes one of 255")
    func boundsTheLength() {
        #expect(MacName.refusal(of: FileName(Array(String(repeating: "a", count: 256).utf8))!) == .notAllowedOnMac)
        #expect(MacName.refusal(of: FileName(Array(String(repeating: "a", count: 255).utf8))!) == nil)
        #expect(MacName.refusal(of: FileName(Array(String(repeating: "é", count: 255).utf8))!) == nil)
        #expect(MacName.refusal(of: FileName(Array(String(repeating: "😀", count: 128).utf8))!) == .notAllowedOnMac)
    }

    @Test("Refuses a name the app marks as suspicious", arguments: [
        "invoice\u{202E}fdp.exe", "esc\u{1B}[31m", "space ", "e\u{200B}vil",
    ])
    func refusesSuspiciousNames(text: String) {
        #expect(MacName.refusal(of: FileName(Array(text.utf8))!) == .suspiciousName)
    }
}
