// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Worker", .timeLimit(.minutes(1)))
struct WorkerTests {
    private struct Failed: Error, Equatable {}

    // State that only the jobs of one worker touch, so that a race shows up as a wrong count.
    private final class Box<Value>: @unchecked Sendable {
        var value: Value

        init(_ value: Value) {
            self.value = value
        }
    }

    private static func threadID() -> UInt64 {
        var id: UInt64 = 0
        pthread_threadid_np(nil, &id)
        return id
    }

    // Starts a job that holds the worker until the gate opens, and waits until it is running.
    private static func hold(_ worker: Worker, until gate: Latch<Bool>) throws -> Task<Int, any Error> {
        let started = Latch<Bool>()
        let held = Task {
            try await worker.run {
                started.set(true)
                _ = gate.wait(until: Date().addingTimeInterval(20))
                return 1
            }
        }
        try #require(started.wait(until: Date().addingTimeInterval(10)) == true)
        return held
    }

    @Test("Returns what the job returns, and throws what it throws")
    func returnsResult() async throws {
        let worker = Worker(name: "test")

        #expect(try await worker.run { 42 } == 42)
        await #expect(throws: Failed()) {
            try await worker.run { throw Failed() }
        }
        #expect(try await worker.run { "still working" } == "still working")
    }

    @Test("Runs 1,000 jobs given from 8 tasks at once one at a time, all on its own named thread")
    func runsOneAtATime() async throws {
        let worker = Worker(name: "worker-test")
        let count = Box(0)
        let inside = Box(false)
        let overlaps = Box(0)
        let threads = Box(Set<UInt64>())
        let elsewhere = Box(0)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<125 {
                        try await worker.run {
                            if inside.value {
                                overlaps.value += 1
                            }
                            inside.value = true
                            count.value += 1
                            threads.value.insert(Self.threadID())
                            if Thread.isMainThread || Thread.current.name != "worker-test" {
                                elsewhere.value += 1
                            }
                            inside.value = false
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        #expect(count.value == 1000)
        #expect(overlaps.value == 0)
        #expect(threads.value.count == 1)
        #expect(elsewhere.value == 0)
    }

    @Test("Runs the jobs in the order they were given")
    func keepsOrder() async throws {
        let worker = Worker(name: "test")
        let gate = Latch<Bool>()
        let held = try Self.hold(worker, until: gate)
        let order = Box<[Int]>([])
        var tasks: [Task<Void, any Error>] = []

        for number in 1...20 {
            tasks.append(Task { try await worker.run { order.value.append(number) } })
            try #require(waitUntil { worker.waitingCount == number })
        }
        gate.set(true)
        _ = try await held.value
        for task in tasks {
            try await task.value
        }

        #expect(order.value == Array(1...20))
    }

    @Test("Keeps the main thread free while a job given from it blocks")
    func keepsMainThreadFree() async throws {
        let worker = Worker(name: "test")

        // The job waits for the main thread to run something, which it can only while giving the job does not block it.
        // The wait only keeps the test from hanging: 30 s, as the others, since on a busy Mac the main thread answers late.
        let answered = try await Task { @MainActor in
            try await worker.run {
                let ran = Latch<Bool>()
                DispatchQueue.main.async { ran.set(true) }
                return ran.wait(until: Date().addingTimeInterval(30)) ?? false
            }
        }.value

        #expect(answered)
    }

    @Test("Runs a job at once while every thread of the background queue is busy")
    func runsWithBusyBackgroundQueue() async throws {
        let busy = BusyBackgroundQueue()
        defer { busy.release() }
        let worker = Worker(name: "test")
        let start = Date()

        // Measured inside the job: the task of the test may wait longer for a thread to go on in.
        let (waited, wasBusy) = try await worker.run { (Date().timeIntervalSince(start), busy.isBusy) }

        #expect(waited < 1)
        #expect(wasBusy)
    }

    @Test("Shut down, finishes the job it runs and refuses the ones that wait and any later one")
    func shutsDown() async throws {
        let worker = Worker(name: "test")
        let gate = Latch<Bool>()
        let held = try Self.hold(worker, until: gate)
        let second = Task { try await worker.run { 2 } }
        try #require(waitUntil { worker.waitingCount == 1 })
        let third = Task { try await worker.run { 3 } }
        try #require(waitUntil { worker.waitingCount == 2 })

        worker.shutDown()

        await #expect(throws: WorkerError.shutDown) { try await second.value }
        await #expect(throws: WorkerError.shutDown) { try await third.value }
        gate.set(true)
        #expect(try await held.value == 1)
        await #expect(throws: WorkerError.shutDown) { try await worker.run { 4 } }
        worker.shutDown()
        #expect(waitUntil(seconds: 2) { worker.thread.isFinished })
    }

    @Test("Ends its thread when it is let go")
    func endsWhenReleased() async throws {
        var used: Worker? = Worker(name: "test")
        let usedThread = try #require(used?.thread)
        _ = try await used?.run { 1 }
        var unused: Worker? = Worker(name: "test")
        let unusedThread = try #require(unused?.thread)

        used = nil
        unused = nil

        #expect(waitUntil(seconds: 2) { usedThread.isFinished && unusedThread.isFinished })
    }

    @Test("Tells whether it is called from its own thread")
    func tellsCurrent() async throws {
        let worker = Worker(name: "test")
        let other = Worker(name: "other")

        #expect(!worker.isCurrent)
        #expect(try await worker.run { worker.isCurrent })
        #expect(try await worker.run { !other.isCurrent })
    }

    @Test("Keeps a confined value from one job to the next on its worker")
    func keepsConfinedValue() async throws {
        let worker = Worker(name: "test")
        let confined = Confined<[UInt8]>(on: worker)

        #expect(try await worker.run { confined.value } == nil)
        try await worker.run { confined.value = [1, 2] }
        #expect(try await worker.run { confined.value } == [1, 2])
    }

    @Test("Stops the program that reads a confined value from another thread")
    func refusesConfinedRead() async {
        await #expect(processExitsWith: .failure) {
            let confined = Confined<Int>(on: Worker(name: "test"))
            _ = confined.value
        }
    }

    @Test("Stops the program that writes a confined value from another thread")
    func refusesConfinedWrite() async {
        await #expect(processExitsWith: .failure) {
            let confined = Confined<Int>(on: Worker(name: "test"))
            confined.value = 1
        }
    }

    @Test("Raises a stop flag once, for every thread")
    func raisesStopFlag() async throws {
        let worker = Worker(name: "test")
        let flag = StopFlag()

        #expect(!flag.isStopped)
        #expect(try await worker.run { flag.isStopped } == false)
        flag.stop()
        flag.stop()
        #expect(flag.isStopped)
        #expect(try await worker.run { flag.isStopped })
    }
}
