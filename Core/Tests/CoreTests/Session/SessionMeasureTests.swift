// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import os
import Testing
@testable import Core

@Suite(
    "Measures of the session",
    .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil),
    .enabled(if: TemporarySSHD.isAvailable),
    .onOwnThreads
)
struct SessionMeasureTests {
    private struct Result {
        let bytesPerSecond: Double
        let idle: Double
        let browsing: [Double]
    }

    // Reads a large file through the link with the session's own pipelining, and asks STAT every half second meanwhile.
    private static func measure(roundTrip: Double, bytesPerSecond: Double, buffer: Int, seconds: Double = 8) throws -> Result {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let link = try SimulatedLink(target: server.port, roundTrip: roundTrip, bytesPerSecond: bytesPerSecond, buffer: buffer)
        defer { link.stop() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("measure-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 4 << 30)
        try handle.close()

        let transport = try ProcessTransport(
            executableURL: server.sshProgram,
            arguments: ["-o", "BatchMode=yes", "-o", "HostKeyAlias=[127.0.0.1]:\(server.port)",
                        "-p", String(link.port), "-s", "--", "127.0.0.1", "sftp"]
        )
        endIfStuck(transport.process)
        let session = try SFTPSession(transport: transport)
        defer { session.close() }

        var idle: [Double] = []
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = try session.attributes(of: Array("/".utf8))
            idle.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
        }

        let inbox = ReplyInbox()
        let path = Array(file.path.utf8)
        session.send({ .open(id: $0, path: path, flags: [.read], attributes: FileAttributes()) }, priority: .control, to: inbox, tag: 0)
        guard case .success(.handle(_, let fileHandle)) = inbox.next(until: .now() + 30)?.result else {
            throw TransportError.closed
        }

        let browsing = OSAllocatedUnfairLock(initialState: [Double]())
        let done = Latch<Void>()
        let finished = OSAllocatedUnfairLock(initialState: false)
        Thread.detachNewThread {
            usleep(1_000_000)
            while !finished.withLock({ $0 }) {
                let start = DispatchTime.now().uptimeNanoseconds
                guard (try? session.attributes(of: Array("/".utf8))) != nil else {
                    break
                }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
                browsing.withLock { $0.append(elapsed) }
                usleep(500_000)
            }
            done.set(())
        }

        let chunk: UInt32 = 32_768
        var offset: UInt64 = 0
        for _ in 0..<512 {
            session.send({ .read(id: $0, handle: fileHandle, offset: offset, length: chunk) }, priority: .data, to: inbox, tag: 1)
            offset += UInt64(chunk)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let warm = start + 1_000_000_000
        let end = start + UInt64(seconds * 1e9)
        var counted = 0
        while DispatchTime.now().uptimeNanoseconds < end {
            guard let reply = inbox.next(until: .now() + 5) else {
                break
            }
            if case .success(.data(_, let data)) = reply.result, DispatchTime.now().uptimeNanoseconds >= warm {
                counted += data.count
            }
            session.send({ .read(id: $0, handle: fileHandle, offset: offset, length: chunk) }, priority: .data, to: inbox, tag: 1)
            offset += UInt64(chunk)
        }
        finished.withLock { $0 = true }
        _ = done.wait(until: Date().addingTimeInterval(10))
        return Result(
            bytesPerSecond: Double(counted) / (seconds - 1),
            idle: idle.sorted()[1],
            browsing: browsing.withLock { $0 }.sorted()
        )
    }

    private static func report(_ title: String, _ result: Result) {
        let median = result.browsing.isEmpty ? .nan : result.browsing[result.browsing.count / 2]
        print(String(
            format: "MEASURE %@: %.2f MB/s; browsing idle %.0f ms, while reading median %.0f ms, max %.0f ms (%d probes)",
            title, result.bytesPerSecond / 1e6, result.idle * 1000, median * 1000,
            (result.browsing.last ?? .nan) * 1000, result.browsing.count
        ))
    }

    @Test("Measures browsing while reading on a slow, near link")
    func measuresBrowsingOnASlowLink() throws {
        let result = try Self.measure(roundTrip: 0.02, bytesPerSecond: 5_000_000, buffer: 256 * 1_024)
        Self.report("20 ms, 5 MB/s", result)
        #expect(result.bytesPerSecond >= 4_800_000)
        #expect(result.browsing.isEmpty == false)
        #expect(result.browsing[result.browsing.count / 2] < 0.1)
    }

    @Test("Measures browsing while reading on a far link without a cap")
    func measuresBrowsingOnAFarLink() throws {
        let result = try Self.measure(roundTrip: 0.06, bytesPerSecond: 0, buffer: 4 * 1_024 * 1_024)
        Self.report("60 ms, no cap", result)
        #expect(result.bytesPerSecond >= 25_000_000)
        #expect(result.browsing.isEmpty == false)
        #expect(result.browsing[result.browsing.count / 2] < 0.2)
    }
}
