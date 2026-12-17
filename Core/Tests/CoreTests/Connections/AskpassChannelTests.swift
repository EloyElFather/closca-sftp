// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Askpass channel", .timeLimit(.minutes(1)), .onOwnThreads)
struct AskpassChannelTests {
    // Two connected sockets, closed when the test is over.
    private final class SocketPair {
        let near: Int32
        private(set) var far: Int32?

        init() throws {
            var descriptors: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
            near = descriptors[0]
            far = descriptors[1]
        }

        func write(_ bytes: [UInt8]) throws {
            let descriptor = try #require(far)
            try PipeIO.writeAll(bytes, to: descriptor)
        }

        // Closes the far end, and returns once the near end can tell.
        //
        // A program that is being launched at that moment has a copy of every descriptor
        // for an instant, and until it lets go of them the far end is not closed for the
        // near one: a write to it would still succeed (measured: 25 of 200,000).
        func closeFar() {
            guard let far else {
                return
            }
            close(far)
            self.far = nil
            var waited = pollfd(fd: near, events: Int16(POLLIN), revents: 0)
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                waited.revents = 0
                if poll(&waited, 1, 100) > 0, waited.revents & Int16(POLLHUP) != 0 {
                    return
                }
            }
        }

        // Hands the far end over to the caller, who closes it.
        func takeFar() throws -> Int32 {
            let descriptor = try #require(far)
            far = nil
            return descriptor
        }

        deinit {
            closeFar()
            close(near)
        }
    }

    private static func length(_ value: Int) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt32(UInt32(value))
        return writer.bytes
    }

    @Test("Carries a message from one end to the other")
    func carriesMessage() throws {
        let sockets = try SocketPair()
        let far = try #require(sockets.far)

        try AskpassChannel.send([0x01, 0x00, 0xFF], to: far)

        #expect(try AskpassChannel.receive(from: sockets.near) == [0x01, 0x00, 0xFF])
    }

    @Test("Puts the length in front of the message, as 4 bytes")
    func framesMessage() throws {
        let sockets = try SocketPair()
        let far = try #require(sockets.far)

        try AskpassChannel.send([0x68, 0x69], to: far)

        #expect(try PipeIO.readChunk(from: sockets.near, upTo: 64) == [0, 0, 0, 2, 0x68, 0x69])
    }

    @Test("Carries a message of the maximum size")
    func carriesLargestMessage() throws {
        let sockets = try SocketPair()
        let far = try #require(sockets.far)
        let message = [UInt8](repeating: 0x61, count: AskpassChannel.maxMessageLength)
        Thread.detachNewThread {
            // If it cannot be sent, the end of the stream makes the wait below fail instead of hang.
            if (try? AskpassChannel.send(message, to: far)) == nil {
                shutdown(far, SHUT_WR)
            }
        }

        #expect(try AskpassChannel.receive(from: sockets.near) == message)
    }

    @Test("Receives two messages that arrive together one at a time")
    func receivesMessagesOneAtATime() throws {
        let sockets = try SocketPair()
        try sockets.write([0, 0, 0, 1, 0x41, 0, 0, 0, 2, 0x42, 0x43])

        #expect(try AskpassChannel.receive(from: sockets.near) == [0x41])
        #expect(try AskpassChannel.receive(from: sockets.near) == [0x42, 0x43])
    }

    @Test("Refuses a message of length zero")
    func refusesEmptyMessage() throws {
        let sockets = try SocketPair()
        try sockets.write(Self.length(0))

        #expect(throws: AskpassError.emptyMessage) {
            try AskpassChannel.receive(from: sockets.near)
        }
    }

    @Test("Refuses a message that is too large as soon as it knows its length")
    func refusesTooLargeMessage() throws {
        let sockets = try SocketPair()
        try sockets.write(Self.length(AskpassChannel.maxMessageLength + 1))
        sockets.closeFar()

        #expect(throws: AskpassError.messageTooLarge) {
            try AskpassChannel.receive(from: sockets.near)
        }
    }

    @Test("Reports a connection that closes before the message is complete", arguments: [
        [],
        [0, 0],
        [0, 0, 0, 5],
        [0, 0, 0, 5, 0x61, 0x62],
    ] as [[UInt8]])
    func reportsClosedConnection(sent: [UInt8]) throws {
        let sockets = try SocketPair()
        try sockets.write(sent)
        sockets.closeFar()

        #expect(throws: AskpassError.connectionClosed) {
            try AskpassChannel.receive(from: sockets.near)
        }
    }

    @Test("Throws instead of dying when it sends to an end that has closed")
    func sendToClosedEndThrows() throws {
        let sockets = try SocketPair()
        sockets.closeFar()

        #expect(throws: AskpassError.connectionClosed) {
            try AskpassChannel.send([0x01], to: sockets.near)
        }
    }

    @Test("Throws instead of dying when the other end closes between two messages")
    func secondSendToClosedEndThrows() throws {
        let sockets = try SocketPair()
        try AskpassChannel.send([0x01], to: sockets.near)
        sockets.closeFar()

        #expect(throws: AskpassError.connectionClosed) {
            try AskpassChannel.send([0x02], to: sockets.near)
        }
    }

    @Test("Throws when the other end closes in the middle of a message")
    func sendCutShortThrows() throws {
        let sockets = try SocketPair()
        let far = try sockets.takeFar()
        Thread.detachNewThread {
            _ = try? PipeIO.readChunk(from: far, upTo: 4)
            close(far)
        }
        let message = [UInt8](repeating: 0x61, count: AskpassChannel.maxMessageLength)

        #expect(throws: AskpassError.connectionClosed) {
            try AskpassChannel.send(message, to: sockets.near)
        }
    }

    @Test("Refuses to send an empty message or one that is too large")
    func refusesToSendBadLengths() throws {
        let sockets = try SocketPair()
        sockets.closeFar()

        #expect(throws: AskpassError.emptyMessage) {
            try AskpassChannel.send([], to: sockets.near)
        }
        #expect(throws: AskpassError.messageTooLarge) {
            try AskpassChannel.send([UInt8](repeating: 0, count: AskpassChannel.maxMessageLength + 1), to: sockets.near)
        }
    }

    @Test("Reports a descriptor that is not open")
    func reportsBadDescriptor() {
        #expect(throws: AskpassError.systemCallFailed(errno: EBADF)) {
            try AskpassChannel.send([0x01], to: -1)
        }
        #expect(throws: AskpassError.systemCallFailed(errno: EBADF)) {
            try AskpassChannel.receive(from: -1)
        }
    }

    @Test("Serves a child of the main ssh for the destination, and a child of the jump for the jump while the jump is a child of the main ssh", arguments: [
        (peerUser: 501, peerParent: 4321, jump: nil, jumpParent: nil, expected: PromptRequest.Origin.destination),
        (peerUser: 501, peerParent: 4321, jump: 5000, jumpParent: 4321, expected: .destination),
        (peerUser: 501, peerParent: 5000, jump: 5000, jumpParent: 4321, expected: .jump),
        (peerUser: 502, peerParent: 5000, jump: 5000, jumpParent: 4321, expected: nil),
        (peerUser: 501, peerParent: 5000, jump: 5000, jumpParent: 1, expected: nil),
        (peerUser: 501, peerParent: 5000, jump: 5000, jumpParent: 4322, expected: nil),
        (peerUser: 501, peerParent: 5000, jump: 5000, jumpParent: nil, expected: nil),
        (peerUser: 501, peerParent: 5000, jump: nil, jumpParent: 4321, expected: nil),
        (peerUser: 501, peerParent: 5001, jump: 5000, jumpParent: 4321, expected: nil),
        (peerUser: 501, peerParent: nil, jump: 5000, jumpParent: 4321, expected: nil),
        (peerUser: 502, peerParent: 4321, jump: 5000, jumpParent: 4321, expected: nil),
    ] as [(peerUser: uid_t, peerParent: pid_t?, jump: pid_t?, jumpParent: pid_t?, expected: PromptRequest.Origin?)])
    func tellsOrigin(peerUser: uid_t, peerParent: pid_t?, jump: pid_t?, jumpParent: pid_t?, expected: PromptRequest.Origin?) {
        let origin = AskpassChannel.origin(
            peerUser: peerUser, peerParent: peerParent, user: 501, main: 4321, jump: jump, jumpParent: jumpParent
        )

        #expect(origin == expected)
    }

    @Test("Tells the user, the process and the parent of the process at the other end")
    func identifiesPeer() throws {
        let sockets = try SocketPair()

        let peer = try #require(AskpassChannel.peer(of: sockets.near))

        #expect(peer.user == geteuid())
        #expect(peer.process == getpid())
        #expect(peer.parent == getppid())
        #expect(AskpassChannel.parent(of: getpid()) == getppid())
    }

    @Test("Tells no parent of a process that does not exist")
    func tellsNoParentOfMissingProcess() {
        #expect(AskpassChannel.parent(of: 0) == nil)
        #expect(AskpassChannel.parent(of: -1) == nil)
        #expect(AskpassChannel.parent(of: 99_999_999) == nil)
    }

    @Test("Tells nothing about a descriptor that is not a socket")
    func identifiesNoPeerOfPipe() throws {
        let pipe = try PipeIO.makePipe()
        defer {
            close(pipe.readEnd)
            close(pipe.writeEnd)
        }

        #expect(AskpassChannel.peer(of: pipe.readEnd) == nil)
    }

    @Test("Accepts a socket path of 103 bytes and refuses one of 104")
    func limitsSocketPath() throws {
        let longest = "/" + String(repeating: "a", count: 102)

        let length = try AskpassChannel.withAddress(of: longest) { _, length in length }
        #expect(Int(length) == MemoryLayout<sockaddr_un>.size)
        #expect(throws: AskpassError.socketPathTooLong) {
            try AskpassChannel.withAddress(of: longest + "a") { _, _ in }
        }
    }

    @Test("Writes the path into the socket address, ended by a zero")
    func writesSocketAddress() throws {
        let path = try AskpassChannel.withAddress(of: "/tmp/x/s") { address, _ in
            address.withMemoryRebound(to: sockaddr_un.self, capacity: 1) { pointer in
                (family: pointer.pointee.sun_family, path: withUnsafeBytes(of: pointer.pointee.sun_path) { Array($0) })
            }
        }

        #expect(path.family == sa_family_t(AF_UNIX))
        #expect(Array(path.path.prefix(9)) == Array("/tmp/x/s".utf8) + [0])
    }
}
