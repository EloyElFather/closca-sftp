// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Text from outside, written into a line of the log that the program writes.
public enum LogText {
    /// The most Unicode scalars of a quoted text that are kept, half from its beginning and half from its end.
    static let quotedLength = 300

    /// Returns text between quotes, with its quotes escaped and its middle cut when it is too long.
    ///
    /// Between quotes, a name or a message of the server cannot pass for words of the program, and cut,
    /// a few long ones cannot push the rest of the log out of it.
    public static func quoted(_ text: String) -> String {
        let scalars = text.unicodeScalars
        var shown = text
        if scalars.count > quotedLength {
            let half = quotedLength / 2
            shown = String(String.UnicodeScalarView(scalars.prefix(half))) + "…"
                + String(String.UnicodeScalarView(scalars.suffix(half)))
        }
        return "\"" + shown.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
