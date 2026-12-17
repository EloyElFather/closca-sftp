// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The permission bits a person changed, to be applied to files whose other bits stay as they are.
public struct PermissionChange: Equatable, Sendable {
    /// How one bit stands among several files.
    public enum BitState: Equatable, Sendable {
        case on, off
        /// It is on in some and off in others, or a file did not say.
        case mixed
    }

    /// The twelve permission bits: read, write and execute for owner, group and others, and setuid, setgid and sticky.
    public static let allBits: UInt32 = 0o7777

    /// The bits the person changed.
    public let touched: UInt32

    /// What the changed bits become; no other bit is set here.
    public let values: UInt32

    /// Creates a change, keeping only permission bits, and of the values only the bits touched.
    public init(touched: UInt32, values: UInt32) {
        self.touched = touched & Self.allBits
        self.values = values & self.touched
    }

    /// Returns the permission bits a file gets from this change, or `nil` for a file whose mode is unknown unless every bit was touched.
    public func applied(to mode: UInt32?) -> UInt32? {
        guard let mode else {
            return touched == Self.allBits ? values : nil
        }
        return applied(toKnown: mode)
    }

    /// Returns the permission bits a file whose mode is known gets from this change.
    public func applied(toKnown mode: UInt32) -> UInt32 {
        (mode & Self.allBits & ~touched) | values
    }

    /// Tells whether a bit is on in every mode, off in every one, or neither; a mode that is unknown makes it mixed.
    public static func state(ofBit bit: UInt32, in modes: [UInt32?]) -> BitState {
        var isOn = false
        var isOff = false
        for mode in modes {
            guard let mode else {
                return .mixed
            }
            if mode & bit != 0 {
                isOn = true
            } else {
                isOff = true
            }
        }
        switch (isOn, isOff) {
        case (true, true):
            return .mixed
        case (true, false):
            return .on
        default:
            return .off
        }
    }

    /// Writes the permission bits in octal, with three digits, or four when setuid, setgid or sticky is set.
    public static func octal(_ bits: UInt32) -> String {
        let permissions = bits & allBits
        let digits = String(permissions, radix: 8)
        let width = permissions > 0o777 ? 4 : 3
        return String(repeating: "0", count: width - digits.count) + digits
    }

    /// Reads three or four octal digits, with spaces at either end, or returns `nil` for anything else.
    public static func bits(fromOctal text: String) -> UInt32? {
        let digits = text.trimmingCharacters(in: .whitespaces).unicodeScalars
        guard (3...4).contains(digits.count) else {
            return nil
        }
        var value: UInt32 = 0
        for scalar in digits {
            guard ("0"..."7").contains(scalar) else {
                return nil
            }
            value = value * 8 + (scalar.value - 0x30)
        }
        return value
    }
}
