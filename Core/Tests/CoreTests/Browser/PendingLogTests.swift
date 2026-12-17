// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Pending log", .timeLimit(.minutes(1)))
@MainActor
struct PendingLogTests {
    @MainActor
    private final class Received {
        var deliveries: [LogBuffer] = []
        var lines: [String] {
            deliveries.flatMap { $0.lines.map(\.text) }
        }
    }

    private static func onThread(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            Thread {
                body()
                continuation.resume()
            }.start()
        }
    }

    private static func eventually(seconds: TimeInterval = 30, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @Test("Hands 2,000 lines written over half a second to the main thread in a few deliveries, all in order")
    func joinsLines() async {
        let received = Received()
        let pending = PendingLog(interval: 0.1) { received.deliveries.append($0) }

        let taken = Latch<TimeInterval>()
        await Self.onThread {
            let start = Date()
            for number in 0..<2_000 {
                pending.add("line \(number)")
                if number.isMultiple(of: 4) {
                    usleep(1_000)
                }
            }
            taken.set(Date().timeIntervalSince(start))
        }

        #expect(await Self.eventually { received.lines.count == 2_000 })
        #expect(received.lines == (0..<2_000).map { "line \($0)" })
        // One delivery at once, one for each interval the lines took to come, and the last one.
        let seconds = taken.wait(until: .distantPast) ?? 0
        #expect(received.deliveries.count <= Int(seconds / 0.1) + 2)
        #expect(received.deliveries.allSatisfy { $0.lines.allSatisfy { $0.source == .ssh } })
    }

    @Test("Keeps only the last lines of a flood that comes while the main thread is busy")
    func keepsLastOfFlood() async {
        let received = Received()
        let pending = PendingLog(interval: 0.1) { received.deliveries.append($0) }
        let written = Latch<Bool>()

        // The main thread stays here while the lines come, so nothing is handed over meanwhile.
        Thread {
            for number in 0..<(LogBuffer.maxLines + 1_000) {
                pending.add("line \(number)")
            }
            written.set(true)
        }.start()
        _ = written.wait(until: Date().addingTimeInterval(10))

        #expect(await Self.eventually { !received.deliveries.isEmpty })
        #expect(received.lines.count == LogBuffer.maxLines)
        #expect(received.lines.first == "line 1000")
        #expect(received.lines.last == "line \(LogBuffer.maxLines + 999)")
    }

    @Test("Schedules one delivery for a flood of lines, and the next one waits its turn")
    func schedulesOnce() async {
        let received = Received()
        let delays = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        // An interval no busy Mac reaches between the two deliveries: once it has gone by, the next one is due at once.
        let pending = PendingLog(interval: 60, schedule: { delay, work in
            delays.withLock { $0.append(delay) }
            PendingLog.onMain(delay, work)
        }) { received.deliveries.append($0) }
        let written = Latch<Bool>()

        // The main thread stays here while the lines come, so the first delivery cannot go out meanwhile.
        Thread {
            for number in 0..<1_000 {
                pending.add("line \(number)")
            }
            written.set(true)
        }.start()
        _ = written.wait(until: Date().addingTimeInterval(30))

        #expect(delays.withLock { $0 } == [0])
        #expect(await Self.eventually { received.lines.count == 1_000 })

        await Self.onThread { pending.add("next") }

        let next = delays.withLock { $0 }
        #expect(next.count == 2)
        #expect(next.last.map { $0 > 0 && $0 <= 60_000_000_000 } == true)
        pending.flush()
        #expect(received.lines.last == "next")
    }

    @Test("Hands over what is pending at once when flushed, and nothing twice")
    func flushes() async {
        let received = Received()
        let pending = PendingLog(interval: 10) { received.deliveries.append($0) }
        pending.add("first")
        #expect(await Self.eventually { received.lines == ["first"] })

        await Self.onThread { pending.add("second") }
        pending.flush()

        #expect(received.lines == ["first", "second"])
        try? await Task.sleep(for: .milliseconds(200))
        pending.flush()
        #expect(received.deliveries.count == 2)
    }
}
