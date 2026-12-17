// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// An absolute path, on this Mac or on the server, as bytes.
///
/// It starts with a slash, has no NUL byte, and has neither repeated slashes nor one at the
/// end, but for the root. A `.` or `..` inside it is kept: whoever lists it resolves it.
/// The only ways to make a longer path are `appending(_:)`, with a name already checked,
/// and resolving what a person typed.
public struct FilePath: Equatable, Hashable, Sendable {
    private static let slash: UInt8 = 0x2F

    public let bytes: [UInt8]

    /// The root directory, `/`.
    public static let root = FilePath(checked: [slash])

    /// Creates a path from absolute bytes, without repeated or trailing slashes, or returns `nil` if they are not an absolute path or have a NUL byte.
    public init?(absolute bytes: [UInt8]) {
        guard bytes.first == Self.slash, !bytes.contains(0x00) else {
            return nil
        }
        var normalized: [UInt8] = []
        normalized.reserveCapacity(bytes.count)
        for byte in bytes where !(byte == Self.slash && normalized.last == Self.slash) {
            normalized.append(byte)
        }
        if normalized.count > 1, normalized.last == Self.slash {
            normalized.removeLast()
        }
        self.bytes = normalized
    }

    private init(checked bytes: [UInt8]) {
        self.bytes = bytes
    }

    /// Tells whether this is the root directory.
    public var isRoot: Bool {
        bytes == [Self.slash]
    }

    /// The directory that holds this one; the root is its own parent.
    public var parent: FilePath {
        guard let last = bytes.lastIndex(of: Self.slash), last > 0 else {
            return .root
        }
        return FilePath(checked: Array(bytes[..<last]))
    }

    /// The name of the last component, or `nil` for the root and for a last component that is `.` or `..`.
    public var lastComponent: FileName? {
        guard !isRoot, let last = bytes.lastIndex(of: Self.slash) else {
            return nil
        }
        return FileName(Array(bytes[(last + 1)...]))
    }

    /// Returns the path of a name inside this directory.
    public func appending(_ name: FileName) -> FilePath {
        FilePath(checked: isRoot ? bytes + name.bytes : bytes + [Self.slash] + name.bytes)
    }

    /// The path as it is shown, with controls and invisible characters made visible.
    public var displayText: String {
        DisplayName.text(for: bytes).text
    }
}
