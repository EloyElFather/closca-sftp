// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Batch delivery", .timeLimit(.minutes(1)))
@MainActor
struct BatchDeliveryTests {
    private final class Recorder {
        var batches: [[Int]] = []
        var times: [Date] = []
    }

    private static func recording(interval: TimeInterval) -> (BatchDelivery<Int>, Recorder) {
        let recorder = Recorder()
        let delivery = BatchDelivery<Int>(interval: interval) { batch in
            recorder.batches.append(batch)
            recorder.times.append(Date())
        }
        return (delivery, recorder)
    }

    // Runs the body on a thread of its own, as a worker would, and waits for it to end.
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

    @Test("Joins 10,000 rows given over half a second into a few deliveries, all of them in order")
    func joinsRows() async throws {
        let (delivery, recorder) = Self.recording(interval: 0.1)

        let taken = Latch<TimeInterval>()
        await Self.onThread {
            delivery.add([0])
            // The first row goes at once: by the time the main thread runs this, it has been delivered.
            DispatchQueue.main.sync {}
            let start = Date()
            for number in 1..<10_000 {
                delivery.add([number])
                if number % 100 == 99 {
                    Thread.sleep(until: start.addingTimeInterval(Double(number + 1) / 20_000))
                }
            }
            taken.set(Date().timeIntervalSince(start))
            delivery.flush()
        }
        let seconds = try #require(taken.wait(until: .distantPast))

        #expect(recorder.batches.first == [0])
        #expect(recorder.batches.count >= 2)
        // One delivery at once, one for each interval the rows took to come, and the last one.
        #expect(recorder.batches.count <= Int(seconds / 0.1) + 2)
        #expect(recorder.batches.flatMap { $0 } == Array(0..<10_000))
        let gaps = zip(recorder.times.dropLast(), recorder.times.dropFirst().dropLast()).map { $1.timeIntervalSince($0) }
        #expect(gaps.allSatisfy { $0 >= 0.08 })
    }

    @Test("Hands over the first rows at once")
    func deliversFirstAtOnce() async {
        let (delivery, recorder) = Self.recording(interval: 10)

        await Self.onThread { delivery.add([1]) }

        #expect(await Self.eventually(seconds: 1) { recorder.batches == [[1]] })
    }

    @Test("Hands over what is pending when flushed, and returns once it is handed over")
    func flushes() async throws {
        // Counted under a lock, so that the thread that flushes can look without going through the main thread.
        let delivered = OSAllocatedUnfairLock(initialState: [[Int]]())
        let delivery = BatchDelivery<Int>(interval: 10) { batch in
            delivered.withLock { $0.append(batch) }
        }
        await Self.onThread { delivery.add([1]) }
        #expect(await Self.eventually { delivered.withLock { $0 } == [[1]] })
        let seenOnReturn = Latch<[[Int]]>()

        await Self.onThread {
            delivery.add([2, 3])
            delivery.flush()
            seenOnReturn.set(delivered.withLock { $0 })
        }

        #expect(seenOnReturn.wait(until: Date()) == [[1], [2, 3]])
    }

    @Test("Flushes from the main thread too")
    func flushesOnMainThread() {
        let (delivery, recorder) = Self.recording(interval: 10)

        delivery.add([1])
        delivery.flush()

        #expect(recorder.batches == [[1]])
    }

    @Test("Hands over nothing when there is nothing to hand over")
    func deliversNothingEmpty() async throws {
        let (delivery, recorder) = Self.recording(interval: 0.05)
        delivery.flush()
        delivery.add([])
        try await Task.sleep(for: .milliseconds(200))
        #expect(recorder.batches.isEmpty)

        await Self.onThread {
            delivery.add([1])
            delivery.add([2])
            delivery.flush()
        }
        try await Task.sleep(for: .milliseconds(300))

        #expect(recorder.batches.flatMap { $0 } == [1, 2])
        #expect(!recorder.batches.contains { $0.isEmpty })
    }

    @Test("Keeps handing over what comes after a flush")
    func deliversAfterFlush() async {
        let (delivery, recorder) = Self.recording(interval: 0.05)

        await Self.onThread {
            delivery.add([1])
            delivery.flush()
            delivery.add([2])
        }

        #expect(await Self.eventually { recorder.batches.flatMap { $0 } == [1, 2] })
    }
}
