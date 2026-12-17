// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The last lines a process wrote, up to a fixed number of bytes.
struct RecentLines {
    /// The most that is kept, in bytes.
    static let capacity = 64 * 1024

    /// The lines that are kept, oldest first.
    private(set) var lines: [[UInt8]] = []

    private var size = 0

    /// Adds a line, dropping the oldest ones until what is kept fits.
    mutating func append(_ line: [UInt8]) {
        // Of a line that does not fit even by itself, the end is what is kept.
        let line = line.count > Self.capacity ? Array(line.suffix(Self.capacity)) : line
        lines.append(line)
        size += Self.cost(of: line)
        while size > Self.capacity {
            size -= Self.cost(of: lines.removeFirst())
        }
    }

    // An empty line takes room too. If it counted as nothing, a server that had ssh
    // write empty lines without end would make this grow without end.
    private static func cost(of line: [UInt8]) -> Int {
        max(line.count, 1)
    }
}
