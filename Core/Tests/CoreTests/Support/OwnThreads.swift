// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing

/// Runs the pieces of tests on a few threads of its own, as many as the Mac has cores.
///
/// A test that is not `async` otherwise runs on one of the threads Swift shares among all
/// `async` code, which are also as many as the Mac has cores. Tests that block while a process
/// answers would hold them all, and every `async` test would wait for one to be free.
@available(macOS 15.0, *)
final class OwnThreadExecutor: TaskExecutor, @unchecked Sendable {
    static let shared = OwnThreadExecutor(threads: ProcessInfo.processInfo.activeProcessorCount)

    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []

    init(threads: Int) {
        for _ in 0..<threads {
            let thread = Thread { [self] in
                while true {
                    next().runSynchronously(on: asUnownedTaskExecutor())
                }
            }
            thread.name = OwnThreadsTrait.threadName
            thread.start()
        }
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    private func next() -> UnownedJob {
        condition.lock()
        defer { condition.unlock() }
        while jobs.isEmpty {
            condition.wait()
        }
        return jobs.removeFirst()
    }
}

/// Makes the tests of a suite run on threads kept for tests that block, for suites whose tests do.
struct OwnThreadsTrait: TestTrait, SuiteTrait, TestScoping {
    static let threadName = "thread for tests that block"

    var isRecursive: Bool { true }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @concurrent @Sendable () async throws -> Void
    ) async throws {
        guard #available(macOS 15.0, *) else {
            return try await function()
        }
        try await withTaskExecutorPreference(OwnThreadExecutor.shared) {
            try await function()
        }
    }
}

extension Trait where Self == OwnThreadsTrait {
    /// Runs the tests on threads kept for tests that block, instead of on the threads all `async` code shares.
    static var onOwnThreads: Self { Self() }
}
