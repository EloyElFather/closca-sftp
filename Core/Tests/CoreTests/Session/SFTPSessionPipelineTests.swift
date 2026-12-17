// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import Testing
@testable import Core

private func requestID(_ packet: [UInt8]) -> UInt32 {
    UInt32(packet[1]) << 24 | UInt32(packet[2]) << 16 | UInt32(packet[3]) << 8 | UInt32(packet[4])
}

private func okReply(_ id: UInt32) -> [UInt8] {
    var writer = ByteWriter()
    writer.writeUInt8(101)
    writer.writeUInt32(id)
    writer.writeUInt32(0)
    writer.writeString([])
    writer.writeString([])
    return writer.bytes
}

private func attributesReply(_ id: UInt32) -> [UInt8] {
    var writer = ByteWriter()
    writer.writeUInt8(105)
    writer.writeUInt32(id)
    writer.writeUInt32(0)
    return writer.bytes
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func update<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&value) } }
}

private func later(_ seconds: Double = 30) -> DispatchTime {
    .now() + seconds
}

private let path: [UInt8] = [0x2F, 0x61]

@Suite("SFTP session with many requests in flight", .timeLimit(.minutes(1)), .onOwnThreads)
struct SFTPSessionPipelineTests {
    @Test("Hands each reply to its request when the server answers in another order")
    func matchesRepliesInAnyOrder() throws {
        let held = Box<[[UInt8]]>([])
        let transport = ScriptedTransport(answering: { packet in
            if packet[0] == 1 { return [versionReply] }
            return held.update { held in
                held.append(okReply(requestID(packet)))
                guard held.count == 10 else { return [] }
                return held.reversed()
            }
        })
        let session = try SFTPSession(transport: transport)
        let inbox = ReplyInbox()
        for tag in 0..<10 {
            session.send({ .remove(id: $0, path: path) }, priority: .interactive, to: inbox, tag: UInt64(tag))
        }
        var tags: [UInt64] = []
        for _ in 0..<10 {
            let reply = try #require(inbox.next(until: later()))
            guard case .success(.status(_, .ok, _, _)) = reply.result else {
                Issue.record("not a success: \(reply.result)")
                return
            }
            tags.append(reply.tag)
        }
        #expect(tags == Array((0..<10).reversed()))
    }

    @Test("Writes what a pane asks before the data still queued")
    func writesPanesBeforeQueuedData() throws {
        let transport = ScriptedTransport(answering: { packet in
            switch packet[0] {
            case 1: [versionReply]
            case MessageType.stat.rawValue: [attributesReply(requestID(packet))]
            default: []
            }
        })
        let session = try SFTPSession(transport: transport)
        let inbox = ReplyInbox()
        for tag in 0..<100 {
            session.send({ .read(id: $0, handle: [0x68], offset: UInt64(tag) * 32_768, length: 32_768) }, priority: .data, to: inbox, tag: UInt64(tag))
        }
        #expect(waitUntil(seconds: 30) { transport.sent.count == 1 + 8 })
        _ = try session.attributes(of: path)
        let types = transport.sent.map { $0[0] }
        #expect(types.filter { $0 == MessageType.read.rawValue }.count == 8)
        #expect(types.last == MessageType.stat.rawValue)
        session.close()
    }

    @Test("Fails every request still waiting when the stream ends, and any later one at once")
    func failsPendingRequestsAtTheEnd() throws {
        let transport = ScriptedTransport(answering: { packet in packet[0] == 1 ? [versionReply] : [] })
        let session = try SFTPSession(transport: transport)
        let inbox = ReplyInbox()
        for tag in 0..<5 {
            session.send({ .remove(id: $0, path: path) }, priority: .interactive, to: inbox, tag: UInt64(tag))
        }
        #expect(waitUntil(seconds: 30) { transport.sent.count == 6 })
        transport.close()
        for _ in 0..<5 {
            let reply = try #require(inbox.next(until: later()))
            #expect(throws: SFTPError.connectionClosed) { try reply.result.get() }
        }
        #expect(throws: TransportError.closed) { try session.attributes(of: path) }
    }

    @Test("Closes the transport and fails every request still waiting when a reply cannot answer its request")
    func closesOnAReplyThatBreaksTheProtocol() throws {
        let transport = ScriptedTransport(answering: { packet in
            switch packet[0] {
            case 1: [versionReply]
            case MessageType.stat.rawValue: [okReply(requestID(packet))]
            default: []
            }
        })
        let session = try SFTPSession(transport: transport)
        let inbox = ReplyInbox()
        for tag in 0..<3 {
            session.send({ .remove(id: $0, path: path) }, priority: .interactive, to: inbox, tag: UInt64(tag))
        }
        #expect(throws: SFTPError.unexpectedResponse) { try session.attributes(of: path) }
        #expect(transport.isClosed)
        for _ in 0..<3 {
            let reply = try #require(inbox.next(until: later()))
            #expect(throws: SFTPError.unexpectedResponse) { try reply.result.get() }
        }
    }

    @Test("Gives nothing to an abandoned inbox, and goes on giving to the others")
    func dropsTheRepliesOfAnAbandonedInbox() throws {
        let held = Box<[[UInt8]]>([])
        let transport = ScriptedTransport(answering: { packet in
            if packet[0] == 1 { return [versionReply] }
            held.update { $0.append(okReply(requestID(packet))) }
            return []
        })
        let session = try SFTPSession(transport: transport)
        let abandoned = ReplyInbox()
        let kept = ReplyInbox()
        for tag in 0..<3 {
            session.send({ .remove(id: $0, path: path) }, priority: .interactive, to: abandoned, tag: UInt64(tag))
            session.send({ .remove(id: $0, path: path) }, priority: .interactive, to: kept, tag: UInt64(tag))
        }
        #expect(waitUntil(seconds: 30) { held.update { $0.count } == 6 })
        session.abandon(abandoned)
        transport.release(held.update { $0 })
        for _ in 0..<3 {
            let reply = try #require(kept.next(until: later()))
            #expect(throws: Never.self) { try reply.result.get() }
        }
        #expect(abandoned.next(until: .now() + 0.2) == nil)
        #expect(!transport.isClosed)
    }

    @Test("Answers two threads that call it at the same time")
    func servesTwoThreadsAtOnce() throws {
        let transport = ScriptedTransport(answering: { packet in
            [packet[0] == 1 ? versionReply : okReply(requestID(packet))]
        })
        let session = try SFTPSession(transport: transport)
        let failures = Box(0)
        let latches = [Latch<Void>(), Latch<Void>()]
        for latch in latches {
            Thread.detachNewThread {
                for _ in 0..<1_000 {
                    if (try? session.remove(path)) == nil {
                        failures.update { $0 += 1 }
                    }
                }
                latch.set(())
            }
        }
        for latch in latches {
            #expect(latch.wait(until: Date().addingTimeInterval(30)) != nil)
        }
        #expect(failures.update { $0 } == 0)
        #expect(transport.sent.count == 2_001)
    }

    @Test("Closes the transport when a packet comes before the VERSION, or a second VERSION comes")
    func refusesPacketsOutOfTheHandshake() throws {
        let early = ScriptedTransport(replies: [okReply(1)])
        #expect(throws: SFTPError.unexpectedResponse) { try SFTPSession(transport: early) }
        #expect(early.isClosed)

        let twice = ScriptedTransport(replies: [versionReply, versionReply])
        let session = try SFTPSession(transport: twice)
        #expect(throws: SFTPError.unexpectedResponse) { try session.attributes(of: path) }
        #expect(twice.isClosed)
    }

    @Test("Closes the connection once the session is let go")
    func closesWhenLetGo() throws {
        let transport = ScriptedTransport { packet in packet.first == 1 ? [versionReply] : [] }
        do {
            let session = try SFTPSession(transport: transport)
            #expect(!transport.isClosed)
            withExtendedLifetime(session) {}
        }

        let deadline = Date().addingTimeInterval(10)
        while !transport.isClosed, Date() < deadline {
            usleep(10_000)
        }
        #expect(transport.isClosed)
    }
}
