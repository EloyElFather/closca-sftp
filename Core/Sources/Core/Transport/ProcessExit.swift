// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// How a process ended.
public enum ProcessExit: Equatable, Sendable {
    /// The process ended by itself, with this exit status.
    case exited(Int32)

    /// The process was ended by the signal with this number.
    case signaled(Int32)
}
