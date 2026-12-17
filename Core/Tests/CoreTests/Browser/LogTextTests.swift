// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser

struct LogTextTests {
    @Test("Puts text between quotes and escapes the quotes inside it")
    func quotes() {
        #expect(LogText.quoted("a") == "\"a\"")
        #expect(LogText.quoted("a\"b") == "\"a\\\"b\"")
    }

    @Test("Keeps the beginning and the end of a long text, and cuts the middle")
    func cutsLongText() {
        let text = String(repeating: "a", count: 5_000) + String(repeating: "z", count: 5_000)

        let quoted = LogText.quoted(text)

        #expect(quoted.unicodeScalars.count == LogText.quotedLength + 3)
        #expect(quoted.hasPrefix("\"aaa"))
        #expect(quoted.hasSuffix("zzz\""))
        #expect(quoted.contains("…"))
        #expect(LogText.quoted(String(repeating: "x", count: LogText.quotedLength)).unicodeScalars.count == LogText.quotedLength + 2)
    }
}
