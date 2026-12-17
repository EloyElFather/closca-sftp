// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser

struct PermissionChangeTests {
    @Test("Changes only the bits touched and keeps the others, without the type bits", arguments: [
        (0o022, 0o000, 0o100755, 0o755),
        (0o022, 0o020, 0o4755, 0o4775),
        (0o100, 0o777, 0o644, 0o744),
        (0o4000, 0o4000, 0o100755, 0o4755),
        (0o1000, 0o0000, 0o41777, 0o777),
        (0o170000, 0o170000, 0o644, 0o644),
        (0o7777, 0o640, 0o100755, 0o640),
    ] as [(UInt32, UInt32, UInt32, UInt32)])
    func appliesTouchedBits(touched: UInt32, values: UInt32, mode: UInt32, result: UInt32) {
        #expect(PermissionChange(touched: touched, values: values).applied(to: mode) == result)
    }

    @Test("Sets a mode nobody knows only when all twelve bits were touched")
    func appliesToUnknownMode() {
        #expect(PermissionChange(touched: 0o7777, values: 0o640).applied(to: nil) == 0o640)
        #expect(PermissionChange(touched: 0o7777, values: 0o170640).applied(to: nil) == 0o640)
        #expect(PermissionChange(touched: 0o0777, values: 0o640).applied(to: nil) == nil)
        #expect(PermissionChange(touched: 0o022, values: 0).applied(to: nil) == nil)
    }

    @Test("Keeps only the bits that are permissions")
    func keepsPermissionBits() {
        let change = PermissionChange(touched: 0o177777, values: 0o177777)
        #expect(change.touched == 0o7777)
        #expect(change.values == 0o7777)
        #expect(PermissionChange(touched: 0o100, values: 0o777).values == 0o100)
    }

    @Test("Tells whether a bit is on, off or mixed among several modes", arguments: [
        (0o020, [0o644, 0o664], PermissionChange.BitState.mixed),
        (0o400, [0o644, 0o664], .on),
        (0o001, [0o644, 0o664], .off),
        (0o400, [0o644, nil], .mixed),
        (0o400, [nil], .mixed),
        (0o400, [0o100644], .on),
        (0o400, [], .off),
    ] as [(UInt32, [UInt32?], PermissionChange.BitState)])
    func tellsBitState(bit: UInt32, modes: [UInt32?], state: PermissionChange.BitState) {
        #expect(PermissionChange.state(ofBit: bit, in: modes) == state)
    }

    @Test("Writes permission bits in octal, with three digits or four when a special bit is set", arguments: [
        (0o755, "755"),
        (0o777, "777"),
        (0o1000, "1000"),
        (0o4755, "4755"),
        (0o1777, "1777"),
        (0o7777, "7777"),
        (0, "000"),
        (0o7, "007"),
        (0o100644, "644"),
    ] as [(UInt32, String)])
    func writesOctal(bits: UInt32, text: String) {
        #expect(PermissionChange.octal(bits) == text)
    }

    @Test("Reads three or four octal digits, and nothing else", arguments: [
        ("755", 0o755),
        ("0755", 0o755),
        ("4755", 0o4755),
        ("7777", 0o7777),
        ("000", 0),
        (" 644 ", 0o644),
        ("", nil),
        ("75", nil),
        ("77777", nil),
        ("8", nil),
        ("789", nil),
        ("7a5", nil),
        ("+755", nil),
        ("-755", nil),
        ("٧٥٥", nil),
    ] as [(String, UInt32?)])
    func readsOctal(text: String, bits: UInt32?) {
        #expect(PermissionChange.bits(fromOctal: text) == bits)
    }
}
