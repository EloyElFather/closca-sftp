// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Connection cancellation", .onOwnThreads)
struct ConnectionCancellationTests {
    private final class Counter: Sendable {
        private let value = OSAllocatedUnfairLock(initialState: 0)

        func add() {
            value.withLock { $0 += 1 }
        }

        var count: Int {
            value.withLock { $0 }
        }
    }

    private struct LaunchFailure: Error {}

    // Begins a connection that is launched at once, and that `end` ends.
    private func begin(
        with cancellation: ConnectionCancellation,
        endedBy end: @escaping @Sendable () -> Void
    ) throws {
        try #require(try cancellation.begin(launching: {}, endedBy: { _ in end }) != nil)
    }

    private func waitUntilGivenUp(_ cancellation: ConnectionCancellation) {
        let deadline = Date().addingTimeInterval(10)
        while !cancellation.isCancelled, Date() < deadline {
            usleep(1000)
        }
        // Long enough for whoever gave it up to be waiting for the launch.
        usleep(100_000)
    }

    @Test("Is not given up until it is told to")
    func startsNotGivenUp() {
        let cancellation = ConnectionCancellation()
        #expect(!cancellation.isCancelled)

        cancellation.cancel()

        #expect(cancellation.isCancelled)
    }

    @Test("Hands back what was launched")
    func handsBackWhatWasLaunched() throws {
        let cancellation = ConnectionCancellation()

        let begun = try cancellation.begin(launching: { 7 }, endedBy: { _ in {} })

        #expect(begun == 7)
    }

    @Test("Ends the connection it was handed, and only once")
    func endsConnectionOnce() throws {
        let cancellation = ConnectionCancellation()
        let ended = Counter()
        try begin(with: cancellation) { ended.add() }
        #expect(ended.count == 0)

        cancellation.cancel()
        #expect(ended.count == 1)

        cancellation.cancel()
        #expect(ended.count == 1)
    }

    @Test("Ends every connection it was handed")
    func endsEveryConnection() throws {
        let cancellation = ConnectionCancellation()
        let first = Counter()
        let second = Counter()
        try begin(with: cancellation) { first.add() }
        try begin(with: cancellation) { second.add() }

        cancellation.cancel()

        #expect(first.count == 1)
        #expect(second.count == 1)
    }

    @Test("Launches nothing once it has been given up")
    func launchesNothingOnceGivenUp() throws {
        let cancellation = ConnectionCancellation()
        let launched = Counter()
        cancellation.cancel()

        let begun = try cancellation.begin(
            launching: {
                launched.add()
                return 7
            },
            endedBy: { _ in {} }
        )

        #expect(begun == nil)
        #expect(launched.count == 0)
    }

    @Test("Waits for a connection that is being launched, and ends it")
    func waitsForLaunch() throws {
        let cancellation = ConnectionCancellation()
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let started = Latch<Bool>()
        let proceed = Latch<Bool>()
        let givenUp = Latch<Bool>()
        Thread.detachNewThread {
            _ = try? cancellation.begin(
                launching: {
                    started.set(true)
                    _ = proceed.wait(until: Date().addingTimeInterval(10))
                    events.withLock { $0.append("launched") }
                },
                endedBy: { _ in { events.withLock { $0.append("ended") } } }
            )
        }
        try #require(started.wait(until: Date().addingTimeInterval(10)) == true)
        Thread.detachNewThread {
            cancellation.cancel()
            events.withLock { $0.append("given up") }
            givenUp.set(true)
        }
        waitUntilGivenUp(cancellation)

        proceed.set(true)

        #expect(givenUp.wait(until: Date().addingTimeInterval(10)) == true)
        #expect(events.withLock { $0 } == ["launched", "ended", "given up"])
    }

    @Test("Keeps nobody waiting for a connection that could not be launched, and ends nothing")
    func keepsNobodyWaitingForFailedLaunch() throws {
        let cancellation = ConnectionCancellation()
        let ended = Counter()
        let started = Latch<Bool>()
        let proceed = Latch<Bool>()
        let failed = Latch<Bool>()
        let givenUp = Latch<Bool>()
        Thread.detachNewThread {
            do {
                _ = try cancellation.begin(
                    launching: {
                        started.set(true)
                        _ = proceed.wait(until: Date().addingTimeInterval(10))
                        throw LaunchFailure()
                    },
                    endedBy: { _ in { ended.add() } }
                )
                failed.set(false)
            } catch {
                failed.set(error is LaunchFailure)
            }
        }
        try #require(started.wait(until: Date().addingTimeInterval(10)) == true)
        Thread.detachNewThread {
            cancellation.cancel()
            givenUp.set(true)
        }
        waitUntilGivenUp(cancellation)

        proceed.set(true)

        #expect(failed.wait(until: Date().addingTimeInterval(10)) == true)
        #expect(givenUp.wait(until: Date().addingTimeInterval(10)) == true)
        #expect(ended.count == 0)
    }

    @Test("Waits for nothing, and ends nothing, when a connection could not be launched earlier")
    func waitsForNothingAfterFailedLaunch() throws {
        let cancellation = ConnectionCancellation()
        let ended = Counter()

        #expect(throws: LaunchFailure.self) {
            _ = try cancellation.begin(launching: { throw LaunchFailure() }, endedBy: { _ in { ended.add() } })
        }
        let givenUp = Latch<Bool>()
        Thread.detachNewThread {
            cancellation.cancel()
            givenUp.set(true)
        }

        #expect(givenUp.wait(until: Date().addingTimeInterval(10)) == true)
        #expect(ended.count == 0)
    }

    @Test("Keeps waiting whoever gives it up while somebody else is ending its connections")
    func keepsSecondCallerWaiting() throws {
        let cancellation = ConnectionCancellation()
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let ending = Latch<Bool>()
        let proceed = Latch<Bool>()
        let givenUp = [Latch<Bool>(), Latch<Bool>()]
        try begin(with: cancellation) {
            ending.set(true)
            _ = proceed.wait(until: Date().addingTimeInterval(10))
            events.withLock { $0.append("ended") }
        }
        Thread.detachNewThread {
            cancellation.cancel()
            events.withLock { $0.append("given up") }
            givenUp[0].set(true)
        }
        try #require(ending.wait(until: Date().addingTimeInterval(10)) == true)
        Thread.detachNewThread {
            cancellation.cancel()
            events.withLock { $0.append("given up") }
            givenUp[1].set(true)
        }
        // Long enough for the second one to come back, if it did not wait.
        usleep(100_000)

        proceed.set(true)

        #expect(givenUp[0].wait(until: Date().addingTimeInterval(10)) == true)
        #expect(givenUp[1].wait(until: Date().addingTimeInterval(10)) == true)
        #expect(events.withLock { $0 } == ["ended", "given up", "given up"])
    }

    @Test("Ends a connection without holding its lock, so that what ends it can ask about it")
    func endsOutsideLock() throws {
        let cancellation = ConnectionCancellation()
        let seen = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        try begin(with: cancellation) { seen.withLock { $0.append(cancellation.isCancelled) } }

        cancellation.cancel()

        #expect(seen.withLock { $0 } == [true])
    }
}
