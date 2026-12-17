// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The lines of the log of a connection, the last ones: up to 5,000 lines and 1 MiB of text unless told otherwise.
///
/// A server can have `ssh` write as much as it likes, so the oldest lines are left out
/// to make room, and the end of a line too long to fit is all that is kept of it.
public struct LogBuffer: Equatable, Sendable {
    /// Who wrote a line.
    public enum Source: Equatable, Sendable {
        /// The command line `ssh` was launched with.
        case command

        /// `ssh`, on its error output. Part of it may come from the server.
        case ssh

        /// This program, telling what happened.
        case event
    }

    /// One line of the log.
    public struct Line: Equatable, Sendable, Identifiable {
        /// A number no other line of the log has had, growing with each line.
        public let id: Int

        /// Who wrote it.
        public let source: Source

        /// The text, safe to show.
        public let text: String
    }

    /// The most lines a log keeps unless told otherwise.
    public static let maxLines = 5_000

    /// The most bytes of text a log keeps unless told otherwise, counting an empty line as one.
    public static let maxBytes = 1 << 20

    private let maxLines: Int
    private let maxBytes: Int

    /// The lines kept, oldest first.
    public private(set) var lines: [Line] = []

    private var size = 0
    private var nextID = 0

    /// Creates an empty log.
    public init() {
        self.init(maxLines: Self.maxLines, maxBytes: Self.maxBytes)
    }

    /// Creates an empty log that keeps these many lines and bytes at most.
    init(maxLines: Int, maxBytes: Int) {
        self.maxLines = maxLines
        self.maxBytes = maxBytes
    }

    /// Adds a line at the end, leaving out the oldest ones if they no longer fit.
    public mutating func append(_ text: String, from source: Source) {
        add(text, from: source)
        trim()
    }

    /// Adds the lines of another log at the end, numbered as lines of this one.
    mutating func append(contentsOf other: LogBuffer) {
        for line in other.lines {
            add(line.text, from: line.source)
        }
        trim()
    }

    private mutating func add(_ text: String, from source: Source) {
        let kept = ending(of: text)
        lines.append(Line(id: nextID, source: source, text: kept))
        nextID += 1
        size += Self.size(of: kept)
    }

    private mutating func trim() {
        var dropped = 0
        var size = size
        // The last line always stays: it fits on its own.
        while dropped < lines.count - 1, lines.count - dropped > maxLines || size > maxBytes {
            size -= Self.size(of: lines[dropped].text)
            dropped += 1
        }
        lines.removeFirst(dropped)
        self.size = size
    }

    // An empty line counts as one byte, or endless empty lines would grow the log without end.
    private static func size(of text: String) -> Int {
        max(1, text.utf8.count)
    }

    /// Returns the end of the text that fits in the log, cut where a character begins.
    private func ending(of text: String) -> String {
        guard text.utf8.count > maxBytes else {
            return text
        }
        let utf8 = Array(text.utf8)
        var start = utf8.count - maxBytes
        // Bytes 10xxxxxx continue a character; the cut moves on to where the next one begins.
        while start < utf8.count, utf8[start] & 0xC0 == 0x80 {
            start += 1
        }
        return String(decoding: utf8[start...], as: UTF8.self)
    }
}
