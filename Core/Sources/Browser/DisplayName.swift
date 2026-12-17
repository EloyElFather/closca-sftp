// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// Turns a file name into the text a person sees, and tells which names look the same.
public enum DisplayName {
    /// Returns the text to show for a name and whether it hides something.
    ///
    /// The text is that of `String(displaying:)`, with every character that is not drawn
    /// shown by its code, such as `⟨202E⟩`, but for the four that real text needs: the
    /// joiners U+200C and U+200D, the variation selectors U+FE00 to U+FE0F and the tags
    /// U+E0020 to U+E007F. The name hides something if a character was shown by its code
    /// or by a symbol, or if it has a blank that is not the plain space, or a space at
    /// either end.
    public static func text(for bytes: [UInt8]) -> (text: String, isSuspicious: Bool) {
        let safe = String(displaying: bytes)
        // String(displaying:) changes the bytes only where it shows a control or broken UTF-8.
        var isSuspicious = !safe.utf8.elementsEqual(bytes)
        var scalars = String.UnicodeScalarView()
        for scalar in safe.unicodeScalars {
            if DisplayScalar.isNotDrawn(scalar), !DisplayScalar.isNeeded(scalar) {
                scalars.append("\u{27E8}")
                scalars.append(contentsOf: code(of: scalar).unicodeScalars)
                scalars.append("\u{27E9}")
                isSuspicious = true
            } else {
                if DisplayScalar.looksBlank(scalar), scalar != " " {
                    isSuspicious = true
                }
                scalars.append(scalar)
            }
        }
        if safe.unicodeScalars.first == " " || safe.unicodeScalars.last == " " {
            isSuspicious = true
        }
        return (String(scalars), isSuspicious)
    }

    /// Returns the form of a shown name that two names that look the same share.
    ///
    /// Every character that is not drawn is taken out, the four that real text needs
    /// included, and every blank becomes the plain space. Two skeletons are compared as
    /// strings, which takes the composed and decomposed forms of a letter as the same.
    public static func skeleton(of text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where !DisplayScalar.isNotDrawn(scalar) {
            scalars.append(DisplayScalar.looksBlank(scalar) ? " " : scalar)
        }
        return String(scalars)
    }

    // Writes the code of a character in hexadecimal, with four digits at least.
    private static func code(of scalar: Unicode.Scalar) -> String {
        let digits = String(scalar.value, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, 4 - digits.count)) + digits
    }
}
