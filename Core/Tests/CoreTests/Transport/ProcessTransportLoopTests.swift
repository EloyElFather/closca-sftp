// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

private final class LoopRecorder: PacketLoopDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var toSend: [[UInt8]]
    private var arrived: [[UInt8]] = []
    private var ends = 0
    let ended = Latch<String>()

    init(sending packets: [[UInt8]] = []) {
        toSend = packets
    }

    var received: [[UInt8]] {
        lock.withLock { arrived }
    }

    var endCount: Int {
        lock.withLock { ends }
    }

    func nextPacket() -> [UInt8]? {
        lock.withLock { toSend.isEmpty ? nil : toSend.removeFirst() }
    }

    func received(_ packet: [UInt8]) throws {
        lock.withLock { arrived.append(packet) }
    }

    func loopEnded(_ error: (any Error)?) {
        lock.withLock { ends += 1 }
        ended.set(error.map { String(describing: $0) } ?? "clean")
    }
}

private func shell(_ script: String, pipes: HighPipes? = nil) throws -> ProcessTransport {
    let transport: ProcessTransport
    if let pipes {
        transport = try ProcessTransport(
            executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], makePipe: pipes.make)
    } else {
        transport = try ProcessTransport(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
    }
    endIfStuck(transport.process)
    return transport
}

@Suite("Process transport loop", .timeLimit(.minutes(1)), .onOwnThreads)
struct ProcessTransportLoopTests {
    @Test("Reads while it writes, so ten megabytes go through cat without blocking")
    func echoesTenMegabytes() throws {
        let packets = (0..<40).map { index in [UInt8](repeating: UInt8(index), count: 255 * 1_024) }
        let transport = try shell("exec cat")
        let recorder = LoopRecorder(sending: packets)
        transport.start(recorder)
        #expect(waitUntil(seconds: 30) { recorder.received.count == 40 })
        #expect(recorder.received == packets)
        transport.close()
        #expect(recorder.ended.wait(until: Date().addingTimeInterval(10)) == "clean")
        #expect(recorder.endCount == 1)
    }

    @Test("Ends once when it is closed from another thread, and closes its pipes")
    func endsWhenClosed() throws {
        let pipes = HighPipes(lowest: 4_200, size: 100)
        let transport = try shell("exec cat", pipes: pipes)
        let recorder = LoopRecorder()
        transport.start(recorder)
        Thread.detachNewThread { transport.close() }
        #expect(recorder.ended.wait(until: Date().addingTimeInterval(10)) == "clean")
        #expect(pipes.allClosed)
        usleep(100_000)
        #expect(recorder.endCount == 1)
    }

    @Test("Reports a process that ends in the middle of a packet")
    func reportsAnEndInTheMiddleOfAPacket() throws {
        let transport = try shell(#"printf '\000\000\000\010\002\000'"#)
        let recorder = LoopRecorder()
        transport.start(recorder)
        #expect(recorder.ended.wait(until: Date().addingTimeInterval(10)) == String(describing: TransportError.endedMidPacket))
    }

    @Test("Ends with the framing error when a packet declares a length that is not allowed")
    func endsOnABadLength() throws {
        let transport = try shell(#"printf '\000\000\000\000'; exec cat > /dev/null"#)
        let recorder = LoopRecorder()
        transport.start(recorder)
        #expect(recorder.ended.wait(until: Date().addingTimeInterval(10)) == String(describing: DecodeError.emptyPacket))
        #expect(recorder.received.isEmpty)
    }

    @Test("Refuses send and receive once the loop has started")
    func refusesBlockingCallsOnceStarted() throws {
        let transport = try shell("exec cat")
        transport.start(LoopRecorder())
        #expect(throws: TransportError.closed) { try transport.send([1]) }
        #expect(throws: TransportError.closed) { try transport.receive() }
        transport.close()
    }
}
