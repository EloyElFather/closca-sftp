// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// How many files the program may have open at once.
///
/// macOS starts an app with 256. A transfer keeps open, at the same time, the folders it walks and
/// the files it copies, up to some 260 for one large item, besides what the rest of the app opens.
public enum OpenFileLimit {
    /// The limit a transfer wants: the most macOS lets a program ask for with `setrlimit` (`OPEN_MAX`).
    public static let wanted: rlim_t = 10_240

    /// The files the program may have open now.
    public static var current: rlim_t {
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        return limit.rlim_cur
    }

    /// Raises the limit to `wanted`, or to the most the system allows if that is less; never lowers it.
    ///
    /// - Returns: The limit once raised.
    @discardableResult
    public static func raise() -> rlim_t {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < wanted else {
            return current
        }
        limit.rlim_cur = min(wanted, limit.rlim_max)
        setrlimit(RLIMIT_NOFILE, &limit)
        return current
    }
}
