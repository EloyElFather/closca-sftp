// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// Reads a whole file of this Mac that another program may have written, and only if it is a regular file.
///
/// The file is opened without waiting, so a named pipe in its place does not leave anybody stuck
/// waiting for a writer, and it is read only if it turns out to be a regular file. Symbolic links
/// are followed.
public enum RegularFile {
    /// Why a file was not read.
    public enum Problem: Error, Equatable, Sendable {
        /// Nothing is at that path, or a link there leads nowhere.
        case missing
        /// What is there is a folder, a named pipe, a device or a socket.
        case notRegular
        /// The file has more bytes than the limit.
        case tooLarge
        /// The system refused to open or read it, with this `errno`.
        case failed(errno: Int32)
    }

    /// Returns the bytes of a regular file, as long as it has no more than `limit` of them.
    ///
    /// - Throws: `Problem`.
    public static func read(_ path: String, upTo limit: Int) throws -> [UInt8] {
        // The system would stop the path at a NUL and open a shorter one.
        guard !path.utf8.contains(0) else {
            throw Problem.failed(errno: EINVAL)
        }
        // A terminal the path leads to would otherwise become the controlling terminal of a program that has none (measured).
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == ENOENT ? Problem.missing : Problem.failed(errno: errno)
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw Problem.failed(errno: errno)
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw Problem.notRegular
        }
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let got = Darwin.read(descriptor, &chunk, chunk.count)
            if got < 0 {
                guard errno == EINTR else {
                    throw Problem.failed(errno: errno)
                }
                continue
            }
            if got == 0 {
                return bytes
            }
            bytes += chunk[..<got]
            // Counted as it is read: a file that grows while it is read is never read whole.
            guard bytes.count <= limit else {
                throw Problem.tooLarge
            }
        }
    }
}
