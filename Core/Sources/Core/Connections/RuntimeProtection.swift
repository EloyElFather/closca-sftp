// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security

/// Tells whether this process runs protected from other programs of the same account.
enum RuntimeProtection {
    /// The bit of the code signing status that says Hardened Runtime is on.
    static let hardenedRuntime: UInt32 = 0x0001_0000

    /// The bit of the code signing status that says a debugger may attach to the process.
    static let getTaskAllow: UInt32 = 0x0000_0004

    /// Tells whether saved secrets may be sent without asking under this status: Hardened Runtime on and no debugging permission.
    static func allowsUnaskedSecrets(status: UInt32?) -> Bool {
        guard let status else {
            return false
        }
        return status & hardenedRuntime != 0 && status & getTaskAllow == 0
    }

    /// Returns the code signing status the system has for this process, or `nil` if it cannot be read.
    ///
    /// It is the status the kernel keeps for the running process, not what its file says: only running code has one.
    static func statusOfThisProcess() -> UInt32? {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else {
            return nil
        }
        var information: CFDictionary?
        // Running code is static code too, and the function takes either: only running code gives its status.
        let running = unsafeBitCast(me, to: SecStaticCode.self)
        guard SecCodeCopySigningInformation(running, SecCSFlags(rawValue: kSecCSDynamicInformation), &information) == errSecSuccess,
              let status = (information as? [String: Any])?[kSecCodeInfoStatus as String] as? UInt32
        else {
            return nil
        }
        return status
    }

    /// Whether this process may send saved secrets without asking: worked out once.
    static let ofThisProcess: Bool = allowsUnaskedSecrets(status: statusOfThisProcess())
}
