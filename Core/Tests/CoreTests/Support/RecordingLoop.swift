// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// Wraps a real packet loop and records every packet the session writes through it, so that a test can count what was asked.
final class RecordingLoop: PacketLoop, @unchecked Sendable {
    private let inner: any PacketLoop
    private let lock = NSLock()
    private var recorded: [[UInt8]] = []

    init(_ inner: any PacketLoop) {
        self.inner = inner
    }

    /// The packets written so far, without their length.
    var sent: [[UInt8]] {
        lock.withLock { recorded }
    }

    /// The READ requests written so far: their offsets and lengths.
    var reads: [(offset: UInt64, length: UInt32)] {
        sent.compactMap(Self.read)
    }

    /// The WRITE requests written so far: their offsets and how many bytes each carried.
    var writes: [(offset: UInt64, count: Int)] {
        sent.compactMap(Self.write)
    }

    func start(_ delegate: any PacketLoopDelegate) {
        inner.start(Recorder(delegate: delegate, owner: self))
    }

    func wake() {
        inner.wake()
    }

    func close() {
        inner.close()
    }

    fileprivate func record(_ packet: [UInt8]) {
        lock.withLock { recorded.append(packet) }
    }

    static func read(_ packet: [UInt8]) -> (offset: UInt64, length: UInt32)? {
        var reader = ByteReader(packet)
        guard (try? reader.readUInt8()) == 5, (try? reader.readUInt32()) != nil, (try? reader.readString()) != nil,
              let offset = try? reader.readUInt64(), let length = try? reader.readUInt32() else {
            return nil
        }
        return (offset, length)
    }

    static func write(_ packet: [UInt8]) -> (offset: UInt64, count: Int)? {
        var reader = ByteReader(packet)
        guard (try? reader.readUInt8()) == 6, (try? reader.readUInt32()) != nil, (try? reader.readString()) != nil,
              let offset = try? reader.readUInt64(), let data = try? reader.readString() else {
            return nil
        }
        return (offset, data.count)
    }
}

private final class Recorder: PacketLoopDelegate, @unchecked Sendable {
    private let delegate: any PacketLoopDelegate
    private let owner: RecordingLoop

    init(delegate: any PacketLoopDelegate, owner: RecordingLoop) {
        self.delegate = delegate
        self.owner = owner
    }

    func nextPacket() -> [UInt8]? {
        let packet = delegate.nextPacket()
        if let packet {
            owner.record(packet)
        }
        return packet
    }

    func received(_ packet: [UInt8]) throws {
        try delegate.received(packet)
    }

    func loopEnded(_ error: (any Error)?) {
        delegate.loopEnded(error)
    }
}
