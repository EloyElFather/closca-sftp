// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Asks the person at the terminal of the program, wherever its input and its output go.
final class TerminalPrompter: Sendable {
    private struct State {
        var isClosed = false

        // The settings to put the terminal back to, while a hidden question is open.
        var settingsToRestore: termios?
    }

    private let descriptor: Int32
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Opens the terminal, or returns `nil` if the program has none.
    init?(path: String = "/dev/tty") {
        let descriptor = open(path, O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard descriptor >= 0 else {
            return nil
        }
        self.descriptor = descriptor
    }

    deinit {
        Darwin.close(descriptor)
    }

    /// Writes each line on the terminal.
    func show(_ lines: [String]) {
        for line in lines {
            write(line + "\n")
        }
    }

    /// Asks a question and returns what the person types up to the end of the line.
    ///
    /// Returns `nil` if the input ends before the line does, if this has been closed, or
    /// if the question is a hidden one and the terminal cannot be made to hide what is typed.
    func ask(_ question: String, hidden: Bool) -> [UInt8]? {
        // Typing is hidden before the question is written: whoever sees the question types unseen.
        let canAsk = state.withLock { state in
            guard !state.isClosed else {
                return false
            }
            guard hidden else {
                // What was typed before the question was there to be seen is not an answer to it.
                tcflush(descriptor, TCIFLUSH)
                return true
            }
            state.settingsToRestore = hideTyping()
            return state.settingsToRestore != nil
        }
        guard canAsk else {
            return nil
        }
        defer { state.withLock { showTyping(&$0) } }
        write(question)
        return readLine()
    }

    /// Stops asking: shows typing again if a hidden question is open, and asks nothing from here on.
    ///
    /// It can be called from any thread, also while another one waits for the person to type.
    func close() {
        state.withLock { state in
            state.isClosed = true
            showTyping(&state)
        }
    }

    // Stops the terminal from showing what is typed, and returns its settings as they were.
    private func hideTyping() -> termios? {
        var settings = termios()
        guard tcgetattr(descriptor, &settings) == 0 else {
            return nil
        }
        var hidden = settings
        hidden.c_lflag &= ~tcflag_t(ECHO)
        // TCSAFLUSH also throws away what was typed before, as is done for a question in sight.
        guard tcsetattr(descriptor, TCSAFLUSH, &hidden) == 0 else {
            return nil
        }
        return settings
    }

    // Puts the terminal back if a hidden question left it hiding what is typed.
    private func showTyping(_ state: inout State) {
        guard var settings = state.settingsToRestore else {
            return
        }
        state.settingsToRestore = nil
        // A secret that was being typed when the question ended is thrown away: whatever
        // reads the terminal next, as a shell does, would show it and take it for a command.
        tcflush(descriptor, TCIFLUSH)
        // TCSANOW, because this also runs when the program is told to end: it cannot wait for the terminal.
        tcsetattr(descriptor, TCSANOW, &settings)
        // The end of the line the person typed was not shown.
        write("\n")
    }

    // Reads up to the end of the line, or returns `nil` if the input ends first: text
    // that was typed without ending the line is not an answer.
    private func readLine() -> [UInt8]? {
        var line: [UInt8] = []
        while true {
            var byte: UInt8 = 0
            let count = read(descriptor, &byte, 1)
            if count == 1 {
                if byte == UInt8(ascii: "\n") {
                    return line
                }
                line.append(byte)
            } else if count == 0 || errno != EINTR {
                return nil
            }
        }
    }

    private func write(_ text: String) {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let count = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                bytes = bytes.dropFirst(count)
            } else if count == 0 || errno != EINTR {
                // A terminal that is gone cannot be told anything.
                return
            }
        }
    }
}
