// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Ends a process and waits for it, from any thread.
///
/// It only sends signals and waits: it never touches the pipes, so it can be used
/// while the owner of the transport is blocked in a read. A process that leads a group of
/// its own is ended with all it launched: `ssh -G` with the command of a `Match exec`, or
/// `ssh` with its helper.
struct ProcessHandle: Sendable {
    typealias SystemKill = @Sendable (pid_t, Int32) -> Int32
    typealias SystemGroup = @Sendable (pid_t) -> pid_t

    /// The seconds a process is given to end by itself before it is killed.
    static let killDelay: TimeInterval = 2

    private let process: Process
    private let exit = Latch<ProcessExit>()

    // Parameters so that tests can see which signals are sent, and to which group a process belongs.
    private let kill: SystemKill
    private let groupOf: SystemGroup

    // Known once the process has been launched.
    private let isLeader = OSAllocatedUnfairLock(initialState: false)

    /// Creates the handle of a process that has not been launched yet.
    ///
    /// It takes the termination handler of the process, which is how it learns that it ended.
    init(watching process: Process, kill: @escaping SystemKill = Darwin.kill, groupOf: @escaping SystemGroup = Darwin.getpgid) {
        self.process = process
        self.kill = kill
        self.groupOf = groupOf
        // The handler runs once the process has ended. Asking a `Process` for its
        // status any earlier raises an Objective-C exception, which Swift cannot catch.
        process.terminationHandler = { [exit] process in
            let status = process.terminationStatus
            exit.set(process.terminationReason == .uncaughtSignal ? .signaled(status) : .exited(status))
        }
    }

    /// The identifier the system gave to the process, or 0 if it was never launched.
    var identifier: Int32 {
        process.processIdentifier
    }

    /// Tells whether the process was found to lead a group of its own when it was launched.
    var leadsGroup: Bool {
        isLeader.withLock { $0 }
    }

    /// Notes, right after the launch, whether the process leads a group of its own: only then are the signals for the whole group.
    func noteLaunched() {
        let identifier = process.processIdentifier
        let leads = Self.leads(identifier, group: groupOf(identifier))
        isLeader.withLock { $0 = leads }
    }

    /// Tells whether a process with this identifier and group leads a group that may be signalled as a whole.
    ///
    /// The group of the first process, or one that is not positive, would reach every process there is.
    static func leads(_ identifier: pid_t, group: pid_t) -> Bool {
        identifier > 1 && group == identifier
    }

    /// Asks the process to end and, if it is still running after `killDelay`, kills it. It does not wait.
    func terminate() {
        send(SIGTERM)
        // On a thread of its own: work given to a background queue does not start while
        // every thread of that queue is waiting, and the process has to be killed then too.
        Thread.detachNewThread {
            // Comes back sooner if the process ends, and then there is nobody left to signal.
            _ = exit.wait(until: Date().addingTimeInterval(Self.killDelay))
            send(SIGKILL)
        }
    }

    /// Asks the process to end, kills it if it does not, and returns once it no longer exists.
    func terminateAndWait() {
        terminate()
        _ = exit.wait(until: nil)
    }

    /// Waits for the process to end and returns how it ended, or `nil` if it has not ended in that time.
    func waitForExit(upTo seconds: TimeInterval) -> ProcessExit? {
        waitForExit(until: Date().addingTimeInterval(seconds))
    }

    /// Waits for the process to end and returns how it ended, or `nil` if it has not ended by the deadline.
    ///
    /// Without a deadline it waits as long as the process lives.
    func waitForExit(until deadline: Date?) -> ProcessExit? {
        exit.wait(until: deadline)
    }

    /// Tells whether a signal sent to this identifier can only reach the process it is meant for.
    ///
    /// Once a process has ended the system gives its identifier to a new one, so a signal
    /// sent then would reach a stranger. And an identifier that is not positive does not
    /// name one process: 0 means every process in the group of this program, itself included.
    static func isSafeToSignal(_ identifier: pid_t, isRunning: Bool) -> Bool {
        isRunning && identifier > 0
    }

    // The group only while its leader lives: once no process is left in it, its number can name another one.
    private func send(_ signal: Int32) {
        let identifier = process.processIdentifier
        guard Self.isSafeToSignal(identifier, isRunning: process.isRunning) else {
            return
        }
        _ = kill(leadsGroup ? -identifier : identifier, signal)
    }
}
