// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Turns the name a person types into a file name, refusing what no file should be called.
///
/// The app does not make names it would itself mark as suspicious: a line break or an escape
/// inside a name is hostile to any terminal. Invisible characters that are not controls are
/// the choice of whoever types them, and the row shows its warning.
public enum NewName {
    /// Where the name will be used, since each side counts its length differently.
    public enum Side: Sendable {
        case local, remote
    }

    /// Why a typed name cannot be used.
    public enum Problem: Error, Equatable, Sendable {
        case empty
        case dotOrDotDot
        case slash
        /// It has a control character, such as a line break, a tab or an escape.
        case control
        /// It has a character that does not show as what it is: an invisible one, a line or paragraph
        /// separator, or a space that is not the plain one. The app would mark the name it made.
        case invisible
        case tooLong
    }

    /// The most UTF-16 units a name has on this Mac, as APFS counts them.
    public static let localUTF16Limit = 255

    /// The most bytes a name has on most servers (Linux), for the hint when a longer one is refused.
    public static let usualServerByteLimit = 255

    /// Returns the file name for what a person typed, without spaces or line breaks at either end and with its bytes as typed.
    ///
    /// On the server the length is left to the server, up to the longest name the app takes from one.
    ///
    /// - Throws: `Problem` when the text cannot be a file name.
    public static func validated(_ text: String, on side: Side) throws -> FileName {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Problem.empty
        }
        guard !trimmed.unicodeScalars.contains("/") else {
            throw Problem.slash
        }
        guard !trimmed.unicodeScalars.contains(where: DisplayScalar.isControl) else {
            throw Problem.control
        }
        guard !DisplayScalar.hasHidden(trimmed) else {
            throw Problem.invisible
        }
        let bytes = Array(trimmed.utf8)
        switch side {
        case .local:
            guard trimmed.utf16.count <= localUTF16Limit else {
                throw Problem.tooLong
            }
        case .remote:
            guard bytes.count <= FileName.maxLength else {
                throw Problem.tooLong
            }
        }
        // Not empty, without a slash or a NUL, and short enough: only `.` and `..` are left to refuse.
        guard let name = FileName(bytes) else {
            throw Problem.dotOrDotDot
        }
        return name
    }
}
