// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

extension String {
    /// Creates text that is safe to show from bytes sent by the server.
    ///
    /// Bytes that are not valid UTF-8 become U+FFFD, and control characters become
    /// visible symbols (ESC is shown as ␛), so a file name cannot send a control
    /// sequence to a terminal: it cannot move the cursor, change colours or split
    /// into several lines. The line and paragraph separators of Unicode, which a text
    /// view also breaks a line at, are shown as their codes (`⟨2028⟩`).
    ///
    /// It does not make every name look different from every other. Characters that
    /// are invisible without being controls, such as zero-width spaces and the marks
    /// that change the direction of text, are left as they are.
    public init(displaying bytes: [UInt8]) {
        var scalars = String.UnicodeScalarView()
        for scalar in String(decoding: bytes, as: UTF8.self).unicodeScalars {
            switch scalar.value {
            case 0x00...0x1F:
                // The Control Pictures block has one symbol for each of these, in the same order.
                scalars.append(Unicode.Scalar(0x2400 + scalar.value) ?? "\u{FFFD}")
            case 0x7F:
                scalars.append("\u{2421}")
            case 0x80...0x9F:
                scalars.append("\u{FFFD}")
            case 0x2028, 0x2029:
                scalars.append(contentsOf: "⟨\(String(scalar.value, radix: 16, uppercase: true))⟩".unicodeScalars)
            default:
                scalars.append(scalar)
            }
        }
        self.init(scalars)
    }

    /// Creates the lines of a text sent by the server, each one safe to show.
    ///
    /// The text is split at its line feeds, which would otherwise be shown as symbols.
    /// A line feed at the very end does not add an empty line.
    public static func lines(displaying bytes: [UInt8]) -> [String] {
        var lines = bytes.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true {
            lines.removeLast()
        }
        return lines.map { String(displaying: Array($0)) }
    }
}

/// The lines of a text that came from outside, cut down to what fits in sight.
///
/// A server can write as much as it likes to push what the program says out of sight, so
/// only the first lines and the last one are kept, which is where a question ends, and
/// each line is cut if it is too long.
public struct ClippedLines: Equatable, Sendable {
    /// The most lines shown, counting the one that says how many were left out.
    public static let maxLines = 20

    /// The most Unicode scalars of a line that are kept.
    public static let maxLength = 200

    /// The lines kept, each one safe to show: the first ones and, if some were left out, the last one.
    public let lines: [String]

    /// How many lines were left out just before the last one.
    public let leftOut: Int

    /// Splits a text into lines safe to show, and keeps no more than fit in sight.
    public init(displaying bytes: [UInt8]) {
        var lines = String.lines(displaying: bytes)
        var leftOut = 0
        if lines.count > Self.maxLines {
            leftOut = lines.count - (Self.maxLines - 1)
            lines = lines.prefix(Self.maxLines - 2) + lines.suffix(1)
        }
        self.lines = lines.map { line in
            // By scalars: a single character can be a letter with any number of marks piled on it.
            guard line.unicodeScalars.count > Self.maxLength else {
                return line
            }
            return String(String.UnicodeScalarView(line.unicodeScalars.prefix(Self.maxLength))) + "…"
        }
        self.leftOut = leftOut
    }

    /// Returns the lines with the one that says how many were left out, if any, in its place.
    public func lines(saying note: (Int) -> String) -> [String] {
        guard leftOut > 0 else {
            return lines
        }
        return lines.dropLast() + [note(leftOut)] + lines.suffix(1)
    }
}
