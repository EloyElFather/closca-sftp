// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Reads what `ssh -G` writes: one option a line, its name, a space and its value.
///
/// The configuration it comes from may have been written by another program, so the output
/// is hostile input: it is bounded, split only at `\n`, and each value is kept as bytes for
/// the rule of its option to judge. Nothing is fixed here.
enum SSHConfigDump {
    /// The most bytes of output that are read.
    static let maxLength = 256 * 1024

    /// Returns each line as its key and its value, in order; a key that repeats keeps all its lines.
    ///
    /// - Throws: `ResolveError.outputTooLarge` beyond `maxLength`, or `ResolveError.outputMalformed`
    ///   for an empty output or a key that is not only ASCII letters and digits.
    static func parse(_ bytes: [UInt8]) throws -> [(key: String, value: [UInt8])] {
        guard bytes.count <= maxLength else {
            throw ResolveError.outputTooLarge
        }
        var lines = bytes.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        // The last line ends with a line break, which leaves nothing after it.
        if lines.last?.isEmpty == true {
            lines.removeLast()
        }
        guard !lines.isEmpty else {
            throw ResolveError.outputMalformed
        }
        return try lines.map { line in
            let space = line.firstIndex(of: UInt8(ascii: " ")) ?? line.endIndex
            let key = line[..<space]
            // ssh writes lowercase names, all but one: `canonicalizePermittedcnames`.
            guard !key.isEmpty, key.allSatisfy(isLetterOrDigit) else {
                throw ResolveError.outputMalformed
            }
            let value = space == line.endIndex ? [] : Array(line[(space + 1)...])
            return (String(decoding: key, as: UTF8.self), value)
        }
    }

    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}
