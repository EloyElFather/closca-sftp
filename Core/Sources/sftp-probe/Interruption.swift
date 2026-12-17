// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Ends the program in order, whether a signal tells it to end or it ends by itself.
///
/// The signals are taken on a queue instead of ending the program at once, so that
/// there is time to end `ssh` and to put the terminal back before the program is gone.
final class Interruption: Sendable {
    private let beforeEnding: @Sendable () -> Void
    private let sources: [any DispatchSourceSignal]

    /// Starts taking the signals that end a program. When one comes, `beforeEnding` runs
    /// and then the program ends by that signal, as it would have without this.
    ///
    /// One of them is the signal for writing to an output nobody reads any more, as in
    /// `sftp-probe ... | head`: until it is taken, what the program writes there is lost.
    ///
    /// `beforeEnding` can run more than once, and on two threads at the same time: a signal
    /// may come while the program is ending by itself.
    init(signals: [Int32] = [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE], beforeEnding: @escaping @Sendable () -> Void) {
        self.beforeEnding = beforeEnding
        let queue = DispatchQueue(label: "sftp-probe.interruption")
        sources = signals.map { number in
            // A signal source only sees a signal that does not end the program first. A
            // program launched from here does not inherit this: `Process` puts its signals back.
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler {
                beforeEnding()
                signal(number, SIG_DFL)
                kill(getpid(), number)
            }
            source.resume()
            return source
        }
    }

    /// Ends the program with this status, after `beforeEnding` and after writing the line to standard error if there is one.
    func leave(_ status: Int32, saying line: String? = nil) -> Never {
        beforeEnding()
        if let line {
            complain(line)
        }
        exit(status)
    }
}
