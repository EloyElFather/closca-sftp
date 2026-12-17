// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Why a worker did not run a job.
public enum WorkerError: Error, Equatable, Sendable {
    /// The worker was shut down before the job's turn came.
    case shutDown
}

/// Runs jobs one at a time, in the order they were given, on a thread of its own.
///
/// The calls of the `Core` block, so they run here: never on the main thread, which would
/// freeze the window, nor on the threads of `async` code, which are few and, when all of
/// them are blocked, stop every other task of the program. Its thread ends once the worker
/// is shut down or let go.
public final class Worker: Sendable {
    // Set up before it starts; after that it is only compared with the current thread and asked whether it has finished.
    nonisolated(unsafe) let thread: Thread
    private let queue = JobQueue()

    /// Creates a worker and starts its thread, with the name given to it for debugging.
    public init(name: String) {
        // The thread holds the queue, not the worker, so that letting go of the worker ends it.
        let queue = queue
        thread = Thread {
            while let job = queue.next() {
                job.run()
            }
        }
        thread.name = name
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    deinit {
        queue.shutDown()
    }

    /// Runs the job on the thread of the worker, behind the ones already waiting, and returns what it returns.
    ///
    /// The task that calls waits without blocking its thread. Cancelling that task does not
    /// stop the job: whoever needs to stop one gives it a `StopFlag`.
    ///
    /// - Throws: The error of the job, or `WorkerError.shutDown` if its turn never comes.
    public func run<Result: Sendable>(_ job: @escaping @Sendable () throws -> Result) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            queue.add(Job(
                run: { continuation.resume(with: Swift.Result { try job() }) },
                refuse: { continuation.resume(throwing: WorkerError.shutDown) }
            ))
        }
    }

    /// Lets the job that runs finish, refuses the ones that wait and any later one, and ends the thread.
    public func shutDown() {
        queue.shutDown()
    }

    /// Tells whether it is called from the thread of this worker.
    public var isCurrent: Bool {
        Thread.current === thread
    }

    /// The jobs waiting behind the one that runs.
    var waitingCount: Int {
        queue.waitingCount
    }
}

/// Holds a value that only the thread of one worker may touch, such as the session of a connection.
public final class Confined<Value>: @unchecked Sendable {
    private let worker: Worker
    private var stored: Value?

    /// Creates an empty holder for values of the thread of this worker.
    public init(on worker: Worker) {
        self.worker = worker
    }

    /// The value; touching it from another thread stops the program, which is safer than a race.
    public var value: Value? {
        get {
            precondition(worker.isCurrent, "A confined value was read outside the thread of its worker.")
            return stored
        }
        set {
            precondition(worker.isCurrent, "A confined value was written outside the thread of its worker.")
            stored = newValue
        }
    }
}

/// A mark that one thread raises and another looks at, to stop a job between two steps.
public final class StopFlag: Sendable {
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    /// Creates a flag that is not raised.
    public init() {}

    /// Raises the flag; raising it again changes nothing.
    public func stop() {
        stopped.withLock { $0 = true }
    }

    /// Tells whether the flag has been raised.
    public var isStopped: Bool {
        stopped.withLock { $0 }
    }
}

// A job as the queue keeps it: either it runs or it is refused, never both.
private struct Job: Sendable {
    let run: @Sendable () -> Void
    let refuse: @Sendable () -> Void
}

// The jobs that wait for the thread of a worker.
private final class JobQueue: @unchecked Sendable {
    // Guards `jobs` and `isShutDown`, and wakes the thread when a job comes.
    private let condition = NSCondition()
    private var jobs: [Job] = []
    private var isShutDown = false

    // Adds a job behind the others, or refuses it at once if the queue is shut down.
    func add(_ job: Job) {
        condition.lock()
        guard !isShutDown else {
            condition.unlock()
            job.refuse()
            return
        }
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    // Waits for the next job; nil once the queue is shut down.
    func next() -> Job? {
        condition.lock()
        defer { condition.unlock() }
        // A thread can wake up without anybody having signalled, hence the loop.
        while jobs.isEmpty, !isShutDown {
            condition.wait()
        }
        guard !isShutDown else {
            return nil
        }
        return jobs.removeFirst()
    }

    // Refuses the jobs that wait, and any later one, and wakes the thread so that it ends.
    func shutDown() {
        condition.lock()
        isShutDown = true
        let refused = jobs
        jobs.removeAll()
        condition.broadcast()
        condition.unlock()
        // Outside the lock: refusing resumes a task, and that is no work to do while holding it.
        for job in refused {
            job.refuse()
        }
    }

    var waitingCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return jobs.count
    }
}
