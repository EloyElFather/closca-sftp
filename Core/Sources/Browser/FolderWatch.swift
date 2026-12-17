// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Tells when the rows of a directory change, until it is cancelled or let go of.
public final class FolderWatch: Sendable {
    private let stop: @Sendable () -> Void

    /// Creates a watch that runs `cancel` when it is cancelled and when it is let go of; `cancel` must do nothing the second time.
    init(cancel: @escaping @Sendable () -> Void) {
        stop = cancel
    }

    /// Stops telling; cancelling twice does nothing.
    public func cancel() {
        stop()
    }

    deinit {
        stop()
    }
}
