// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security
import Testing
@testable import Core

@Suite("Signature of whoever connects to the askpass socket", .timeLimit(.minutes(1)), .onOwnThreads)
struct PeerSignatureTests {
    @Test("Requires the code hash of the helper in a file, and passes that helper")
    func requiresHashOfHelper() throws {
        let helper = try builtProduct("sftp-askpass")

        let requirement = try HelperRequirement.ofHelper(at: helper)

        #expect(requirement.isEnforced)
        #expect(try requirementText(requirement)?.hasPrefix("cdhash H\"") == true)
        #expect(try peerVerdict(of: helper, against: requirement) == .meets)
    }

    @Test("Fails a copy of the helper signed again, though it does the same")
    func failsCopySignedAgain() throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let requirement = try HelperRequirement.ofHelper(at: try builtProduct("sftp-askpass"))

        #expect(try peerVerdict(of: try helpers.copy(signedAs: "sftp-askpass"), against: requirement) == .fails)
    }

    @Test("Passes a copy of the helper that is the same byte for byte")
    func passesExactCopy() throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let requirement = try HelperRequirement.ofHelper(at: try builtProduct("sftp-askpass"))

        #expect(try peerVerdict(of: try helpers.exactCopy(), against: requirement) == .meets)
    }

    @Test("Reads the hash again from the file each time, so a helper replaced on disk has a requirement of its own")
    func readsHashEachTime() throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let first = try helpers.copy(signedAs: "trial-a")
        let second = try helpers.copy(signedAs: "trial-b")
        let helper = try helpers.place().appendingPathComponent("sftp-askpass")
        try FileManager.default.copyItem(at: first, to: helper)
        let before = try HelperRequirement.ofHelper(at: helper)
        try FileManager.default.removeItem(at: helper)
        try FileManager.default.copyItem(at: second, to: helper)

        let after = try HelperRequirement.ofHelper(at: helper)

        #expect(try requirementText(after) != requirementText(before))
        #expect(try peerVerdict(of: helper, against: after) == .meets)
        #expect(try peerVerdict(of: first, against: after) == .fails)
        #expect(try peerVerdict(of: first, against: before) == .meets)
    }

    enum Unreadable: CaseIterable {
        case missing, folder, script, unsigned, tampered
    }

    @Test("Throws for a file it cannot read a code hash from, and never requires nothing", arguments: Unreadable.allCases)
    func throwsForUnreadable(_ kind: Unreadable) throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let place = try helpers.place()
        let file: URL
        switch kind {
        case .missing:
            file = place.appendingPathComponent("absent")
        case .folder:
            file = place
        case .script:
            file = place.appendingPathComponent("sftp-askpass")
            try Data("#!/bin/sh\necho hi\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        case .unsigned:
            file = try helpers.unsignedCopy()
        case .tampered:
            file = try helpers.exactCopy()
            var bytes = try Data(contentsOf: file)
            try #require(bytes.count > 0x10000)
            bytes[0x8000] ^= 0xFF
            try bytes.write(to: file)
        }

        #expect(throws: HelperRequirementError.unreadable) {
            try HelperRequirement.ofHelper(at: file)
        }
    }

    @Test("Takes a code hash only of 20 bytes", arguments: [0, 19, 20, 21, 32])
    func takesOnlyTwentyBytes(count: Int) throws {
        let digits: [UInt8] = [
            0x00, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0xFF, 0x10, 0x32, 0x54, 0x76, 0x98, 0xBA, 0xDC, 0xFE, 0x0F, 0xF0,
        ]
        let hash = (0..<count).map { digits[$0 % digits.count] }

        let requirement = HelperRequirement.requiring(codeHash: hash)

        if count == 20 {
            #expect(requirement?.isEnforced == true)
            #expect(try requirementText(requirement) == #"cdhash H"000123456789abcdefff1032547698badcfe0ff0""#)
        } else {
            #expect(requirement == nil)
        }
    }

    @Test("Tells a program that is gone from one that does not meet the requirement")
    func tellsGoneProgram() throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let helper = try builtProduct("sftp-askpass")
        let requirement = try HelperRequirement.ofHelper(at: helper)

        #expect(try peerVerdict(of: try helpers.copy(signedAs: "trial-b"), against: requirement, once: true) == .gone)
        #expect(try peerVerdict(of: helper, against: requirement, once: true) == .gone)
    }

    @Test("Passes any program when nothing is required")
    func passesAnyWithoutRequirement() throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }

        #expect(try peerVerdict(of: try helpers.copy(signedAs: "trial-b"), against: .none) == .meets)
    }

    @Test("Finds nobody at a descriptor that is not a socket with a program at the other end, unless nothing is required")
    func passesNoOtherDescriptor() throws {
        let requirement = try HelperRequirement.ofHelper(at: try builtProduct("sftp-askpass"))
        let pipe = try PipeIO.makePipe()
        defer {
            close(pipe.readEnd)
            close(pipe.writeEnd)
        }

        #expect(PeerSignature.check(pipe.readEnd, against: requirement) == .gone)
        #expect(PeerSignature.check(-1, against: requirement) == .gone)
        #expect(PeerSignature.check(-1, against: .none) == .meets)
    }
}
