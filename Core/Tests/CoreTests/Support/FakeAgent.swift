// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// A key agent of its own for a test: it says it has no keys, takes any key it is given, and notes the kind of each message.
///
/// It keeps no key: only the number that says what each message is, so a test can tell
/// whether `ssh` handed a key to it (`addIdentity`).
final class FakeAgent: @unchecked Sendable {
    /// The kind of message `ssh` sends to hand a key over.
    static let addIdentity: UInt8 = 17
    /// The kind of message that hands a key over with limits on its use.
    static let addIdentityConstrained: UInt8 = 25

    /// Where the agent listens.
    let socketPath: String

    private let listener: Int32
    private let kinds = OSAllocatedUnfairLock<[UInt8]>(initialState: [])

    /// Starts listening at the path, which must not exist yet.
    init(socketPath: String) throws {
        self.socketPath = socketPath
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else {
            throw TemporarySSHDError.failed("socket: \(errno)")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(listener)
            throw TemporarySSHDError.failed("the agent socket path is too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path + [0]) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 8) == 0 else {
            close(listener)
            throw TemporarySSHDError.failed("bind or listen: \(errno)")
        }
        let thread = Thread { [self] in acceptConnections() }
        thread.name = "Fake key agent"
        thread.start()
    }

    /// The kind of each message received, in order.
    var received: [UInt8] {
        kinds.withLock { $0 }
    }

    /// Tells whether a key was handed to the agent.
    var receivedKey: Bool {
        received.contains { $0 == Self.addIdentity || $0 == Self.addIdentityConstrained }
    }

    /// Stops listening and removes the socket.
    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        unlink(socketPath)
    }

    private func acceptConnections() {
        while true {
            let connection = accept(listener, nil, nil)
            if connection < 0 {
                if errno == EINTR {
                    continue
                }
                return
            }
            let thread = Thread { [self] in serve(connection) }
            thread.start()
        }
    }

    private func serve(_ connection: Int32) {
        defer { close(connection) }
        while let message = readMessage(connection), let kind = message.first {
            kinds.withLock { $0.append(kind) }
            let reply: [UInt8] = switch kind {
            // The identities it has: none.
            case 11: [0, 0, 0, 5, 12, 0, 0, 0, 0]
            // A key handed over: taken.
            case Self.addIdentity, Self.addIdentityConstrained: [0, 0, 0, 1, 6]
            default: [0, 0, 0, 1, 5]
            }
            guard write(connection, reply, reply.count) == reply.count else {
                return
            }
        }
    }

    // A length of four bytes and as many bytes; nothing above 256 KiB is a message of a test.
    private func readMessage(_ connection: Int32) -> [UInt8]? {
        guard let header = read(4, from: connection) else {
            return nil
        }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= 256 * 1024 else {
            return nil
        }
        return read(length, from: connection)
    }

    private func read(_ count: Int, from connection: Int32) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let result = bytes.withUnsafeMutableBytes { Darwin.read(connection, $0.baseAddress! + done, count - done) }
            if result > 0 {
                done += result
            } else if result < 0, errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return bytes
    }
}
