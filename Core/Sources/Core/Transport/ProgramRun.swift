// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// One run of a program that only writes: its standard output read here, its error output by a thread of its own.
///
/// It launches the program with its input empty and the environment given, without a shell in between, in a group of
/// its own when the system makes one: ending it ends what it launched.
final class ProgramRun: @unchecked Sendable {
    let handle: ProcessHandle

    private let process = Process()
    private let output: Int32
    private let recent = OSAllocatedUnfairLock(initialState: RecentLines())
    private let errorsEnded = Latch<Void>()

    /// Launches the program.
    ///
    /// - Throws: `TransportError` if the URL is not of a file or a pipe cannot be made, or the error of launching it.
    init(executableURL: URL, arguments: [String], environment: [String: String]) throws {
        guard executableURL.isFileURL else {
            throw TransportError.notAFileURL
        }
        let fromProcess = try PipeIO.makePipe()
        let errorsFromProcess: PipeIO.PipeEnds
        do {
            errorsFromProcess = try PipeIO.makePipe()
        } catch {
            Darwin.close(fromProcess.readEnd)
            Darwin.close(fromProcess.writeEnd)
            throw error
        }
        output = fromProcess.readEnd
        handle = ProcessHandle(watching: process)
        // The ends for the process are closed here, whether the launch works or not: while this
        // program kept them, it would never see the end of what the process writes.
        defer {
            Darwin.close(fromProcess.writeEnd)
            Darwin.close(errorsFromProcess.writeEnd)
        }
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle(fileDescriptor: fromProcess.writeEnd, closeOnDealloc: false)
        process.standardError = FileHandle(fileDescriptor: errorsFromProcess.writeEnd, closeOnDealloc: false)
        do {
            try process.run()
        } catch {
            // Every stored property has a value here, so `deinit` closes the end of the output.
            Darwin.close(errorsFromProcess.readEnd)
            throw error
        }
        handle.noteLaunched()
        readLines(from: errorsFromProcess.readEnd)
    }

    deinit {
        Darwin.close(output)
    }

    /// Reads the standard output until it ends or has more than `limit` bytes, or until the deadline if there is one.
    ///
    /// - Returns: What was read, or `nil` if the deadline came first.
    /// - Throws: `TransportError.systemCallFailed` if waiting or reading fails.
    func readOutput(upTo limit: Int, until deadline: Date? = nil) throws -> [UInt8]? {
        var bytes: [UInt8] = []
        while bytes.count <= limit {
            guard try waitForOutput(until: deadline) else {
                return nil
            }
            let chunk = try PipeIO.readChunk(from: output, upTo: 64 * 1024)
            if chunk.isEmpty {
                break
            }
            bytes += chunk
        }
        return bytes
    }

    /// Returns the last lines of the error output, once it has ended or the time is over: what the program launched
    /// may keep it open.
    func lines(waitingUpTo seconds: TimeInterval) -> [[UInt8]] {
        _ = errorsEnded.wait(until: Date().addingTimeInterval(seconds))
        return recent.withLock { $0.lines }
    }

    // Waits until there is something to read, or the end of the output, and tells whether that came before the deadline.
    private func waitForOutput(until deadline: Date?) throws -> Bool {
        guard let deadline else {
            return true
        }
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else {
                return false
            }
            var waited = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
            let ready = poll(&waited, 1, Int32((min(left, 3600) * 1000).rounded(.up)))
            if ready > 0 {
                return true
            }
            if ready < 0, errno != EINTR {
                throw TransportError.systemCallFailed(errno: errno)
            }
        }
    }

    // On a thread of its own: if nobody read the error output, the program would block once the pipe filled up.
    private func readLines(from descriptor: Int32) {
        let (recent, ended) = (recent, errorsEnded)
        let thread = Thread {
            var splitter = LineSplitter()
            while let chunk = try? PipeIO.readChunk(from: descriptor, upTo: 64 * 1024), !chunk.isEmpty {
                let lines = splitter.append(chunk)
                recent.withLock { kept in lines.forEach { kept.append($0) } }
            }
            if let rest = splitter.finish() {
                recent.withLock { $0.append(rest) }
            }
            Darwin.close(descriptor)
            ended.set(())
        }
        thread.name = "Error output of a program"
        thread.start()
    }
}
