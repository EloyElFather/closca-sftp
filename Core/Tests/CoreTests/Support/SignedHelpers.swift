// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security
import Testing
@testable import Core

/// Copies of the askpass helper of this build: as built, signed again here with an identifier of their own, or unsigned.
///
/// The signature is local (`codesign -s -`): it uses no identity and touches no keychain.
struct SignedHelpers {
    private let folder: URL

    /// Makes the folder the copies go to.
    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("signed-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    /// Returns a copy of the helper signed with this identifier, in a folder of its own.
    func copy(signedAs identifier: String) throws -> URL {
        let helper = try exactCopy()
        try codesign(["--force", "--sign", "-", "--identifier", identifier, helper.path])
        return helper
    }

    /// Returns a copy of the helper as it was built, byte for byte, in a folder of its own.
    func exactCopy() throws -> URL {
        let helper = try place().appendingPathComponent("sftp-askpass")
        try FileManager.default.copyItem(at: try builtProduct("sftp-askpass"), to: helper)
        return helper
    }

    /// Returns a copy of the helper with no signature at all, in a folder of its own.
    func unsignedCopy() throws -> URL {
        let helper = try exactCopy()
        try codesign(["--remove-signature", helper.path])
        return helper
    }

    /// Makes an empty folder of its own, among the copies, and returns it.
    func place() throws -> URL {
        let place = folder.appendingPathComponent(String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
        return place
    }

    /// Removes the copies.
    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Returns the requirement written in this text.
    static func requirement(_ text: String) throws -> HelperRequirement {
        var requirement: SecRequirement?
        try #require(SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess)
        return .code(try #require(requirement))
    }

    private func codesign(_ arguments: [String]) throws {
        let signing = try Launched(URL(fileURLWithPath: "/usr/bin/codesign"), arguments, environment: ["PATH": "/usr/bin:/bin"]).finish()
        try #require(signing.status == 0, "codesign failed: \(String(decoding: signing.errors, as: UTF8.self))")
    }
}
