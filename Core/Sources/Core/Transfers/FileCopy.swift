// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// The bytes of one file still to ask for or to send, and those asked or sent with no answer yet.
///
/// It hands out pieces in order, never one that ends more than a span past the first byte not
/// confirmed, so that everything below that byte, less the span, is known to be confirmed.
struct DataWindow {
    /// The most pieces in flight at once: small pieces would otherwise mean thousands of requests waiting on the server.
    static let mostInFlight = 128

    /// The bytes of each piece.
    let chunk: Int
    /// Where the next new piece starts.
    private(set) var next: UInt64
    /// Where the file ends, or `nil` while it is not known.
    private(set) var end: UInt64?
    // Pieces in flight, by where they start; they never overlap.
    private var inFlight: [UInt64: UInt64] = [:]
    // What short answers left out, to ask for again.
    private var missing: [Range<UInt64>] = []

    init(from start: UInt64, to end: UInt64?, chunk: Int) {
        next = start
        self.end = end
        self.chunk = chunk
    }

    /// The first byte not confirmed yet.
    var low: UInt64 {
        min(next, inFlight.keys.min() ?? .max, missing.map(\.lowerBound).min() ?? .max)
    }

    /// Whether no piece is in flight.
    var isIdle: Bool {
        inFlight.isEmpty
    }

    /// Whether every piece has been handed out, so that only answers are left.
    var isHandedOut: Bool {
        missing.isEmpty && end.map { next >= $0 } == true
    }

    /// Whether every byte up to the end is confirmed.
    var isComplete: Bool {
        inFlight.isEmpty && isHandedOut
    }

    /// Hands out the next piece, or `nil` if there is none, if `mostInFlight` are in flight,
    /// or if it would end more than `span` past the first byte not confirmed.
    mutating func take(span: Int) -> Range<UInt64>? {
        guard inFlight.count < Self.mostInFlight else {
            return nil
        }
        let ceiling = low &+ UInt64(span)
        if let piece = missing.first {
            guard piece.upperBound <= ceiling else {
                return nil
            }
            missing.removeFirst()
            inFlight[piece.lowerBound] = piece.upperBound
            return piece
        }
        let stop = end ?? .max
        guard next < stop else {
            return nil
        }
        let upper = min(next &+ UInt64(chunk), stop)
        guard upper <= ceiling else {
            return nil
        }
        let piece = next..<upper
        next = upper
        inFlight[piece.lowerBound] = piece.upperBound
        return piece
    }

    /// Takes a piece out of flight.
    mutating func answered(_ piece: Range<UInt64>) {
        inFlight[piece.lowerBound] = nil
    }

    /// Asks again for part of a piece that came back short.
    mutating func askAgain(_ piece: Range<UInt64>) {
        if !piece.isEmpty {
            missing.append(piece)
        }
    }

    /// Learns where a file without a known size ends; nothing past it is handed out again.
    mutating func end(at offset: UInt64) {
        let new = min(end ?? .max, offset)
        end = new
        next = min(next, new)
        missing = missing.compactMap { $0.lowerBound < new ? $0.lowerBound..<min($0.upperBound, new) : nil }
    }
}

/// How a copy of one file moves forward: it asks the server, and each answer says what to do next.
///
/// It lives on the thread of its `CopyRunner`, which hands it the answers of its requests. A
/// download and an upload are subclasses; this class keeps the requests waiting for an answer and
/// compares a range of a file of the server with one of this Mac, which both need to resume.
class FileCopy {
    let request: CopyRequest
    let tag: UInt64
    let serial: UInt32
    unowned let runner: CopyRunner

    /// How the copy ended, once it has.
    private(set) var result: Result<CopyOutcome, CopyError>?

    /// Whether the person asked to pause: the copy lets what is in flight end and then stops.
    private(set) var isPausing = false

    /// Whether an answer said the conversation broke: nothing more can be asked.
    private(set) var connectionBroken = false

    /// The bytes confirmed so far, for the progress.
    var confirmed: UInt64 = 0

    private var waiting: [UInt32: (Result<Response, any Error>) -> Void] = [:]
    private var lastNumber: UInt32 = 0

    // A comparison of a range of the server's file with one of this Mac, while it runs.
    private var comparison: (window: DataWindow, local: Int32, handle: [UInt8], difference: UInt64?, done: (UInt64) -> Void)?

    init(request: CopyRequest, tag: UInt64, serial: UInt32, runner: CopyRunner) {
        self.request = request
        self.tag = tag
        self.serial = serial
        self.runner = runner
    }

    /// The path of the file on the server.
    var remotePath: [UInt8] {
        Self.join(request.remoteFolder, request.remoteName)
    }

    /// Joins a folder of the server and a name: a name is checked, so it cannot lead out of the folder.
    static func join(_ folder: [UInt8], _ name: FileName) -> [UInt8] {
        folder.last == 0x2F ? folder + name.bytes : folder + [0x2F] + name.bytes
    }

    /// Starts the copy.
    func begin() {}

    /// Asks the copy to let what is in flight end, leave what it has to resume, and stop.
    func pause() {
        isPausing = true
        settle()
    }

    /// Stops the copy at once, without waiting for the server: it removes what it wrote, as far as it can.
    func stopNow() {}

    /// Sends one data request if the copy has one to send and the runner has room for it; returns whether it sent one.
    func sendData() -> Bool {
        sendComparison()
    }

    /// Takes the answer of one of its requests.
    func receive(_ number: UInt32, _ result: Result<Response, any Error>) {
        if let then = waiting.removeValue(forKey: number) {
            then(result)
        }
    }

    /// Called when the copy may have to move on from waiting for data, or wind down after a pause or a failure.
    func settle() {}

    /// Sends a request of control, which goes before data, and keeps what to do with its answer.
    func ask(_ make: (UInt32) -> Request, then: @escaping (Result<Response, any Error>) -> Void) {
        send(make, priority: runner.controlPriority, cost: 0, then: then)
    }

    /// Sends a READ or a WRITE, which waits for the room data has, and keeps what to do with its answer.
    func askForData(cost: Int, _ make: (UInt32) -> Request, then: @escaping (Result<Response, any Error>) -> Void) {
        send(make, priority: runner.dataPriority, cost: cost, then: then)
    }

    private func send(_ make: (UInt32) -> Request, priority: RequestPriority, cost: Int, then: @escaping (Result<Response, any Error>) -> Void) {
        lastNumber &+= 1
        waiting[lastNumber] = then
        runner.send(for: self, number: lastNumber, priority: priority, cost: cost, make)
    }

    /// Sends requests together and waits for all of their answers, which it hands over in the same order.
    func askAll(_ makers: [(UInt32) -> Request], then: @escaping ([Result<Response, any Error>]) -> Void) {
        var answers = [Result<Response, any Error>?](repeating: nil, count: makers.count)
        var left = makers.count
        for (index, make) in makers.enumerated() {
            ask(make) { answer in
                answers[index] = answer
                left -= 1
                if left == 0 {
                    then(answers.map { $0! })
                }
            }
        }
    }

    /// Sends a request whose answer nobody waits for, to clean up when stopping.
    func discard(_ make: (UInt32) -> Request) {
        runner.discard(make)
    }

    /// Ends the copy with its result.
    func finish(_ result: Result<CopyOutcome, CopyError>) {
        guard self.result == nil else {
            return
        }
        self.result = result
    }

    /// Tells the runner how many bytes are confirmed now.
    func reportProgress() {
        runner.emit(.progress(tag: tag, confirmed: confirmed))
    }

    /// Turns an answer that is not the one wanted into why the copy fails: a refusal, or a broken conversation.
    func failure(_ answer: Result<Response, any Error>) -> CopyError {
        switch answer {
        case .success(.status(_, let code, let message, _)) where code != .ok:
            return .remote(.status(code: code, message: message))
        case .success:
            // The session already refused answers of the wrong kind; this is a second barrier.
            connectionBroken = true
            return .remote(.unexpectedResponse)
        case .failure(let error):
            connectionBroken = true
            return .remote(error as? SFTPError ?? .connectionClosed)
        }
    }

    /// Returns whether an answer is a STATUS that says OK.
    static func isOK(_ answer: Result<Response, any Error>) -> Bool {
        if case .success(.status(_, .ok, _, _)) = answer {
            return true
        }
        return false
    }

    /// Returns the code of a STATUS that refuses, or `nil` for any other answer.
    static func refusal(_ answer: Result<Response, any Error>) -> StatusCode? {
        if case .success(.status(_, let code, _, _)) = answer, code != .ok {
            return code
        }
        return nil
    }

    /// The kind of a file of the server, from its mode: `nil` when the server did not give it.
    static func kind(_ attributes: FileAttributes) -> UInt32? {
        attributes.permissions.map { $0 & 0o170000 }
    }

    static let regularFile: UInt32 = 0o100000
    static let folder: UInt32 = 0o040000
    static let link: UInt32 = 0o120000

    // MARK: Comparing

    /// Reads a range of the server's open file and compares it with the same range of a file of this Mac,
    /// then hands over the first byte that differs, or the end of the range if none does.
    func compare(_ range: Range<UInt64>, of handle: [UInt8], with local: Int32, then done: @escaping (UInt64) -> Void) {
        guard !range.isEmpty else {
            done(range.upperBound)
            return
        }
        comparison = (DataWindow(from: range.lowerBound, to: range.upperBound, chunk: runner.readPiece), local, handle, nil, done)
    }

    // Ends a comparison that has nothing in flight once nothing more will be sent: a pause, or a broken conversation.
    // The runner asks every copy for data on each turn of its loop, so a comparison paused before its first READ ends there.
    private func endIdleComparison() {
        guard let running = comparison, running.window.isIdle, isPausing || connectionBroken else {
            return
        }
        comparison = nil
        running.done(min(running.difference ?? .max, running.window.low))
    }

    /// Whether a comparison is running.
    var isComparing: Bool {
        comparison != nil
    }

    private func sendComparison() -> Bool {
        guard var running = comparison, !isPausing, !connectionBroken, running.difference == nil else {
            endIdleComparison()
            return false
        }
        guard let piece = running.window.take(span: CopyRunner.maxSpan), runner.hasRoom(for: piece.count) else {
            return false
        }
        comparison = running
        let handle = running.handle
        askForData(cost: piece.count, { .read(id: $0, handle: handle, offset: piece.lowerBound, length: UInt32(piece.count)) }) { [self] answer in
            compared(piece, answer)
        }
        return true
    }

    private func compared(_ piece: Range<UInt64>, _ answer: Result<Response, any Error>) {
        guard var running = comparison else {
            return
        }
        running.window.answered(piece)
        switch answer {
        case .success(.data(_, let data)) where !data.isEmpty:
            let same = Self.matching(data, running.local, at: piece.lowerBound)
            if same < data.count {
                running.difference = min(running.difference ?? .max, piece.lowerBound + UInt64(same))
            } else {
                running.window.askAgain(piece.lowerBound + UInt64(data.count)..<piece.upperBound)
                if running.window.low > confirmed {
                    confirmed = running.window.low
                    reportProgress()
                }
            }
        case .success(.data):
            // An empty answer counts as a difference, or a server could make it ask again forever.
            running.difference = min(running.difference ?? .max, piece.lowerBound)
        default:
            // The end of the file, a refusal or a broken conversation: nothing here can be told equal.
            _ = failure(answer)
            running.difference = min(running.difference ?? .max, piece.lowerBound)
        }
        comparison = running
        guard running.window.isIdle, running.difference != nil || running.window.isHandedOut || isPausing || connectionBroken else {
            return
        }
        comparison = nil
        running.done(min(running.difference ?? .max, running.window.low))
    }

    /// Lets go of what waits for answers, so that nothing keeps the copy alive once it has ended.
    func release() {
        waiting.removeAll()
        comparison = nil
    }

    // MARK: Local files

    /// Counts how many bytes from the start are the same in the server's data and in a file of this Mac at an offset.
    static func matching(_ data: [UInt8], _ descriptor: Int32, at offset: UInt64) -> Int {
        var local = [UInt8](repeating: 0, count: data.count)
        let read = max(0, readFully(descriptor, &local, at: offset))
        if read == data.count, memcmp(data, local, read) == 0 {
            return read
        }
        var same = 0
        while same < read, data[same] == local[same] {
            same += 1
        }
        return same
    }

    /// Reads up to the size of the buffer from an offset, as many reads as it takes; returns the bytes read, or -1.
    static func readFully(_ descriptor: Int32, _ buffer: inout [UInt8], at offset: UInt64) -> Int {
        var done = 0
        while done < buffer.count {
            let read = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + done, $0.count - done, off_t(offset) + off_t(done)) }
            if read < 0 {
                if errno == EINTR { continue }
                return -1
            }
            if read == 0 {
                break
            }
            done += read
        }
        return done
    }

    /// Writes all the bytes at an offset, as many writes as it takes.
    ///
    /// - Throws: `CopyError.noSpace` when the disk is full, or `CopyError.local` with the `errno`.
    static func writeFully(_ descriptor: Int32, _ bytes: [UInt8], at offset: UInt64) throws {
        var done = 0
        while done < bytes.count {
            let written = bytes.withUnsafeBytes { pwrite(descriptor, $0.baseAddress! + done, $0.count - done, off_t(offset) + off_t(done)) }
            if written < 0 {
                if errno == EINTR { continue }
                throw errno == ENOSPC ? CopyError.noSpace : CopyError.local(errno)
            }
            done += written
        }
    }

    /// Forces a file to the disk itself, not only to the disk's cache.
    static func forceToDisk(_ descriptor: Int32) {
        if fcntl(descriptor, F_FULLFSYNC) != 0 {
            fsync(descriptor)
        }
    }
}
