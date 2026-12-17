// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Testing
@testable import Core

@Suite("Open file limit")
struct OpenFileLimitTests {
    @Test("Raises the 256 files a Mac app starts with to what a transfer wants")
    func raisesTheLimitOfAnApp() async {
        // In a process of its own: the limit is the whole program's.
        await #expect(processExitsWith: .success) {
            var limit = rlimit()
            getrlimit(RLIMIT_NOFILE, &limit)
            limit.rlim_cur = 256
            setrlimit(RLIMIT_NOFILE, &limit)
            guard OpenFileLimit.current == 256 else {
                exit(2)
            }
            let raised = OpenFileLimit.raise()
            exit(raised == min(OpenFileLimit.wanted, limit.rlim_max) && OpenFileLimit.current == raised ? 0 : 1)
        }
    }

    @Test("Never lowers a limit that is already higher")
    func neverLowersTheLimit() async {
        await #expect(processExitsWith: .success) {
            var limit = rlimit()
            getrlimit(RLIMIT_NOFILE, &limit)
            limit.rlim_cur = min(limit.rlim_max, 20_000)
            setrlimit(RLIMIT_NOFILE, &limit)
            let before = OpenFileLimit.current
            exit(before > OpenFileLimit.wanted && OpenFileLimit.raise() == before ? 0 : 1)
        }
    }
}
