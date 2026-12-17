// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import Testing
@testable import Core

@Suite("Reply inbox", .timeLimit(.minutes(1)), .onOwnThreads)
struct ReplyInboxTests {
    private static func reply(_ tag: UInt64) -> Reply {
        Reply(tag: tag, result: .success(.status(id: 1, code: .ok, message: [], languageTag: [])))
    }

    @Test("Wakes the thread that waits as soon as a reply arrives")
    func wakesTheWaitingThread() {
        let inbox = ReplyInbox()
        Thread.detachNewThread {
            usleep(50_000)
            inbox.add(Self.reply(7))
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let reply = inbox.next(until: .now() + 20)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        #expect(reply?.tag == 7)
        #expect(elapsed < 5)
    }

    @Test("Gives nothing once the deadline passes without a reply")
    func givesNothingAfterTheDeadline() {
        let inbox = ReplyInbox()
        #expect(inbox.next(until: .now() + 0.05) == nil)
    }

    @Test("Hands the replies over in the order they arrived")
    func keepsTheOrder() {
        let inbox = ReplyInbox()
        for tag in 0..<5 {
            inbox.add(Self.reply(UInt64(tag)))
        }
        let tags = (0..<5).compactMap { _ in inbox.next(until: .now() + 1)?.tag }
        #expect(tags == [0, 1, 2, 3, 4])
    }
}
