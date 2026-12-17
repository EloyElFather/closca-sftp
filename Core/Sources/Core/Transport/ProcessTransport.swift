// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Runs a process and exchanges SFTP packets with it through its standard input and output.
///
/// Either `send` and `receive` are used, which block and must be called from one thread at a time,
/// or `start` hands the pipes to a thread of its own that writes and reads at once.
public final class ProcessTransport: @unchecked Sendable {
    private enum Mode {
        case idle, looping, closed
    }

    private static let chunkSize = 64 * 1024

    let process = Process()

    /// Ends the process and waits for it. Unlike the transport, it can be used from any thread.
    let handle: ProcessHandle

    // The write end of the pipe to the standard input of the process,
    // and the read end of the pipe from its standard output.
    private let input: Int32
    private let output: Int32

    // Set once the thread that reads the error output has handed over its last line.
    private let errorOutputEnded: Latch<Void>?

    private var framer = PacketFramer()

    // Guards `mode` and `wakeEnd`. Once looping, only the loop's thread touches the pipes.
    private let lock = NSLock()
    private var mode = Mode.idle
    // The end of the pipe that wakes the loop, written by `wake` and `close`.
    private var wakeEnd: Int32 = -1

    private var isClosed: Bool {
        lock.withLock { mode != .idle }
    }

    /// Launches the executable with the given arguments, without a shell in between.
    ///
    /// - Parameters:
    ///   - environment: The whole environment of the process, or `nil` to give it this program's.
    ///   - onErrorLine: Receives each line the process writes to its standard error, without
    ///     the end of line. It is called from another thread, in order. Without it the
    ///     error output is left alone and goes wherever this program's goes.
    /// - Throws: `TransportError.notAFileURL` if the URL does not point to a file,
    ///   `TransportError.systemCallFailed` if the pipes cannot be created, or
    ///   the error from `Process` if the executable cannot be launched.
    public convenience init(
        executableURL: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        onErrorLine: (@Sendable ([UInt8]) -> Void)? = nil
    ) throws {
        try self.init(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            onErrorLine: onErrorLine
        ) {
            try PipeIO.makePipe()
        }
    }

    // Takes the function that creates each pipe so that a test can make it fail.
    init(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        onErrorLine: (@Sendable ([UInt8]) -> Void)? = nil,
        makePipe: () throws -> PipeIO.PipeEnds
    ) throws {
        // `Process` does not throw for a URL that is not a file: it raises an
        // Objective-C exception, which Swift cannot catch and ends the program.
        guard executableURL.isFileURL else {
            throw TransportError.notAFileURL
        }

        // One pipe for the input of the process, one for its output and,
        // if somebody wants its error lines, one for its error output.
        var pipes: [PipeIO.PipeEnds] = []
        do {
            for _ in 0..<(onErrorLine == nil ? 2 : 3) {
                pipes.append(try makePipe())
            }
        } catch {
            for pipe in pipes {
                Darwin.close(pipe.readEnd)
                Darwin.close(pipe.writeEnd)
            }
            throw error
        }
        let toProcess = pipes[0]
        let fromProcess = pipes[1]
        let errorsFromProcess = pipes.dropFirst(2).first

        input = toProcess.writeEnd
        output = fromProcess.readEnd
        handle = ProcessHandle(watching: process)
        errorOutputEnded = onErrorLine == nil ? nil : Latch()

        // These ends are for the process. This program closes its copies of them
        // whether the launch works or not: while it kept them, the process would never
        // see the end of its input, nor this program the end of what the process writes.
        defer {
            Darwin.close(toProcess.readEnd)
            Darwin.close(fromProcess.writeEnd)
            if let errorsFromProcess {
                Darwin.close(errorsFromProcess.writeEnd)
            }
        }

        // The end the error output is read from is closed by the thread that reads it.
        // Until that thread exists, it has to be closed here.
        var unclaimedErrorEnd = errorsFromProcess?.readEnd
        defer {
            if let unclaimedErrorEnd {
                Darwin.close(unclaimedErrorEnd)
            }
        }

        // From here on every stored property has a value, so if anything below throws
        // Swift runs `deinit`, which closes the two ends this program keeps.

        // Without this, writing to a process that has ended kills this program with SIGPIPE.
        // With it, the write fails with EPIPE and `send` throws.
        guard fcntl(input, F_SETNOSIGPIPE, 1) == 0 else {
            throw TransportError.systemCallFailed(errno: errno)
        }

        process.executableURL = executableURL
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        process.standardInput = FileHandle(fileDescriptor: toProcess.readEnd, closeOnDealloc: false)
        process.standardOutput = FileHandle(fileDescriptor: fromProcess.writeEnd, closeOnDealloc: false)
        if let errorsFromProcess {
            process.standardError = FileHandle(fileDescriptor: errorsFromProcess.writeEnd, closeOnDealloc: false)
        }
        try process.run()
        handle.noteLaunched()

        if let descriptor = unclaimedErrorEnd, let onErrorLine, let errorOutputEnded {
            unclaimedErrorEnd = nil
            Self.readLines(from: descriptor, onLine: onErrorLine, ended: errorOutputEnded)
        }
    }

    // Reads the error output on a thread of its own, so that it is read while this program
    // waits for a packet. If nobody read it, the process would block once the pipe filled up.
    private static func readLines(
        from descriptor: Int32,
        onLine: @escaping @Sendable ([UInt8]) -> Void,
        ended: Latch<Void>
    ) {
        let thread = Thread {
            var splitter = LineSplitter()
            while let chunk = try? PipeIO.readChunk(from: descriptor, upTo: chunkSize), !chunk.isEmpty {
                splitter.append(chunk).forEach(onLine)
            }
            if let rest = splitter.finish() {
                onLine(rest)
            }
            Darwin.close(descriptor)
            ended.set(())
        }
        thread.name = "Error output of the transport process"
        thread.start()
    }

    deinit {
        close()
    }

    /// Sends a packet, adding its length in front.
    ///
    /// - Throws: `TransportError.closed` if the transport is closed or the process has ended.
    public func send(_ packet: [UInt8]) throws {
        guard !isClosed else {
            throw TransportError.closed
        }
        try PipeIO.writeAll(PacketFramer.frame(packet), to: input)
    }

    /// Waits for the next packet and returns it without its length, or `nil` once the process stops sending.
    ///
    /// A bad length leaves the stream out of sync, so the transport closes itself before throwing.
    ///
    /// - Throws: `TransportError.closed` if the transport is closed,
    ///   `TransportError.endedMidPacket` if the process stops in the middle of a packet, or
    ///   a `DecodeError` if a packet declares a length that is not allowed.
    public func receive() throws -> [UInt8]? {
        guard !isClosed else {
            throw TransportError.closed
        }

        while true {
            do {
                if let packet = try framer.nextPacket() {
                    return packet
                }
            } catch {
                close()
                throw error
            }

            let chunk = try PipeIO.readChunk(from: output, upTo: Self.chunkSize)
            if chunk.isEmpty {
                guard !framer.hasPendingBytes else {
                    throw TransportError.endedMidPacket
                }
                return nil
            }
            framer.append(chunk)
        }
    }

    /// Waits for the process to end and returns how it ended, or `nil` if it has not ended in that time.
    ///
    /// Within the same time it also waits for the last line of the error output to be
    /// handed over. It can be called after `close()`.
    public func waitForExit(upTo seconds: TimeInterval) -> ProcessExit? {
        let deadline = Date().addingTimeInterval(seconds)
        guard let exit = handle.waitForExit(until: deadline) else {
            return nil
        }
        // Something the process launched can keep the error output open after the
        // process is gone, so this wait has to have an end too.
        _ = errorOutputEnded?.wait(until: deadline)
        return exit
    }

    /// Calls `body` once, from a thread of its own, when the process has ended.
    ///
    /// The thread waits as long as the process lives. Once it has ended, the last line of
    /// the error output is given up to `lastLineWait` seconds to be handed over first.
    func onExit(lastLineWait: TimeInterval, _ body: @escaping @Sendable (ProcessExit) -> Void) {
        let (handle, errorOutputEnded) = (handle, errorOutputEnded)
        // A thread of its own and not the background queue: there it may never start (see `terminate()`).
        Thread.detachNewThread {
            guard let exit = handle.waitForExit(until: nil) else {
                return
            }
            _ = errorOutputEnded?.wait(until: Date().addingTimeInterval(lastLineWait))
            body(exit)
        }
    }

    /// Closes the pipes and asks the process to end; one that has not ended two seconds later is killed.
    ///
    /// It does not wait for the process. Once the loop has started, the loop closes the pipes
    /// itself. Closing twice is harmless.
    public func close() {
        // The mode matters for more than speed: once a descriptor is closed the system gives
        // its number to the next file that is opened, so using it again would hit that file.
        let previous: Mode = lock.withLock {
            let previous = mode
            if previous == .looping {
                Self.poke(wakeEnd)
            }
            mode = .closed
            return previous
        }
        switch previous {
        case .closed:
            return
        case .idle:
            Darwin.close(input)
            Darwin.close(output)
        case .looping:
            break
        }
        handle.terminate()
    }
}

extension ProcessTransport: PacketLoop {
    /// Hands the pipes to a thread of its own, which writes what the delegate gives it and reads at the same time.
    ///
    /// Once started, `send` and `receive` throw `TransportError.closed`.
    public func start(_ delegate: any PacketLoopDelegate) {
        var wake: [Int32] = [-1, -1]
        let failure: (any Error)? = lock.withLock {
            guard mode == .idle else {
                return TransportError.closed
            }
            guard pipe(&wake) == 0 else {
                return TransportError.systemCallFailed(errno: errno)
            }
            for descriptor in wake + [input, output] {
                _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
            }
            for descriptor in wake {
                _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            }
            wakeEnd = wake[1]
            mode = .looping
            return nil
        }
        if let failure {
            delegate.loopEnded(failure)
            return
        }
        let wakeRead = wake[0]
        let thread = Thread { [self] in
            let error = runLoop(delegate, wakeRead: wakeRead)
            lock.withLock {
                mode = .closed
                Darwin.close(wakeEnd)
                wakeEnd = -1
            }
            Darwin.close(wakeRead)
            Darwin.close(input)
            Darwin.close(output)
            handle.terminate()
            delegate.loopEnded(error)
        }
        thread.name = "SFTP session input and output"
        thread.start()
    }

    /// Tells the loop there may be something new to write.
    public func wake() {
        lock.withLock {
            if mode == .looping {
                Self.poke(wakeEnd)
            }
        }
    }

    // Writes one byte to the wake pipe; a full pipe already wakes the loop.
    private static func poke(_ descriptor: Int32) {
        var byte: UInt8 = 1
        _ = Darwin.write(descriptor, &byte, 1)
    }

    // Writes and reads until the stream ends, the delegate throws or the transport is closed;
    // returns the error that ended it, or nil.
    private func runLoop(_ delegate: any PacketLoopDelegate, wakeRead: Int32) -> (any Error)? {
        var framer = PacketFramer()
        var pending: [UInt8] = []
        var written = 0
        var canWrite = true
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)

        while true {
            if pending.isEmpty, canWrite, let packet = delegate.nextPacket() {
                pending = PacketFramer.frame(packet)
                written = 0
            }
            var descriptors = [
                pollfd(fd: output, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
                // A negative descriptor is skipped: otherwise a closed input would wake the loop for nothing, forever.
                pollfd(fd: pending.isEmpty ? -1 : input, events: Int16(POLLOUT), revents: 0),
            ]
            guard poll(&descriptors, nfds_t(descriptors.count), -1) >= 0 else {
                if errno == EINTR {
                    continue
                }
                return TransportError.systemCallFailed(errno: errno)
            }

            if descriptors[1].revents != 0 {
                while Darwin.read(wakeRead, &buffer, buffer.count) > 0 {}
                if lock.withLock({ mode == .closed }) {
                    return nil
                }
            }

            if descriptors[0].revents != 0 {
                let count = Darwin.read(output, &buffer, buffer.count)
                if count > 0 {
                    framer.append(Array(buffer[0..<count]))
                    do {
                        while let packet = try framer.nextPacket() {
                            try delegate.received(packet)
                        }
                    } catch {
                        return error
                    }
                } else if count == 0 {
                    return framer.hasPendingBytes ? TransportError.endedMidPacket : nil
                } else if errno != EAGAIN, errno != EINTR {
                    return TransportError.systemCallFailed(errno: errno)
                }
            }

            if !pending.isEmpty, descriptors[2].revents != 0 {
                let count = pending.withUnsafeBufferPointer { bytes in
                    Darwin.write(input, bytes.baseAddress! + written, bytes.count - written)
                }
                if count > 0 {
                    written += count
                    if written == pending.count {
                        pending = []
                    }
                } else if count < 0, errno != EAGAIN, errno != EINTR {
                    // The process stopped reading: nothing more can be written, but what it already
                    // sent is still read until the end of its output.
                    pending = []
                    canWrite = false
                }
            }
        }
    }
}
