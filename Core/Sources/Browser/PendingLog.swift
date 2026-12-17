// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Gathers the lines `ssh` writes, on the thread that reads them, and hands them to the main thread at most once every `interval`.
///
/// What waits is kept in a `LogBuffer`, so a flood of lines keeps only the last ones, as the log would.
final class PendingLog: Sendable {
    private struct State: Sendable {
        var pending = LogBuffer()
        var isScheduled = false
        // When the last delivery went out, in nanoseconds since the Mac started: changing the clock does not move it.
        var lastDelivery: UInt64?
    }

    /// Runs `work` on the main thread once `delay` nanoseconds have passed.
    typealias Schedule = @Sendable (_ delay: UInt64, _ work: @escaping @MainActor @Sendable () -> Void) -> Void

    /// Schedules work on the main queue.
    static let onMain: Schedule = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) {
            MainActor.assumeIsolated { work() }
        }
    }

    private let interval: UInt64
    private let schedule: Schedule
    private let deliver: @MainActor @Sendable (LogBuffer) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Creates a log that hands what it gathers to `deliver`, on the main thread, through `schedule`.
    init(
        interval: TimeInterval = 0.1,
        schedule: @escaping Schedule = PendingLog.onMain,
        deliver: @escaping @MainActor @Sendable (LogBuffer) -> Void
    ) {
        self.interval = UInt64(max(0, interval) * 1_000_000_000)
        self.schedule = schedule
        self.deliver = deliver
    }

    /// Adds a line of `ssh`, and makes sure a delivery is on its way.
    func add(_ line: String) {
        let interval = interval
        let delay: UInt64? = state.withLock { state in
            state.pending.append(line, from: .ssh)
            guard !state.isScheduled else {
                return nil
            }
            state.isScheduled = true
            let now = DispatchTime.now().uptimeNanoseconds
            guard let last = state.lastDelivery, last + interval > now else {
                return 0
            }
            return last + interval - now
        }
        if let delay {
            schedule(delay) { self.deliverPending(endingSchedule: true) }
        }
    }

    /// Hands over what is pending now, so that what the program says next comes after it.
    @MainActor
    func flush() {
        deliverPending(endingSchedule: false)
    }

    @MainActor
    private func deliverPending(endingSchedule: Bool) {
        let lines: LogBuffer = state.withLock { state in
            if endingSchedule {
                state.isScheduled = false
            }
            let lines = state.pending
            state.pending = LogBuffer()
            if !lines.lines.isEmpty {
                state.lastDelivery = DispatchTime.now().uptimeNanoseconds
            }
            return lines
        }
        if !lines.lines.isEmpty {
            deliver(lines)
        }
    }
}
