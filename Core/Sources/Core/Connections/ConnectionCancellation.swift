// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import os

/// Gives up the connections that were made with it, from any thread.
///
/// It is handed to `SSHConnector.connect(to:cancellation:)`, and it covers that connection
/// from then on: while `ssh` is being launched, while the connection is being established
/// and once its session has been handed over. Once given up it stays so: a connection
/// that is started with it afterwards fails without launching anything.
public final class ConnectionCancellation: Sendable {
    // What ends a connection, known once its ssh has been launched: `nil` if nothing was.
    private typealias End = Latch<(@Sendable () -> Void)?>

    private struct State: Sendable {
        var isCancelled = false
        var ends: [End] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    // Set once every connection it had when it was given up has been ended.
    private let ended = Latch<Bool>()

    /// Creates a cancellation that has not been given up.
    public init() {}

    /// Ends `ssh` for every connection that was made with it, and returns once it no longer exists.
    ///
    /// It can take as long as `ssh` is given to end by itself before it is killed. A connection
    /// that is being established fails as cancelled; a session that was already handed over
    /// stops working, and what is asked of it fails. Called again, also from another thread
    /// while the first call is at it, it waits for the same thing and ends nothing twice.
    public func cancel() {
        let ends: [End]? = state.withLock { state in
            guard !state.isCancelled else {
                return nil
            }
            state.isCancelled = true
            return state.ends
        }
        guard let ends else {
            // Whoever gave it up first is ending the connections, or has ended them.
            _ = ended.wait(until: nil)
            return
        }
        // Outside the lock: this waits for ssh to be launched, and then for it to end.
        for end in ends {
            if let end = end.wait(until: nil) ?? nil {
                end()
            }
        }
        ended.set(true)
    }

    /// Tells whether it has been given up.
    var isCancelled: Bool {
        state.withLock { $0.isCancelled }
    }

    /// Launches a connection, or returns `nil` without launching anything if it has been given up already.
    ///
    /// The connection is taken before `launch` runs, so that giving up never misses an `ssh`
    /// that is starting: it waits for the launch, and then ends what was launched. What ends
    /// it has to be safe to call when that `ssh` is long gone: it is kept, and called, however
    /// the connection went.
    ///
    /// - Parameters:
    ///   - launch: Launches `ssh`.
    ///   - end: Returns what ends what was launched.
    /// - Throws: What `launch` throws. Nothing is left to end then.
    func begin<Launched>(
        launching launch: () throws -> Launched,
        endedBy end: (Launched) -> @Sendable () -> Void
    ) throws -> Launched? {
        let taken: End? = state.withLock { state in
            guard !state.isCancelled else {
                return nil
            }
            let end = End()
            state.ends.append(end)
            return end
        }
        guard let taken else {
            return nil
        }
        do {
            let launched = try launch()
            taken.set(end(launched))
            return launched
        } catch {
            // Whoever gave the connection up meanwhile is waiting to know that there is nothing to end.
            taken.set(nil)
            throw error
        }
    }
}
