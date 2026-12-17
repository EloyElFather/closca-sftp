// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security

/// Asks the kernel about the code signature of a process; `CS_OPS_CDHASH` gives its code hash.
@_silgen_name("csops")
private func csops(_ process: pid_t, _ operation: UInt32, _ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int32

/// Tells whether the app bundle a helper is in is still the one its signature sealed, and which helper it sealed.
///
/// The signature of an app seals every file of its bundle, nested code included: the helper is sealed by its code
/// hash. A bundle on disk whose code hash is that of the running app holds, in its sealed resources, the code hash of
/// the helper this app was signed with.
struct BundleSeal: Sendable {
    /// The folder of the app.
    let bundle: URL

    /// The code hash the bundle has to have: that of the process that runs from it, as the kernel has it.
    let codeHash: [UInt8]

    /// The name of the helper in the `Contents/MacOS` of the bundle.
    let helperName: String

    /// Returns the seal of the bundle this process runs from, if the helper is a file of its `Contents/MacOS`; `nil` otherwise.
    ///
    /// The code hash is the one the kernel keeps for this process, which no file on disk changes.
    static func ofThisProcess(holding helper: URL) -> BundleSeal? {
        guard let hash = codeHashOfThisProcess() else {
            return nil
        }
        var me: SecCode?
        var code: SecStaticCode?
        var path: CFURL?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &code) == errSecSuccess, let code,
              SecCodeCopyPath(code, [], &path) == errSecSuccess, let path
        else {
            return nil
        }
        return sealing(helper, inBundle: path as URL, codeHash: hash)
    }

    /// Returns the seal of this bundle if it is an app and the helper is named, with no link anywhere in its path,
    /// exactly as a file right in its `Contents/MacOS`.
    static func sealing(_ helper: URL, inBundle bundle: URL, codeHash: [UInt8]) -> BundleSeal? {
        guard bundle.isFileURL, helper.isFileURL, bundle.pathExtension == "app" else {
            return nil
        }
        // Compared as bytes: two texts that Swift takes for equal may name two files.
        let file = Array(helper.path.utf8)
        let prefix = Array((bundle.path + "/Contents/MacOS/").utf8)
        guard realPath(of: helper.path) == file, file.count > prefix.count, Array(file.prefix(prefix.count)) == prefix else {
            return nil
        }
        let name = file.dropFirst(prefix.count)
        guard !name.contains(UInt8(ascii: "/")) else {
            return nil
        }
        return BundleSeal(bundle: bundle, codeHash: codeHash, helperName: String(decoding: name, as: UTF8.self))
    }

    /// Tells whether the bundle on disk has this code hash and everything in it is as its signature sealed, nested code included.
    ///
    /// It reads the bundle again at each call: no earlier answer is kept.
    func holds() -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else {
            return false
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
              let hash = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              Array(hash) == codeHash
        else {
            return false
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
    }

    /// Returns the requirement of the code hash the signature of the app sealed for its helper, or `nil` if it cannot be trusted.
    ///
    /// Nothing is read from the helper: its code hash comes from the sealed resources of the bundle, which are taken
    /// only as the code directory of the running app seals them. A helper replaced on disk changes nothing here.
    func helperRequirement() -> HelperRequirement? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              // The code directory, read once and kept by this object: what it seals is checked against it when read.
              SecStaticCodeCheckValidity(code, Self.directoryOnly, nil) == errSecSuccess
        else {
            return nil
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSInternalInformation), &information) == errSecSuccess,
              let dictionary = information as? [String: Any],
              let hash = dictionary[kSecCodeInfoUnique as String] as? Data,
              Array(hash) == codeHash,
              let resources = dictionary[Self.resourceDirectoryKey] as? [String: Any],
              let files = resources["files2"] as? [String: Any],
              let entry = files["MacOS/" + helperName] as? [String: Any],
              let sealed = entry["cdhash"] as? Data
        else {
            return nil
        }
        return HelperRequirement.requiring(codeHash: Array(sealed))
    }

    /// What `helperRequirement()` checks before it reads: the code directory and its special slots, not the files.
    private static let directoryOnly = SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSDoNotValidateExecutable)

    /// The key of the sealed resources in the internal signing information (`kSecCodeInfoResourceDirectory`, not public).
    private static let resourceDirectoryKey = "ResourceDirectory"

    /// The operation of `csops` that gives the code hash of a process.
    private static let codeHashOperation: UInt32 = 5

    // Returns the code hash the kernel keeps for this process, or `nil` if it has none.
    private static func codeHashOfThisProcess() -> [UInt8]? {
        var hash = [UInt8](repeating: 0, count: 20)
        let result = hash.withUnsafeMutableBytes { csops(getpid(), codeHashOperation, $0.baseAddress, $0.count) }
        return result == 0 ? hash : nil
    }

    // Returns the path with every link in it followed, as bytes, or `nil` if there is nothing there.
    private static func realPath(of path: String) -> [UInt8]? {
        guard let resolved = realpath(path, nil) else {
            return nil
        }
        defer { free(resolved) }
        return Array(UnsafeBufferPointer(start: UnsafeRawPointer(resolved).assumingMemoryBound(to: UInt8.self), count: strlen(resolved)))
    }
}
