// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Seal of the app a helper is in", .timeLimit(.minutes(1)), .onOwnThreads)
struct BundleSealTests {
    private static func realFolder() throws -> URL {
        let resolved = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent("seal-\(UUID().uuidString.prefix(8))")
    }

    private static func seal(of trial: TrialBundle) -> BundleSeal {
        trial.seal
    }

    @Test("Holds for a bundle as it was signed")
    func holdsAsSigned() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }

        #expect(Self.seal(of: trial).holds())
    }

    @Test("Does not hold once the helper is replaced by a copy signed again")
    func breaksWithHelperSignedAgain() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }

        try trial.replaceHelper(with: try helpers.copy(signedAs: "sftp-askpass"))

        #expect(!Self.seal(of: trial).holds())
    }

    @Test("Does not hold once a byte of the helper changes")
    func breaksWithHelperByte() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }
        var bytes = try Data(contentsOf: trial.helper)
        try #require(bytes.count > 0x10000)
        bytes[0x8000] ^= 0xFF

        try bytes.write(to: trial.helper)

        #expect(!Self.seal(of: trial).holds())
    }

    enum ResourceChange: CaseIterable {
        case changed, added, removed
    }

    @Test("Does not hold once a resource changes, is added or is removed", arguments: ResourceChange.allCases)
    func breaksWithResource(_ change: ResourceChange) throws {
        let trial = try TrialBundle()
        defer { trial.remove() }

        switch change {
        case .changed:
            try Data("other\n".utf8).write(to: trial.resource)
        case .added:
            try Data("more\n".utf8).write(to: trial.resource.deletingLastPathComponent().appendingPathComponent("more.txt"))
        case .removed:
            try FileManager.default.removeItem(at: trial.resource)
        }

        #expect(!Self.seal(of: trial).holds())
    }

    @Test("Does not hold once the bundle is signed again as a whole, with another main program")
    func breaksWithBundleSignedAgain() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }

        try trial.signAgain(withMainProgram: try builtProduct("sftp-askpass"))

        #expect(try TrialBundle.codeHash(of: trial.app) != trial.codeHash)
        #expect(BundleSeal(bundle: trial.app, codeHash: try TrialBundle.codeHash(of: trial.app), helperName: "sftp-askpass").holds())
        #expect(!Self.seal(of: trial).holds())
    }

    @Test("Does not hold for a code hash other than that of the bundle")
    func breaksWithOtherHash() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }
        var other = trial.codeHash
        other[0] ^= 0xFF

        #expect(!BundleSeal(bundle: trial.app, codeHash: other, helperName: "sftp-askpass").holds())
        #expect(!BundleSeal(bundle: trial.app, codeHash: Array(trial.codeHash.prefix(19)), helperName: "sftp-askpass").holds())
        #expect(!BundleSeal(bundle: trial.app, codeHash: [], helperName: "sftp-askpass").holds())
    }

    enum NotSealed: CaseIterable {
        case missing, empty, unsigned
    }

    @Test("Does not hold for a folder that is not there or is not a signed bundle", arguments: NotSealed.allCases)
    func breaksWithoutSignedBundle(_ kind: NotSealed) throws {
        let trial = try TrialBundle()
        defer { trial.remove() }
        let folder = trial.app.deletingLastPathComponent()
        let bundle: URL
        switch kind {
        case .missing:
            bundle = folder.appendingPathComponent("Absent.app")
        case .empty:
            bundle = folder.appendingPathComponent("Empty.app")
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        case .unsigned:
            bundle = trial.app
            for path in ["Contents/_CodeSignature", "Contents/MacOS/trial"] {
                try FileManager.default.removeItem(at: trial.app.appendingPathComponent(path))
            }
            try FileManager.default.copyItem(at: try builtProduct("sftp-probe"), to: trial.mainProgram)
            let signing = try Launched(
                URL(fileURLWithPath: "/usr/bin/codesign"), ["--remove-signature", trial.mainProgram.path], environment: ["PATH": "/usr/bin:/bin"]
            ).finish()
            try #require(signing.status == 0)
        }

        #expect(!BundleSeal(bundle: bundle, codeHash: trial.codeHash, helperName: "sftp-askpass").holds())
    }

    @Test("Looks at the disk again each time")
    func looksAgainEachTime() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let original = try helpers.place().appendingPathComponent("sftp-askpass")
        try FileManager.default.copyItem(at: trial.helper, to: original)
        let seal = Self.seal(of: trial)

        let first = seal.holds()
        try trial.replaceHelper(with: try helpers.copy(signedAs: "sftp-askpass"))
        let replaced = seal.holds()
        try trial.replaceHelper(with: original)
        let restored = seal.holds()

        #expect(first)
        #expect(!replaced)
        #expect(restored)
    }

    @Test("Requires of the helper the code hash its app sealed, which that helper meets and a copy signed again does not")
    func requiresSealedHash() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }

        let requirement = try #require(trial.seal.helperRequirement())

        #expect(try requirementText(requirement) == requirementText(HelperRequirement.ofHelper(at: trial.helper)))
        #expect(try peerVerdict(of: trial.helper, against: requirement) == .meets)
        #expect(try peerVerdict(of: try helpers.copy(signedAs: "sftp-askpass"), against: requirement) == .fails)
    }

    @Test("Keeps requiring the helper its app sealed once another file is put in its place")
    func keepsSealedHashAfterReplacement() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let sealed = try helpers.place().appendingPathComponent("sftp-askpass")
        try FileManager.default.copyItem(at: trial.helper, to: sealed)

        try trial.replaceHelper(with: try helpers.copy(signedAs: "sftp-askpass"))
        let requirement = try #require(trial.seal.helperRequirement())

        #expect(try requirementText(requirement) == requirementText(HelperRequirement.ofHelper(at: sealed)))
        #expect(try requirementText(requirement) != requirementText(HelperRequirement.ofHelper(at: trial.helper)))
        #expect(try peerVerdict(of: trial.helper, against: requirement) == .fails)
    }

    @Test("Requires nothing it can trust once the sealed resources of the app are changed to name another helper")
    func refusesAlteredResources() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }

        try trial.alterSealedHash(of: "sftp-askpass", to: try TrialBundle.codeHash(of: trial.other))

        #expect(trial.seal.helperRequirement() == nil)
    }

    @Test("Requires nothing it can trust once the app is signed again as a whole, with another code hash")
    func refusesAppSignedAgain() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }

        try trial.signAgain(withMainProgram: try builtProduct("sftp-askpass"))

        #expect(trial.seal.helperRequirement() == nil)
        #expect(
            BundleSeal(bundle: trial.app, codeHash: try TrialBundle.codeHash(of: trial.app), helperName: "sftp-askpass").helperRequirement() != nil
        )
    }

    @Test("Requires nothing it can trust of a helper the app did not seal, or of no signed app")
    func refusesUnsealedHelper() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }

        #expect(BundleSeal(bundle: trial.app, codeHash: trial.codeHash, helperName: "absent").helperRequirement() == nil)
        #expect(BundleSeal(bundle: trial.app, codeHash: trial.codeHash, helperName: "trial").helperRequirement() == nil)
        #expect(BundleSeal(bundle: trial.resource, codeHash: trial.codeHash, helperName: "sftp-askpass").helperRequirement() == nil)
        #expect(
            BundleSeal(bundle: trial.app.deletingLastPathComponent().appendingPathComponent("Absent.app"), codeHash: trial.codeHash, helperName: "sftp-askpass")
                .helperRequirement() == nil
        )
    }

    @Test("Finds no seal for a process that does not run from an app, as these tests")
    func findsNoSealOutsideApp() throws {
        let trial = try TrialBundle()
        defer { trial.remove() }

        #expect(BundleSeal.ofThisProcess(holding: try builtProduct("sftp-askpass")) == nil)
        #expect(BundleSeal.ofThisProcess(holding: trial.helper) == nil)
    }

    enum HelperPlace: CaseIterable {
        case program, linkToProgram, linkInMacOS, throughLinkedBundle, bothThroughLink, dotted
        case deeper, resources, macOSFolder, otherBundle, outside
    }

    @Test("Seals only a helper right in the Contents/MacOS of the bundle, named by a path with no links", arguments: HelperPlace.allCases)
    func sealsOnlyProgramOfBundle(_ place: HelperPlace) throws {
        let folder = try Self.realFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = folder.appendingPathComponent("Trial.app")
        let linked = folder.appendingPathComponent("Linked.app")
        let other = folder.appendingPathComponent("Other.app")
        for path in ["Trial.app/Contents/MacOS/sub", "Trial.app/Contents/Resources", "Other.app/Contents/MacOS"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        for path in ["Trial.app/Contents/MacOS/x", "Trial.app/Contents/MacOS/sub/x", "Trial.app/Contents/Resources/x", "Other.app/Contents/MacOS/x", "x"] {
            try Data().write(to: folder.appendingPathComponent(path))
        }
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link"), withDestinationURL: bundle.appendingPathComponent("Contents/MacOS/x")
        )
        try FileManager.default.createSymbolicLink(
            at: bundle.appendingPathComponent("Contents/MacOS/linked"), withDestinationURL: bundle.appendingPathComponent("Contents/MacOS/x")
        )
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: bundle)
        let hash = [UInt8](repeating: 7, count: 20)
        var sealedBundle = bundle
        let helper: URL
        switch place {
        case .program:
            helper = bundle.appendingPathComponent("Contents/MacOS/x")
        case .linkToProgram:
            helper = folder.appendingPathComponent("link")
        case .linkInMacOS:
            helper = bundle.appendingPathComponent("Contents/MacOS/linked")
        case .throughLinkedBundle:
            helper = linked.appendingPathComponent("Contents/MacOS/x")
        case .bothThroughLink:
            sealedBundle = linked
            helper = linked.appendingPathComponent("Contents/MacOS/x")
        case .dotted:
            helper = URL(fileURLWithPath: bundle.path + "/Contents/MacOS/../MacOS/x")
        case .deeper:
            helper = bundle.appendingPathComponent("Contents/MacOS/sub/x")
        case .resources:
            helper = bundle.appendingPathComponent("Contents/Resources/x")
        case .macOSFolder:
            helper = bundle.appendingPathComponent("Contents/MacOS")
        case .otherBundle:
            helper = other.appendingPathComponent("Contents/MacOS/x")
        case .outside:
            helper = folder.appendingPathComponent("x")
        }

        let seal = BundleSeal.sealing(helper, inBundle: sealedBundle, codeHash: hash)

        if place == .program {
            #expect(seal?.bundle.path == bundle.path)
            #expect(seal?.codeHash == hash)
            #expect(seal?.helperName == "x")
        } else {
            #expect(seal == nil)
        }
    }

    @Test("Seals nothing in a folder that is not an app")
    func sealsNothingOutsideApp() throws {
        let folder = try Self.realFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = folder.appendingPathComponent("Trial")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try Data().write(to: bundle.appendingPathComponent("Contents/MacOS/x"))

        #expect(BundleSeal.sealing(bundle.appendingPathComponent("Contents/MacOS/x"), inBundle: bundle, codeHash: [UInt8](repeating: 7, count: 20)) == nil)
    }
}

