// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Protection this process runs with")
struct RuntimeProtectionTests {
    @Test("Lets saved secrets go unasked only with Hardened Runtime and no debugging permission", arguments: [
        (UInt32?.some(0x0001_0000), true),
        (0x0001_0004, false),
        (0x0000_0004, false),
        (0, false),
        (nil, false),
        (0x2201_0301, true),
        (0x2201_0305, false),
    ])
    func allowsOnlyProtected(status: UInt32?, allows: Bool) {
        #expect(RuntimeProtection.allowsUnaskedSecrets(status: status) == allows)
    }

    @Test("Reads the status of this process")
    func readsStatusOfThisProcess() {
        #expect(RuntimeProtection.statusOfThisProcess() != nil)
    }
}
