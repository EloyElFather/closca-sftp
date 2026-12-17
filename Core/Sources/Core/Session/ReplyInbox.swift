// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation

/// The reply to a request sent without waiting, with the tag it was sent with.
public struct Reply: Sendable {
    /// The tag given when the request was sent.
    public let tag: UInt64
    /// The reply, or why there is none.
    public let result: Result<Response, any Error>
}

/// The replies of requests sent without waiting, in the order they arrive; one thread waits for them.
public final class ReplyInbox: @unchecked Sendable {
    // Guards `replies`, and wakes the thread that waits for them.
    private let condition = NSCondition()
    private var replies: [Reply] = []
    private var head = 0

    /// Creates an empty inbox.
    public init() {}

    /// Waits for the next reply until the deadline, and returns `nil` if the deadline passes first.
    public func next(until deadline: DispatchTime) -> Reply? {
        condition.lock()
        defer { condition.unlock() }
        while head == replies.count {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else {
                return nil
            }
            let seconds = Double(deadline.uptimeNanoseconds - now) / 1e9
            condition.wait(until: Date(timeIntervalSinceNow: seconds))
        }
        let reply = replies[head]
        head += 1
        if head == replies.count {
            replies.removeAll(keepingCapacity: true)
            head = 0
        }
        return reply
    }

    /// Adds a reply and wakes the thread that waits.
    func add(_ reply: Reply) {
        condition.lock()
        defer { condition.unlock() }
        replies.append(reply)
        condition.signal()
    }
}
