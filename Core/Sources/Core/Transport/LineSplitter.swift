// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Splits a stream of bytes into lines, never holding more than one line of bounded length.
///
/// It does no input or output: bytes are given to it as they arrive and it returns
/// the lines they complete.
struct LineSplitter {
    private static let lineFeed = UInt8(ascii: "\n")
    private static let carriageReturn = UInt8(ascii: "\r")

    private let maxLineLength: Int
    private var pending: [UInt8] = []

    /// Creates a splitter that cuts any line longer than the given number of bytes.
    init(maxLineLength: Int = 64 * 1024) {
        self.maxLineLength = maxLineLength
    }

    /// Adds bytes and returns the lines they complete, without the line feed or a carriage return before it.
    ///
    /// A line that goes over the limit is returned in pieces, so that whoever
    /// writes the stream cannot make this program keep an endless line.
    mutating func append(_ bytes: [UInt8]) -> [[UInt8]] {
        var lines: [[UInt8]] = []
        for byte in bytes {
            if byte == Self.lineFeed {
                if pending.last == Self.carriageReturn {
                    pending.removeLast()
                }
                lines.append(pending)
                pending = []
            } else {
                if pending.count >= maxLineLength {
                    lines.append(pending)
                    pending = []
                }
                pending.append(byte)
            }
        }
        return lines
    }

    /// Returns the bytes of a last line that had no line feed, or `nil` if there are none.
    mutating func finish() -> [UInt8]? {
        guard !pending.isEmpty else {
            return nil
        }
        defer { pending = [] }
        return pending
    }
}
