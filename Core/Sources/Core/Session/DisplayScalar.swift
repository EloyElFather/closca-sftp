// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Tells apart the characters that do not show as what they are, for every text a person reads or types.
public enum DisplayScalar {
    /// Tells whether a character is a control: U+0000 to U+001F, U+007F, and U+0080 to U+009F.
    public static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value <= 0x1F || (0x7F...0x9F).contains(scalar.value)
    }

    /// Tells whether a character takes no room on screen: Unicode says it is ignorable, it is a format character, or it separates lines or paragraphs.
    public static func isNotDrawn(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isDefaultIgnorableCodePoint
            || scalar.properties.generalCategory == .format
            || scalar.value == 0x2028 || scalar.value == 0x2029
    }

    /// Tells whether a character that is not drawn is one that real text needs: Persian, composed emoji and some flags.
    public static func isNeeded(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x200C, 0x200D, 0xFE00...0xFE0F, 0xE0020...0xE007F: true
        default: false
        }
    }

    /// Tells whether a character shows as an empty space: any space, and the blank braille pattern.
    public static func looksBlank(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .spaceSeparator || scalar.value == 0x2800
    }

    /// Tells whether text holds a character a person cannot see, or a blank that is not the plain space.
    ///
    /// The characters that real text needs (`isNeeded`) do not count; controls do not either, since
    /// they are shown as symbols and are refused on their own.
    public static func hasHidden(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (isNotDrawn(scalar) && !isNeeded(scalar)) || (looksBlank(scalar) && scalar != " ")
        }
    }
}
