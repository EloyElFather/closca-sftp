// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser

@Suite("Transfer conflicts")
struct TransferConflictTests {
    private static func conflict(_ existing: TransferQueue.FileFacts, _ incoming: TransferQueue.FileFacts) -> TransferQueue.Conflict {
        TransferQueue.Conflict(name: "a", folder: "/d", existing: existing, incoming: incoming, canContinue: false)
    }

    @Test("Looks the same only with the size and the date replacing if changed looks at")
    func looksSame() {
        let facts = TransferQueue.FileFacts(size: 10, seconds: 1_000)
        #expect(Self.conflict(facts, facts).looksSame)
        #expect(!Self.conflict(facts, TransferQueue.FileFacts(size: 11, seconds: 1_000)).looksSame)
        #expect(!Self.conflict(facts, TransferQueue.FileFacts(size: 10, seconds: 1_001)).looksSame)
        #expect(!Self.conflict(facts, TransferQueue.FileFacts(size: 10, seconds: nil)).looksSame)
        #expect(!Self.conflict(TransferQueue.FileFacts(size: nil, seconds: 1_000), facts).looksSame)
    }
}
