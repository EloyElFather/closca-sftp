// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// Keeps every thread of the background queue of the program waiting until it is released,
/// as in a program whose background work is all blocked: nothing else given to that queue
/// runs meanwhile.
final class BusyBackgroundQueue: Sendable {
    // More than the threads the system gives to a program, so that the last ones cannot start.
    private static let waiters = 600

    private let released = Latch<Bool>()
    private let idle = Latch<Bool>()

    init() {
        for _ in 0..<Self.waiters {
            DispatchQueue.global().async { [released] in
                _ = released.wait(until: nil)
            }
        }
        // Behind all of them: it runs only once the queue has a thread to spare.
        DispatchQueue.global().async { [idle] in
            idle.set(true)
        }
    }

    /// Tells whether the queue has run nothing else yet.
    var isBusy: Bool {
        idle.wait(until: Date()) == nil
    }

    /// Lets the queue work again.
    func release() {
        released.set(true)
    }
}
