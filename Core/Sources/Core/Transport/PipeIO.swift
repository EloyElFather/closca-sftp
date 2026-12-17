// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// The system calls a transport makes on its pipes, with the checks and retries they need.
///
/// The system calls are parameters so that tests can replace them and force
/// failures, partial writes and interruptions, which real pipes rarely produce.
enum PipeIO {
    typealias SystemWrite = (Int32, UnsafeRawPointer?, Int) -> Int
    typealias SystemRead = (Int32, UnsafeMutableRawPointer?, Int) -> Int
    typealias SystemPipe = (UnsafeMutablePointer<Int32>?) -> Int32

    /// The two descriptors of a pipe: what is written to one is read from the other.
    typealias PipeEnds = (readEnd: Int32, writeEnd: Int32)

    /// Creates a pipe.
    ///
    /// Foundation's `Pipe()` is not used because it cannot fail: when the system has no
    /// descriptors left it hands back descriptor 0, which is this program's own standard input.
    ///
    /// - Throws: `TransportError.systemCallFailed` if the pipe cannot be created.
    static func makePipe(using pipe: SystemPipe = Darwin.pipe) throws -> PipeEnds {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else {
            throw TransportError.systemCallFailed(errno: errno)
        }
        return (readEnd: descriptors[0], writeEnd: descriptors[1])
    }

    /// Writes all the bytes, continuing after partial writes and interruptions.
    ///
    /// - Throws: `TransportError.closed` if nobody reads the pipe any more, or
    ///   `TransportError.systemCallFailed` for any other failure.
    static func writeAll(
        _ bytes: [UInt8],
        to descriptor: Int32,
        using write: SystemWrite = Darwin.write
    ) throws {
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let result = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if result > 0 {
                    offset += result
                    continue
                }
                // Read errno before anything else can overwrite it.
                let code = errno
                if result < 0 && code == EINTR {
                    continue
                }
                if result == 0 || code == EPIPE {
                    throw TransportError.closed
                }
                throw TransportError.systemCallFailed(errno: code)
            }
        }
    }

    /// Reads the bytes available right now, up to `capacity`, waiting if there are none yet.
    ///
    /// Returns an empty array at the end of the stream.
    ///
    /// - Throws: `TransportError.systemCallFailed` if the read fails.
    static func readChunk(
        from descriptor: Int32,
        upTo capacity: Int,
        using read: SystemRead = Darwin.read
    ) throws -> [UInt8] {
        try [UInt8](unsafeUninitializedCapacity: capacity) { buffer, count in
            while true {
                let result = read(descriptor, buffer.baseAddress, capacity)
                if result >= 0 {
                    count = result
                    return
                }
                let code = errno
                if code != EINTR {
                    throw TransportError.systemCallFailed(errno: code)
                }
            }
        }
    }
}
