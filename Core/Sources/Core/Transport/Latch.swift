// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Holds a value that one thread sets and other threads wait for.
public final class Latch<Value: Sendable>: @unchecked Sendable {
    // Guards `value`, and wakes the threads that wait for it.
    private let condition = NSCondition()
    private var value: Value?

    /// Creates a latch whose value has not been set.
    public init() {}

    /// Stores the value and wakes every thread that is waiting for it.
    public func set(_ newValue: Value) {
        condition.lock()
        defer { condition.unlock() }
        value = newValue
        condition.broadcast()
    }

    /// Waits for the value until the deadline, or as long as it takes if there is none.
    ///
    /// Returns `nil` if the deadline passes before the value is set.
    public func wait(until deadline: Date?) -> Value? {
        condition.lock()
        defer { condition.unlock() }
        // A thread can wake up without anybody having set the value, hence the loop.
        while value == nil {
            guard let deadline else {
                condition.wait()
                continue
            }
            if !condition.wait(until: deadline) {
                break
            }
        }
        return value
    }
}
