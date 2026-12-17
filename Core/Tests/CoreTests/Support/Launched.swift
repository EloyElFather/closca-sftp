// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// How a program ended and what it wrote.
struct LaunchOutcome {
    var status: Int32
    var output: [UInt8]
    var errors: [UInt8]

    var text: String {
        String(decoding: output, as: UTF8.self)
    }
}

/// A program started by a test, with its output and its error output captured.
final class Launched {
    private let process = Process()
    private let output = Pipe()
    private let errors = Pipe()

    var identifier: Int32 {
        process.processIdentifier
    }

    /// Starts the program with exactly this environment. Its input is empty unless some is given.
    init(_ executable: URL, _ arguments: [String], environment: [String: String], input: [UInt8]? = nil) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = output
        process.standardError = errors
        if let input {
            let pipe = Pipe()
            process.standardInput = pipe
            try process.run()
            try pipe.fileHandleForWriting.write(contentsOf: Data(input))
            try pipe.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
            try process.run()
        }
        endIfStuck(process)
    }

    /// Starts a shell that runs the script.
    convenience init(script: String, environment: [String: String], input: [UInt8]? = nil) throws {
        try self.init(URL(fileURLWithPath: "/bin/sh"), ["-c", script], environment: environment, input: input)
    }

    /// Ends the program, for the ones that would not end on their own.
    func end() {
        process.terminate()
    }

    /// Waits for the program to end and returns what it wrote.
    ///
    /// It gives up after a while, with status -1, so that a program whose children keep
    /// its output open makes the test fail instead of hang.
    func finish(within seconds: TimeInterval = 30) -> LaunchOutcome {
        let collected = Latch<LaunchOutcome>()
        // A thread and not a dispatch queue: while every test is blocked waiting,
        // the queues get no thread to run on and the wait would never end.
        Thread.detachNewThread { [process, output = output.fileHandleForReading, errors = errors.fileHandleForReading] in
            let written = output.readDataToEndOfFile()
            let complained = errors.readDataToEndOfFile()
            process.waitUntilExit()
            collected.set(LaunchOutcome(
                status: process.terminationStatus,
                output: Array(written),
                errors: Array(complained)
            ))
        }
        guard let outcome = collected.wait(until: Date().addingTimeInterval(seconds)) else {
            process.terminate()
            return LaunchOutcome(status: -1, output: [], errors: Array("the program did not end".utf8))
        }
        return outcome
    }
}

/// Checks the condition every few milliseconds until it holds. Returns `false` if the time runs out first.
func waitUntil(seconds: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        guard Date() < deadline else {
            return false
        }
        usleep(20_000)
    }
    return true
}

/// Tells whether there is something at the path.
func exists(_ path: String) -> Bool {
    access(path, F_OK) == 0
}
