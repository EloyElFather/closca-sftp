// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security
import Testing
@testable import Core

/// An app made here, `Trial.app`, with a main program, the askpass helper, another program and a resource, signed
/// locally as a release is: the programs inside first, and then the app, whose signature seals them.
///
/// The signature is local (`codesign -s -`): it uses no identity and touches no keychain.
struct TrialBundle {
    /// The folder of the app.
    let app: URL

    /// The code hash the app had once signed.
    let codeHash: [UInt8]

    private let folder: URL

    /// The helper inside the app.
    var helper: URL {
        app.appendingPathComponent("Contents/MacOS/sftp-askpass")
    }

    /// Another program inside the app, signed as `trial-b`.
    var other: URL {
        app.appendingPathComponent("Contents/MacOS/other")
    }

    /// The seal of the app for its helper, with the code hash it had once signed.
    var seal: BundleSeal {
        BundleSeal(bundle: app, codeHash: codeHash, helperName: "sftp-askpass")
    }

    /// The main program of the app.
    var mainProgram: URL {
        app.appendingPathComponent("Contents/MacOS/trial")
    }

    /// A resource of the app.
    var resource: URL {
        app.appendingPathComponent("Contents/Resources/note.txt")
    }

    /// Makes the app in a folder of its own and signs it.
    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("bundle-\(UUID().uuidString.prefix(8))")
        app = folder.appendingPathComponent("Trial.app")
        for place in ["Contents/MacOS", "Contents/Resources"] {
            try FileManager.default.createDirectory(at: app.appendingPathComponent(place), withIntermediateDirectories: true)
        }
        let information: [String: String] = [
            "CFBundleExecutable": "trial",
            "CFBundleIdentifier": "test.trial",
            "CFBundlePackageType": "APPL",
        ]
        try PropertyListSerialization.data(fromPropertyList: information, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("note\n".utf8).write(to: app.appendingPathComponent("Contents/Resources/note.txt"))
        try FileManager.default.copyItem(at: try builtProduct("sftp-probe"), to: app.appendingPathComponent("Contents/MacOS/trial"))
        try FileManager.default.copyItem(at: try builtProduct("sftp-askpass"), to: app.appendingPathComponent("Contents/MacOS/sftp-askpass"))
        try FileManager.default.copyItem(at: try builtProduct("sftp-askpass"), to: app.appendingPathComponent("Contents/MacOS/other"))
        try Self.sign(app.appendingPathComponent("Contents/MacOS/sftp-askpass"), as: "sftp-askpass")
        try Self.sign(app.appendingPathComponent("Contents/MacOS/other"), as: "trial-b")
        try Self.sign(app, as: "test.trial")
        codeHash = try Self.codeHash(of: app)
    }

    /// Puts this program in the place of the main one and signs the whole app again.
    func signAgain(withMainProgram program: URL) throws {
        try FileManager.default.removeItem(at: mainProgram)
        try FileManager.default.copyItem(at: program, to: mainProgram)
        try Self.sign(app, as: "test.trial")
    }

    /// Puts this file in the place of the helper, as a program of the account that can write in the app would.
    func replaceHelper(with file: URL) throws {
        try FileManager.default.removeItem(at: helper)
        try FileManager.default.copyItem(at: file, to: helper)
    }

    /// Writes in the sealed resources of the app another code hash for a program inside it, and signs nothing again.
    func alterSealedHash(of name: String, to hash: [UInt8]) throws {
        let resources = app.appendingPathComponent("Contents/_CodeSignature/CodeResources")
        var plist = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: resources), format: nil) as? [String: Any]
        )
        var files = try #require(plist["files2"] as? [String: Any])
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        files["MacOS/\(name)"] = ["cdhash": Data(hash), "requirement": "cdhash H\"\(hex)\""]
        plist["files2"] = files
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: resources)
    }

    /// Removes the app.
    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Returns the code hash of what is signed at this path.
    static func codeHash(of url: URL) throws -> [UInt8] {
        var code: SecStaticCode?
        try #require(SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess)
        var information: CFDictionary?
        try #require(SecCodeCopySigningInformation(try #require(code), [], &information) == errSecSuccess)
        return Array(try #require((information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data))
    }

    private static func sign(_ url: URL, as identifier: String) throws {
        let arguments = ["--force", "--sign", "-", "--options", "runtime", "--timestamp=none", "--identifier", identifier, url.path]
        let signing = try Launched(URL(fileURLWithPath: "/usr/bin/codesign"), arguments, environment: ["PATH": "/usr/bin:/bin"]).finish()
        try #require(signing.status == 0, "codesign failed: \(String(decoding: signing.errors, as: UTF8.self))")
    }
}
