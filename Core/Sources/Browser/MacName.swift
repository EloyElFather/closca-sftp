// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// The rule a name of the server must pass to become a name of this Mac.
public enum MacName {
    /// Why a name of the server cannot be a name here: `.notAllowedOnMac` or `.suspiciousName`; `nil` if it can.
    ///
    /// This Mac takes a name that is UTF-8 and has at most 255 units of UTF-16; the app does not make a name it marks as suspicious.
    public static func refusal(of name: FileName) -> SkipReason? {
        guard let text = String(bytes: name.bytes, encoding: .utf8), text.utf16.count <= NewName.localUTF16Limit else {
            return .notAllowedOnMac
        }
        if DisplayName.text(for: name.bytes).isSuspicious {
            return .suspiciousName
        }
        return nil
    }
}
