// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// Plays the part of a server on a thread of its own: answers each packet the session writes and records what is sent.
///
/// With `init(replies:)` each request gets the next scripted reply, and the stream ends when they run out.
/// With `init(answering:)` a function gives the replies to each request, none or several, and
/// `release(_:)` hands over replies held back, so they can come in any order.
final class ScriptedTransport: PacketLoop, @unchecked Sendable {
    private let condition = NSCondition()
    private var replies: [[UInt8]]
    private let answer: (@Sendable ([UInt8]) -> [[UInt8]])?
    private var released: [[UInt8]] = []
    private var woken = false
    private var closed = false
    private var recorded: [[UInt8]] = []

    init(replies: [[UInt8]]) {
        self.replies = replies
        answer = nil
    }

    init(answering answer: @escaping @Sendable ([UInt8]) -> [[UInt8]]) {
        replies = []
        self.answer = answer
    }

    /// The packets written so far, without their length.
    var sent: [[UInt8]] {
        condition.withLock { recorded }
    }

    var isClosed: Bool {
        condition.withLock { closed }
    }

    /// Hands over replies that were held back.
    func release(_ packets: [[UInt8]]) {
        condition.withLock {
            released += packets
            condition.signal()
        }
    }

    func start(_ delegate: any PacketLoopDelegate) {
        let thread = Thread { [self] in
            let error = run(delegate)
            // Whatever ended the loop, the transport is closed from then on, as the real one is.
            condition.withLock { closed = true }
            delegate.loopEnded(error)
        }
        thread.name = "Scripted server"
        thread.start()
    }

    func wake() {
        condition.withLock {
            woken = true
            condition.signal()
        }
    }

    func close() {
        condition.withLock {
            closed = true
            condition.signal()
        }
    }

    // Answers until the replies run out, the session throws or the transport is closed.
    private func run(_ delegate: any PacketLoopDelegate) -> (any Error)? {
        while true {
            condition.lock()
            if closed {
                condition.unlock()
                return nil
            }
            if !released.isEmpty {
                let packet = released.removeFirst()
                condition.unlock()
                if let error = hand(packet, to: delegate) {
                    return error
                }
                continue
            }
            condition.unlock()

            if let packet = delegate.nextPacket() {
                condition.lock()
                guard !closed else {
                    condition.unlock()
                    return nil
                }
                recorded.append(packet)
                var answers: [[UInt8]]
                if let answer {
                    answers = []
                    condition.unlock()
                    answers = answer(packet)
                } else if replies.isEmpty {
                    condition.unlock()
                    return nil
                } else {
                    answers = [replies.removeFirst()]
                    condition.unlock()
                }
                for reply in answers {
                    if let error = hand(reply, to: delegate) {
                        return error
                    }
                }
                continue
            }

            condition.lock()
            if !woken && !closed && released.isEmpty {
                _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
            }
            woken = false
            condition.unlock()
        }
    }

    // Gives a reply to the session; one it cannot trust closes the transport first, as the real loop does.
    private func hand(_ packet: [UInt8], to delegate: any PacketLoopDelegate) -> (any Error)? {
        do {
            try delegate.received(packet)
            return nil
        } catch {
            condition.withLock { closed = true }
            return error
        }
    }
}
