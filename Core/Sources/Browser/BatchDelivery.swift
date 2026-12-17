// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Gathers what a thread produces and hands it to the main thread, at most once every `interval`.
///
/// A server that sends a million small batches cannot flood the window with a million
/// updates: whatever comes between two deliveries goes out in one. The first delivery after
/// a quiet spell goes out at once, so that the first rows show without delay.
public final class BatchDelivery<Element: Sendable>: Sendable {
    private struct State: Sendable {
        var pending: [Element] = []
        var isScheduled = false
        // When the last delivery went out, in nanoseconds since the Mac started: changing the clock does not move it.
        var lastDelivery: UInt64?
    }

    private let interval: UInt64
    private let deliver: @MainActor @Sendable ([Element]) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Creates a delivery that hands what it gathers to `deliver`, on the main thread.
    public init(interval: TimeInterval = 0.1, deliver: @escaping @MainActor @Sendable ([Element]) -> Void) {
        self.interval = UInt64(max(0, interval) * 1_000_000_000)
        self.deliver = deliver
    }

    /// Adds elements behind the ones pending, and makes sure a delivery is on its way.
    public func add(_ elements: [Element]) {
        guard !elements.isEmpty else {
            return
        }
        let interval = interval
        let delay: UInt64? = state.withLock { state in
            state.pending += elements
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
            DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) {
                MainActor.assumeIsolated { self.deliverPending(endingSchedule: true) }
            }
        }
    }

    /// Hands over what is pending now, and returns once it has been handed over.
    ///
    /// From another thread it waits for the main thread, so the main thread must never wait
    /// for that thread meanwhile.
    public func flush() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { deliverPending(endingSchedule: false) }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated { deliverPending(endingSchedule: false) }
            }
        }
    }

    // Takes what is pending on the main thread, so that deliveries go out in the order the elements came.
    @MainActor
    private func deliverPending(endingSchedule: Bool) {
        let batch: [Element] = state.withLock { state in
            if endingSchedule {
                state.isScheduled = false
            }
            let batch = state.pending
            state.pending.removeAll()
            if !batch.isEmpty {
                state.lastDelivery = DispatchTime.now().uptimeNanoseconds
            }
            return batch
        }
        if !batch.isEmpty {
            deliver(batch)
        }
    }
}
