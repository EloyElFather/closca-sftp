// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import os
@testable import Core
import Foundation

/// A slow link between `ssh` and a server on this Mac: it listens on a local port and forwards
/// to the target with a delay, a speed cap and a small buffer in each direction.
///
/// Only measurements use it; each connection it accepts is forwarded by threads of its own.
final class SimulatedLink: @unchecked Sendable {
    /// The local port `ssh` connects to.
    let port: UInt16

    private let listener: Int32
    private let lock = NSLock()
    private var sockets: [Int32] = []
    private var stopped = false

    /// Starts listening.
    ///
    /// - Parameters:
    ///   - target: The port on 127.0.0.1 it forwards to.
    ///   - roundTrip: Seconds a byte takes to go and come back, half in each direction.
    ///   - bytesPerSecond: The speed cap in each direction, or 0 for none.
    ///   - buffer: The bytes that may wait in each direction before the sender is held.
    init(target: UInt16, roundTrip: Double, bytesPerSecond: Double, buffer: Int) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(listener, pointer, length) == 0 && getsockname(listener, pointer, &length) == 0
            }
        }
        guard listener >= 0, bound, listen(listener, 4) == 0 else {
            close(listener)
            throw TransportError.systemCallFailed(errno: errno)
        }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        let oneWay = roundTrip / 2
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else {
                    return
                }
                guard let upstream = Self.connect(to: target) else {
                    close(client)
                    continue
                }
                var on: Int32 = 1
                for socket in [client, upstream] {
                    // Writing to a connection the other side closed must fail, not end the tests with SIGPIPE.
                    setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                    setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
                }
                lock.withLock { sockets += [client, upstream] }
                let ends = Latch<Void>()
                let remaining = OSAllocatedUnfairLock(initialState: 2)
                let finished: @Sendable () -> Void = {
                    if remaining.withLock({ $0 -= 1; return $0 }) == 0 {
                        ends.set(())
                    }
                }
                Pump.start(from: client, to: upstream, oneWay: oneWay, rate: bytesPerSecond, limit: buffer, done: finished)
                Pump.start(from: upstream, to: client, oneWay: oneWay, rate: bytesPerSecond, limit: buffer, done: finished)
                Thread.detachNewThread {
                    _ = ends.wait(until: nil)
                    close(client)
                    close(upstream)
                }
            }
        }
    }

    /// Stops listening and cuts every connection.
    func stop() {
        let open: [Int32] = lock.withLock {
            guard !stopped else {
                return []
            }
            stopped = true
            return sockets
        }
        shutdown(listener, SHUT_RDWR)
        close(listener)
        for socket in open {
            shutdown(socket, SHUT_RDWR)
        }
    }

    deinit {
        stop()
    }

    private static func connect(to port: UInt16) -> Int32? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected else {
            close(descriptor)
            return nil
        }
        return descriptor
    }
}

// One direction of a connection: a thread reads and queues, another writes each chunk when it is due.
private final class Pump: @unchecked Sendable {
    private let condition = NSCondition()
    private var queue: [(due: UInt64, data: [UInt8])] = []
    private var queued = 0
    private var departure: UInt64 = 0
    private var ended = false

    static func start(from: Int32, to: Int32, oneWay: Double, rate: Double, limit: Int, done: @escaping @Sendable () -> Void) {
        let pump = Pump()
        Thread.detachNewThread { pump.read(from: from, oneWay: oneWay, rate: rate, limit: limit) }
        Thread.detachNewThread {
            pump.write(to: to)
            done()
        }
    }

    private func read(from descriptor: Int32, oneWay: Double, rate: Double, limit: Int) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            condition.lock()
            guard count > 0 else {
                ended = true
                condition.broadcast()
                condition.unlock()
                return
            }
            while queued > limit {
                condition.wait()
            }
            let now = DispatchTime.now().uptimeNanoseconds
            let start = max(now, departure)
            departure = start + (rate > 0 ? UInt64(Double(count) / rate * 1e9) : 0)
            queue.append((departure + UInt64(oneWay * 1e9), Array(buffer[0..<count])))
            queued += count
            condition.broadcast()
            condition.unlock()
        }
    }

    private func write(to descriptor: Int32) {
        let timers = kqueue()
        defer { close(timers) }
        while true {
            condition.lock()
            while queue.isEmpty && !ended {
                condition.wait()
            }
            guard let next = queue.first else {
                condition.unlock()
                shutdown(descriptor, SHUT_WR)
                return
            }
            condition.unlock()
            let now = DispatchTime.now().uptimeNanoseconds
            if next.due > now {
                Self.wait(min(next.due - now, 1_000_000_000), on: timers)
                continue
            }
            condition.lock()
            queue.removeFirst()
            queued -= next.data.count
            condition.broadcast()
            condition.unlock()
            var written = 0
            while written < next.data.count {
                let count = next.data.withUnsafeBufferPointer {
                    Darwin.write(descriptor, $0.baseAddress! + written, next.data.count - written)
                }
                guard count > 0 else {
                    return
                }
                written += count
            }
        }
    }

    /// Waits this many nanoseconds with a kqueue timer marked critical, which macOS does not stretch.
    ///
    /// Measured: with `taskpolicy -b`, `usleep` of 20 ms lasts about 107 ms, and each round trip of a
    /// link of 20 ms about 190 ms; this timer lasts 20 ms, also in the background.
    private static func wait(_ nanoseconds: UInt64, on timers: Int32) {
        guard timers >= 0 else {
            usleep(UInt32(nanoseconds / 1_000))
            return
        }
        var change = kevent64_s(
            ident: 1, filter: Int16(EVFILT_TIMER), flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: UInt32(NOTE_NSECONDS | NOTE_CRITICAL), data: Int64(nanoseconds), udata: 0, ext: (0, 0)
        )
        var fired = kevent64_s()
        _ = kevent64(timers, &change, 1, &fired, 1, 0, nil)
    }
}
