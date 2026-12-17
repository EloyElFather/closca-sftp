// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Test("Writes everything when the pipe takes a few bytes at a time")
func writesAllAfterPartialWrites() throws {
    var written: [UInt8] = []

    try PipeIO.writeAll([1, 2, 3, 4, 5, 6, 7], to: 99) { _, pointer, count in
        let accepted = min(count, 3)
        written += UnsafeRawBufferPointer(start: pointer, count: accepted)
        return accepted
    }

    #expect(written == [1, 2, 3, 4, 5, 6, 7])
}

@Test("Writes again after an interruption")
func writesAgainAfterInterruption() throws {
    var written: [UInt8] = []
    var calls = 0

    try PipeIO.writeAll([1, 2, 3], to: 99) { _, pointer, count in
        calls += 1
        if calls == 1 {
            errno = EINTR
            return -1
        }
        written += UnsafeRawBufferPointer(start: pointer, count: count)
        return count
    }

    #expect(written == [1, 2, 3])
}

@Test("Reports a pipe with no reader as closed")
func writeToBrokenPipeThrowsClosed() {
    #expect(throws: TransportError.closed) {
        try PipeIO.writeAll([1, 2, 3], to: 99) { _, _, _ in
            errno = EPIPE
            return -1
        }
    }
}

@Test("Reports any other write failure with its error number")
func writeFailureThrowsErrorNumber() {
    #expect(throws: TransportError.systemCallFailed(errno: EIO)) {
        try PipeIO.writeAll([1, 2, 3], to: 99) { _, _, _ in
            errno = EIO
            return -1
        }
    }
}

@Test("Fails instead of spinning when the pipe takes nothing")
func writeThatTakesNothingThrows() {
    #expect(throws: TransportError.closed) {
        try PipeIO.writeAll([1, 2, 3], to: 99) { _, _, _ in 0 }
    }
}

@Test("Writes nothing for an empty buffer")
func writesNothingForEmptyBuffer() throws {
    var calls = 0
    try PipeIO.writeAll([], to: 99) { _, _, _ in
        calls += 1
        return 0
    }
    #expect(calls == 0)
}

@Test("Reads the bytes that are available, never asking for more than fit")
func readsAvailableBytes() throws {
    var requested = 0

    let bytes = try PipeIO.readChunk(from: 99, upTo: 8) { _, pointer, capacity in
        requested = capacity
        let source: [UInt8] = [0x41, 0x42, 0x43]
        source.withUnsafeBytes { pointer?.copyMemory(from: $0.baseAddress!, byteCount: 3) }
        return 3
    }

    #expect(bytes == [0x41, 0x42, 0x43])
    #expect(requested == 8)
}

@Test("Reads again after an interruption")
func readsAgainAfterInterruption() throws {
    var calls = 0

    let bytes = try PipeIO.readChunk(from: 99, upTo: 8) { _, pointer, _ in
        calls += 1
        if calls == 1 {
            errno = EINTR
            return -1
        }
        pointer?.storeBytes(of: 0x5A, as: UInt8.self)
        return 1
    }

    #expect(bytes == [0x5A])
}

@Test("Returns no bytes at the end of the stream")
func readsNothingAtEndOfStream() throws {
    let bytes = try PipeIO.readChunk(from: 99, upTo: 8) { _, _, _ in 0 }
    #expect(bytes.isEmpty)
}

@Test("Reports a read failure with its error number")
func readFailureThrowsErrorNumber() {
    #expect(throws: TransportError.systemCallFailed(errno: EBADF)) {
        try PipeIO.readChunk(from: 99, upTo: 8) { _, _, _ in
            errno = EBADF
            return -1
        }
    }
}

@Test("Returns the two ends of a new pipe")
func makesPipe() throws {
    let pipe = try PipeIO.makePipe { descriptors in
        descriptors?[0] = 7
        descriptors?[1] = 8
        return 0
    }

    #expect(pipe.readEnd == 7)
    #expect(pipe.writeEnd == 8)
}

@Test("Reports that the system has no descriptors left for a pipe")
func pipeFailureThrows() {
    #expect(throws: TransportError.systemCallFailed(errno: EMFILE)) {
        try PipeIO.makePipe { _ in
            errno = EMFILE
            return -1
        }
    }
}
