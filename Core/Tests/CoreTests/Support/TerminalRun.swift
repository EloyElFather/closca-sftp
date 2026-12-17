// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// Runs a program inside a terminal of its own, or with no terminal at all, and plays the person at it.
///
/// With a terminal, everything the program writes to it goes to the transcript: its
/// output, its errors and what it writes to `/dev/tty`. Without one, the program has
/// no input and the transcript is its output and its errors.
final class TerminalRun: @unchecked Sendable {
    private let pid: pid_t

    // The end of the terminal that the person would be at, or of the pipe when there is no terminal.
    private let near: Int32
    private let hasTerminal: Bool

    // Guards the transcript, and wakes whoever waits for a text to appear in it.
    private let seen = NSCondition()
    private var transcript: [UInt8] = []
    private var hasReadEverything = false

    // Guards `isReaped`: once the process has been reaped its identifier may name another one.
    private let reaping = NSLock()
    private var isReaped = false
    private let exit = Latch<ProcessExit>()

    /// Launches the program as the leader of a session of its own.
    ///
    /// - Throws: `POSIXError` if the terminal cannot be created or the program cannot be launched.
    init(_ executable: URL, _ arguments: [String], terminal: Bool = true) throws {
        hasTerminal = terminal

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        var nearEnd: Int32 = -1
        var farEnd: Int32 = -1
        var command = [executable.path] + arguments
        if terminal {
            var name = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard openpty(&nearEnd, &farEnd, &name, nil, nil) == 0 else {
                throw Self.lastError()
            }
            posix_spawn_file_actions_addopen(&actions, 0, name, O_RDWR, 0)
            posix_spawn_file_actions_adddup2(&actions, 0, 1)
            posix_spawn_file_actions_adddup2(&actions, 0, 2)
            // A terminal becomes the terminal of a session, the one /dev/tty names, when
            // the leader of the session opens it. `posix_spawn` opens the descriptors
            // before it starts the session (measured: /dev/tty was missing), so a shell
            // opens the terminal once more and then turns into the program.
            let path = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            command = ["/bin/sh", "-c", #"terminal=$1; shift; exec "$@" 0<>"$terminal" 1>&0 2>&0"#, "sh", path] + command
        } else {
            let pipe = try PipeIO.makePipe()
            nearEnd = pipe.readEnd
            farEnd = pipe.writeEnd
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, farEnd, 1)
            posix_spawn_file_actions_adddup2(&actions, farEnd, 2)
        }
        near = nearEnd

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // The program gets no descriptor of the tests but the three above, and the
        // signals as a program launched from a shell has them.
        var every = sigset_t()
        sigfillset(&every)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &every)
        posix_spawnattr_setsigmask(&attributes, &none)
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))

        let words = command.map { strdup($0) } + [nil]
        defer { words.forEach { free($0) } }
        let environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { environment.forEach { free($0) } }
        var launched: pid_t = 0
        let status = posix_spawn(&launched, command[0], &actions, &attributes, words, environment)
        close(farEnd)
        guard status == 0 else {
            close(nearEnd)
            throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO)
        }
        pid = launched

        // Each thread has a descriptor of its own, so that neither can find it closed by the other.
        let reading = dup(nearEnd)
        Thread.detachNewThread { [self] in
            readEverything(from: reading)
        }
        Thread.detachNewThread { [self] in
            waitForExit()
        }
    }

    deinit {
        close(near)
    }

    /// Waits for the text to appear in the transcript, and tells whether it did.
    func waitFor(_ text: String, seconds: TimeInterval = 10) -> Bool {
        let wanted = Array(text.utf8)
        let deadline = Date().addingTimeInterval(seconds)
        seen.lock()
        defer { seen.unlock() }
        while transcript.firstRange(of: wanted) == nil {
            if hasReadEverything || !seen.wait(until: deadline) {
                return false
            }
        }
        return true
    }

    /// Types the text at the terminal.
    func type(_ text: String) {
        type(Array(text.utf8))
    }

    /// Types the bytes at the terminal: 0x03 is Ctrl-C and 0x04 is Ctrl-D.
    func type(_ bytes: [UInt8]) {
        try? PipeIO.writeAll(bytes, to: near)
    }

    /// Tells whether the terminal shows what is typed at it, or `nil` if there is no terminal.
    var showsTyping: Bool? {
        var settings = termios()
        guard hasTerminal, tcgetattr(near, &settings) == 0 else {
            return nil
        }
        return settings.c_lflag & tcflag_t(ECHO) != 0
    }

    /// Sends the signal to the program and to whatever it launched in its own group, as a terminal does.
    func signal(_ signal: Int32) {
        reaping.lock()
        defer { reaping.unlock() }
        if !isReaped {
            kill(-pid, signal)
        }
    }

    /// Waits for the program to end, and returns how it ended and everything it wrote.
    ///
    /// A program that has not ended in that time is killed, and `exit` is `nil`.
    func finish(seconds: TimeInterval = 20) -> (exit: ProcessExit?, transcript: [UInt8]) {
        let ended = exit.wait(until: Date().addingTimeInterval(seconds))
        if ended == nil {
            signal(SIGKILL)
            _ = exit.wait(until: Date().addingTimeInterval(5))
        }
        // What the program wrote last may still be on its way.
        let deadline = Date().addingTimeInterval(5)
        seen.lock()
        defer { seen.unlock() }
        while !hasReadEverything, seen.wait(until: deadline) {}
        return (ended, transcript)
    }

    private func readEverything(from descriptor: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                seen.lock()
                transcript += buffer[..<count]
                seen.broadcast()
                seen.unlock()
            } else if count == 0 || errno != EINTR {
                // Nothing has the other end open any more.
                break
            }
        }
        close(descriptor)
        seen.lock()
        hasReadEverything = true
        seen.broadcast()
        seen.unlock()
    }

    private func waitForExit() {
        // First without reaping it, so that the identifier stays its own until the lock is held.
        var information = siginfo_t()
        while waitid(P_PID, id_t(pid), &information, WEXITED | WNOWAIT) == -1, errno == EINTR {}
        var status: Int32 = 0
        reaping.lock()
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        isReaped = true
        reaping.unlock()
        // The low seven bits say which signal ended it, or are zero if it ended by itself.
        let signal = status & 0x7f
        exit.set(signal == 0 ? .exited((status >> 8) & 0xff) : .signaled(signal))
    }

    private static func lastError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
