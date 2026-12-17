// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing

@Suite("Tests on the threads for tests that block", .onOwnThreads)
struct OwnThreadsTests {
    @Test("Runs a test that is not async on one of those threads")
    func runsPlainTest() {
        #expect(Thread.current.name == OwnThreadsTrait.threadName)
    }

    @Test("Runs an async test on one of those threads, also after it waits")
    func runsAsyncTest() async throws {
        #expect(Self.threadName() == OwnThreadsTrait.threadName)
        try await Task.sleep(for: .milliseconds(10))
        #expect(Self.threadName() == OwnThreadsTrait.threadName)
    }

    @Test("Runs each case of a test with arguments on one of those threads", arguments: [1, 2, 3])
    func runsCases(number: Int) {
        #expect(Thread.current.name == OwnThreadsTrait.threadName)
    }

    private static func threadName() -> String? {
        Thread.current.name
    }
}
