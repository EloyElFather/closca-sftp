// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// One row of a pane: a file of a directory, on this Mac or on the server, ready to be shown.
public struct FileItem: Equatable, Sendable, Identifiable {
    /// What kind of file it is, from the type bits of its mode.
    public enum Kind: Sendable {
        case directory, file, link
        /// A device, a pipe or a socket.
        case other
        /// The server did not say; it is treated as a file.
        case unknown
    }

    /// Where a symbolic link leads, as far as it is known.
    public enum LinkTarget: Sendable {
        /// Nobody has asked yet.
        case unresolved
        case directory
        case notDirectory
        /// It leads nowhere, or somewhere that cannot be reached.
        case broken
    }

    /// Why a row is shown with a warning.
    public struct Warnings: OptionSet, Sendable {
        public let rawValue: UInt8

        /// Creates a set of warnings from its bits.
        public init(rawValue: UInt8) {
            self.rawValue = rawValue
        }

        /// The name has characters that do not show as what they are.
        public static let suspiciousCharacters = Warnings(rawValue: 1 << 0)

        /// The name looks the same as another name of the same directory.
        public static let looksLikeAnother = Warnings(rawValue: 1 << 1)
    }

    /// The name as bytes, which is what a path is built from.
    public let name: FileName

    /// The name as it is shown: with controls and invisible characters made visible.
    public let displayName: String

    public let kind: Kind

    /// Where the file leads if it is a symbolic link, and `nil` if it is not one.
    public var linkTarget: LinkTarget?

    public let size: UInt64?

    /// The time of the last change, in seconds since 1970 UTC.
    public let modified: UInt32?

    /// The POSIX mode: file type and permission bits.
    public let permissions: UInt32?

    public let owner: FileAttributes.Owner?

    public var warnings: Warnings

    // The hash of the form of the shown name that names that look the same share. It is worked
    // out once, where the row is made, so that marking look-alikes costs by how many rows there are.
    private let lookalikeHash: Int

    public var id: FileName {
        name
    }

    /// Tells whether the name starts with a dot.
    public var isHidden: Bool {
        name.bytes.first == 0x2E
    }

    /// Tells whether entering the row lists a directory: it is one, or a link known to lead to one.
    public var opensAsDirectory: Bool {
        kind == .directory || (kind == .link && linkTarget == .directory)
    }

    /// The most characters an extension has.
    public static let maxExtensionLength = 16

    /// The text after the last dot of the shown name, unless that dot starts the name or ends it.
    ///
    /// Only up to 16 ASCII letters, digits, `+`, `-` and `_` count as an extension: icons are
    /// looked up and kept by it, and the server chooses the names.
    public var fileExtension: String? {
        guard let dot = displayName.lastIndex(of: "."), dot != displayName.startIndex else {
            return nil
        }
        let text = displayName[displayName.index(after: dot)...].unicodeScalars
        guard !text.isEmpty, text.count <= Self.maxExtensionLength, text.allSatisfy(Self.isExtensionScalar) else {
            return nil
        }
        return String(String.UnicodeScalarView(text))
    }

    private static func isExtensionScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "+", "-", "_":
            true
        default:
            false
        }
    }

    /// The bytes of the name in hexadecimal, two lowercase digits each, separated by spaces.
    public var hexName: String {
        name.bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// Creates a row from a name and the attributes the server or this Mac gave for it.
    public init(name: FileName, attributes: FileAttributes) {
        let shown = DisplayName.text(for: name.bytes)
        self.name = name
        displayName = shown.text
        kind = FileMode.kind(of: attributes.permissions)
        linkTarget = kind == .link ? .unresolved : nil
        size = attributes.size
        modified = attributes.times?.modified
        permissions = attributes.permissions
        owner = attributes.owner
        warnings = shown.isSuspicious ? .suspiciousCharacters : []
        lookalikeHash = DisplayName.skeleton(of: shown.text).hashValue
    }

    /// Returns the rows with `looksLikeAnother` set on every row whose name looks like another one, and on no other.
    ///
    /// Names are compared by a hash of how they look, 64 bits that change with every run of the
    /// program: two names that look different would be marked only if their hashes met.
    public static func markingLookalikes(_ items: [FileItem]) -> [FileItem] {
        var counts: [Int: Int] = [:]
        for item in items {
            counts[item.lookalikeHash, default: 0] += 1
        }
        var marked = items
        for index in marked.indices {
            if counts[marked[index].lookalikeHash, default: 0] > 1 {
                marked[index].warnings.insert(.looksLikeAnother)
            } else {
                marked[index].warnings.remove(.looksLikeAnother)
            }
        }
        return marked
    }
}
