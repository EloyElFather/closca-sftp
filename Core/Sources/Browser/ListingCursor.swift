// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Darwin

/// A directory open to be read a part at a time: a handle of the server or a directory of this Mac.
///
/// It is used on one thread, that of the worker of its source, and closed by that source.
public final class ListingCursor: @unchecked Sendable {
    /// What a source keeps open for a listing.
    enum State {
        case remote(DirectoryCursor)
        case local(UnsafeMutablePointer<DIR>)
        /// What another source keeps, as the sources of the tests.
        case other(AnyObject)
        case closed
    }

    /// The directory being read.
    public let path: FilePath

    var state: State

    /// Whether the directory has given its last name.
    var ended = false

    init(path: FilePath, state: State) {
        self.path = path
        self.state = state
    }
}
