// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security

/// Why the requirement of a helper could not be made from its file.
enum HelperRequirementError: Error, Equatable {
    /// The file has no code signature whose hash can be read, or it does not verify.
    case unreadable
}

/// What the program at the other end of the askpass socket has to be.
///
/// Unchecked: a `SecRequirement` does not change once it is made, so any thread may read it.
enum HelperRequirement: @unchecked Sendable {
    /// Nothing: only a test asks for it, to talk through the socket with a program that is not the helper.
    case none

    /// A requirement of the code: for the app, the code directory hash of its helper.
    case code(SecRequirement)

    /// Tells whether anything is required at all.
    var isEnforced: Bool {
        if case .code = self {
            return true
        }
        return false
    }

    /// Returns the requirement of being, byte for byte, the program in this file: its code directory hash.
    ///
    /// The hash is read from the file each time, and only from a signature that verifies. It never requires nothing.
    ///
    /// - Throws: `HelperRequirementError.unreadable` when the file is not there, is not signed or does not verify.
    static func ofHelper(at url: URL) throws(HelperRequirementError) -> HelperRequirement {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess
        else {
            throw .unreadable
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
              let hash = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              let requirement = requiring(codeHash: Array(hash))
        else {
            throw .unreadable
        }
        return requirement
    }

    /// Returns the requirement of a code directory hash, or `nil` unless it is exactly 20 bytes.
    ///
    /// The digits of the requirement are written here from the bytes: no text from elsewhere goes into it.
    static func requiring(codeHash: [UInt8]) -> HelperRequirement? {
        guard codeHash.count == 20 else {
            return nil
        }
        let digits = Array("0123456789abcdef".unicodeScalars)
        var hex = ""
        for byte in codeHash {
            hex.unicodeScalars.append(digits[Int(byte >> 4)])
            hex.unicodeScalars.append(digits[Int(byte & 0x0F)])
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("cdhash H\"\(hex)\"" as CFString, [], &requirement) == errSecSuccess, let requirement else {
            return nil
        }
        return .code(requirement)
    }
}

/// Checks the signature of the program at the other end of a socket.
enum PeerSignature {
    /// What the check found at the other end.
    enum Verdict: Equatable {
        /// A program that meets the requirement, or nothing was required.
        case meets

        /// A program that is there and does not meet the requirement.
        case fails

        /// Nobody: the program that connected is gone, so there is nobody to answer.
        case gone
    }

    /// Tells whether the program at the other end of the socket meets the requirement, found by its audit token.
    ///
    /// The audit token says which program is there now, and the code is checked on disk too: a program whose file
    /// was replaced while it ran (the app updated while it connected) does not meet it. Without an audit token the
    /// program that connected is gone. Nothing required passes anything.
    static func check(_ descriptor: Int32, against requirement: HelperRequirement) -> Verdict {
        guard case .code(let required) = requirement else {
            return .meets
        }
        guard let token = AskpassChannel.auditToken(of: descriptor) else {
            return .gone
        }
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            return .fails
        }
        return SecCodeCheckValidity(code, [], required) == errSecSuccess ? .meets : .fails
    }
}
