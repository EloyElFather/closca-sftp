// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// Makes pipes whose descriptors have numbers in a block of 200 that nobody else is ever given.
///
/// Other tests open and close descriptors at the same time, and the system reuses numbers and
/// even the identity of a closed pipe, so a leak is told by a number of the block still open.
final class HighPipes: @unchecked Sendable {
    private static let blockSize: Int32 = 200
    private let lowest: Int32
    private let size: Int32
    private let lock = NSLock()
    private var pipes = 0

    /// Takes the block of this number, from 3000 on; each test takes one of its own.
    init(block: Int32) {
        lowest = 3_000 + Self.blockSize * block
        size = Self.blockSize
    }

    /// Takes the numbers from `lowest` on, `size` of them; they must not overlap any other test's.
    init(lowest: Int32, size: Int32) {
        self.lowest = lowest
        self.size = size
    }

    /// Makes a pipe and moves both ends into the block.
    func make() throws -> PipeIO.PipeEnds {
        let ends = try PipeIO.makePipe()
        let read = fcntl(ends.readEnd, F_DUPFD, lowest)
        let write = fcntl(ends.writeEnd, F_DUPFD, lowest)
        close(ends.readEnd)
        close(ends.writeEnd)
        guard read >= 0, write >= 0 else {
            if read >= 0 {
                close(read)
            }
            if write >= 0 {
                close(write)
            }
            throw TransportError.systemCallFailed(errno: EMFILE)
        }
        lock.withLock { pipes += 1 }
        return (readEnd: read, writeEnd: write)
    }

    /// How many pipes it made.
    var count: Int {
        lock.withLock { pipes }
    }

    /// Tells whether every descriptor of the block is closed; it looks for 5 seconds, since a reader may still be closing its end.
    var allClosed: Bool {
        waitUntil(seconds: 5) { (lowest..<lowest + size).allSatisfy { fcntl($0, F_GETFD) == -1 } }
    }
}
