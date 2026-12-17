// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Ends the process if it is still running after a while, so that a test waiting for it
/// fails instead of hanging: a time limit cannot interrupt a test blocked in a read.
/// It covers a single process; a shell that left its own children running can still hang.
func endIfStuck(_ process: Process, after seconds: TimeInterval = 20) {
    // Weakly: holding the process here would keep its pipes open long after its test is over,
    // and the tests that count open descriptors would see them.
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak process] in
        if let process, process.isRunning {
            process.terminate()
        }
    }
}
