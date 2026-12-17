// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// Why there is no connection, ready to show.
public struct ConnectionFailure: Equatable, Sendable {
    /// Why the connection could not be established, or `nil` if it is not one of the known reasons.
    public let reason: ConnectionError.Reason?

    /// How `ssh` ended, if it is known.
    public let exit: ProcessExit?

    /// What `ssh` wrote last, or what the error was, each line safe to show.
    public let details: [String]

    /// Which of the two servers of the connection the reason is about: the destination, or the jump on the way.
    public let origin: PromptRequest.Origin

    /// The key the server presented when it is not the one this Mac has for it, to compare with the real one; `nil` otherwise.
    public let presentedKey: PresentedHostKey?

    /// Takes what an error says about a connection that could not be established.
    public init(_ error: any Error) {
        if let error = error as? ConnectionError {
            reason = error.reason
            exit = error.exit
            origin = error.origin
            presentedKey = error.presentedKey
            if case .configurationRejected(.sshFailed(let lines)) = error.reason {
                // What ssh -G wrote says which line of the configuration it did not take.
                details = lines.map { String(displaying: $0) }
            } else {
                details = error.lines.map { String(displaying: $0) }
            }
        } else {
            reason = nil
            exit = nil
            origin = .destination
            presentedKey = nil
            // As much as fits in sight: an error can carry bytes the server chose.
            details = ClippedLines(displaying: Array(String(describing: error).utf8)).lines
        }
    }

    /// Tells how `ssh` ended and what it wrote last when an established connection is lost.
    init(lostWith exit: ProcessExit?, lines: [String]) {
        reason = nil
        self.exit = exit
        details = lines
        origin = .destination
        presentedKey = nil
    }
}
