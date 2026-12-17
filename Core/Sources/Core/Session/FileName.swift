// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The name of one file inside a directory, checked to be safe to join to a path.
///
/// Names come from the server as bytes. A name that is empty, `.` or `..`, or that
/// has a `/` or a NUL byte, is refused, so a name can never point outside its directory.
/// So is one longer than any file system gives: a server could otherwise send names
/// of a quarter of a megabyte each, and everything done with a name costs by its length.
///
/// Its hash is worked out once, when the name is made, so that a set of names costs by how
/// many names it holds and not by how long they are.
public struct FileName: Hashable, Sendable {
    /// The most bytes a name has. File systems stop at 255 bytes, or at 255 characters, which take up to 765.
    public static let maxLength = 1_024

    public let bytes: [UInt8]

    private let hash: Int

    /// Creates a name, or returns `nil` if the bytes are not a safe file name.
    public init?(_ bytes: [UInt8]) {
        let dot: UInt8 = 0x2E
        let slash: UInt8 = 0x2F
        guard !bytes.isEmpty,
              bytes.count <= Self.maxLength,
              bytes != [dot],
              bytes != [dot, dot],
              !bytes.contains(slash),
              !bytes.contains(0x00)
        else {
            return nil
        }
        self.bytes = bytes
        hash = bytes.hashValue
    }

    /// Tells whether two names have the same bytes.
    public static func == (first: FileName, second: FileName) -> Bool {
        first.hash == second.hash && first.bytes == second.bytes
    }

    /// Hashes the name by the hash it was given when it was made.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(hash)
    }
}
