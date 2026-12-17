// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The keys the files of known hosts hold for one server, as `ssh-keygen -F` tells them.
///
/// `ssh-keygen` resolves hashed names, wildcards and negations with the same code as `ssh`. Only fingerprints are kept:
/// those of the lines without a mark, which are the keys `ssh` takes for the server, and those marked `@revoked`. A line
/// of a certificate authority says nothing about a key that is not a certificate. Another program may write the files,
/// so what `ssh-keygen` tells about them is read as hostile: anything out of its shape decides nothing.
struct KnownHostKeys: Equatable, Sendable {
    /// The `ssh-keygen` that comes with macOS.
    static let programURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")

    /// The most that is read of what `ssh-keygen` writes about one file, in bytes.
    static let maxOutputLength = 64 * 1024

    /// The file that holds nothing: it is not looked at.
    static let nullDevice = "/dev/null"

    /// What the type of a certificate has, as in `ssh-ed25519-cert-v01@openssh.com`.
    static let certificateMark = "-cert-"

    /// The fingerprints of the lines without a mark.
    let plain: Set<String>

    /// The fingerprints of the lines marked `@revoked`.
    let revoked: Set<String>

    private enum Mark {
        case plain, authority, revoked
    }

    private static let newline = UInt8(ascii: "\n")
    private static let space = UInt8(ascii: " ")
    private static let longestLineNumber = 20

    /// Creates the keys of a server from their fingerprints.
    init(plain: Set<String> = [], revoked: Set<String> = []) {
        self.plain = plain
        self.revoked = revoked
    }

    /// Reads what `ssh-keygen -l -E sha256 -F` wrote about the server with this name, or returns `nil` if any of it
    /// is not in the shape `ssh-keygen` gives it.
    ///
    /// Each key comes in two lines: `# Host <name> found: line <N> ` followed by nothing, `CA` or `REVOKED`, and
    /// `<name> <TYPE> SHA256:<43 characters>`, maybe followed by a space and a comment, which may hold anything.
    init?(reading output: [UInt8], for name: String) {
        guard output.count <= Self.maxOutputLength, !output.contains(0) else {
            return nil
        }
        guard !output.isEmpty else {
            self.init()
            return
        }
        guard output.last == Self.newline else {
            return nil
        }
        let lines = output.dropLast().split(separator: Self.newline, omittingEmptySubsequences: false)
        guard lines.count.isMultiple(of: 2) else {
            return nil
        }
        let name = Array(name.utf8)
        var plain: Set<String> = []
        var revoked: Set<String> = []
        for first in stride(from: 0, to: lines.count, by: 2) {
            guard let mark = Self.mark(in: lines[first], for: name),
                  let fingerprint = Self.fingerprint(in: lines[first + 1], for: name)
            else {
                return nil
            }
            switch mark {
            case .plain:
                plain.insert(fingerprint)
            case .revoked:
                revoked.insert(fingerprint)
            case .authority:
                break
            }
        }
        self.init(plain: plain, revoked: revoked)
    }

    /// Tells whether `ssh` refused the key presented because the files hold other keys for the server, and none is it.
    ///
    /// It is the rule of `ssh`, measured: any key without a mark counts, whatever its type. A certificate is judged by
    /// its authority and a revoked key is refused for that, so neither is a changed key; and with half the data, nothing
    /// changed.
    static func isChanged(_ presented: PresentedHostKey?, known: KnownHostKeys?) -> Bool {
        guard let presented, let known,
              !presented.type.contains(certificateMark),
              !known.revoked.contains(presented.fingerprint)
        else {
            return false
        }
        return !known.plain.isEmpty && !known.plain.contains(presented.fingerprint)
    }

    /// Returns the keys the files hold for the server with this name, or `nil` if they could not all be known in time.
    ///
    /// The name is looked up in lowercase, as `ssh` looks a host up. A file that does not exist, and the null device,
    /// hold no keys; anything else that is not a file decides nothing; and nothing is run before every file has been
    /// looked at. It only reads. Past the deadline `ssh-keygen` is ended, with what it launched, and nothing is decided.
    ///
    /// - Parameters:
    ///   - name: The name the keys of the server are saved under: the host on port 22, and `[host]:port` on any other.
    ///   - files: The files of known hosts.
    ///   - home: The home of the account, which `~/` stands for in the files of the person.
    ///   - program: The `ssh-keygen` to run.
    ///   - environment: The whole environment of `ssh-keygen`.
    ///   - deadline: When to give up.
    static func lookUp(
        _ name: String,
        in files: KnownHostsFiles,
        home: String?,
        program: URL = programURL,
        environment: [String: String],
        until deadline: Date
    ) -> KnownHostKeys? {
        guard let paths = paths(of: files, home: home) else {
            return nil
        }
        var existing: [String] = []
        for path in paths where path != nullDevice {
            // Following links: a file of known hosts that is a link to another is usual.
            var status = stat()
            guard stat(path, &status) == 0 else {
                guard errno == ENOENT else {
                    return nil
                }
                continue
            }
            // A named pipe would keep ssh-keygen waiting, and a folder would look like a file with no keys.
            guard status.st_mode & S_IFMT == S_IFREG else {
                return nil
            }
            existing.append(path)
        }
        let name = lowercased(name)
        var plain: Set<String> = []
        var revoked: Set<String> = []
        for path in existing {
            guard let keys = keys(of: name, in: path, program: program, environment: environment, until: deadline) else {
                return nil
            }
            plain.formUnion(keys.plain)
            revoked.formUnion(keys.revoked)
        }
        return KnownHostKeys(plain: plain, revoked: revoked)
    }

    // Runs ssh-keygen for one file and reads what it wrote, or returns nil if it did not end as it does with keys or none.
    private static func keys(of name: String, in path: String, program: URL, environment: [String: String], until deadline: Date) -> KnownHostKeys? {
        guard let run = try? ProgramRun(
            executableURL: program,
            arguments: ["-l", "-E", "sha256", "-F", name, "-f", path],
            environment: environment
        ) else {
            return nil
        }
        guard let output = try? run.readOutput(upTo: maxOutputLength + 1, until: deadline),
              output.count <= maxOutputLength,
              let exit = run.handle.waitForExit(until: deadline)
        else {
            // Ended with all it launched, whatever it was doing: no process is left behind.
            run.handle.terminateAndWait()
            return nil
        }
        switch exit {
        case .exited(0) where !output.isEmpty:
            return KnownHostKeys(reading: output, for: name)
        case .exited(1) where output.isEmpty:
            // What ssh-keygen says when the file holds no key for the name.
            return KnownHostKeys()
        default:
            return nil
        }
    }

    // The paths of the files, with `~` in those of the person as the home given, or nil if any is not a whole path.
    private static func paths(of files: KnownHostsFiles, home: String?) -> [String]? {
        let user = files.user.map { path -> String? in
            if path == "~" {
                return home
            }
            if path.hasPrefix("~/") {
                return home.map { $0 + path.dropFirst() }
            }
            return path
        }
        var paths: [String] = []
        for path in user + files.global.map(Optional.some) {
            guard let path, path.hasPrefix("/") else {
                return nil
            }
            paths.append(path)
        }
        return paths
    }

    // Puts the letters A to Z in lowercase and leaves every other byte as it is, as ssh does with a host.
    private static func lowercased(_ name: String) -> String {
        String(decoding: name.utf8.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
    }

    // The mark of a line that says a key of this name was found: `# Host <name> found: line <N> <mark>`.
    private static func mark(in line: ArraySlice<UInt8>, for name: [UInt8]) -> Mark? {
        let start = Array("# Host ".utf8) + name + Array(" found: line ".utf8)
        guard line.starts(with: start) else {
            return nil
        }
        let rest = line.dropFirst(start.count)
        let number = rest.prefix { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        let afterNumber = rest.dropFirst(number.count)
        guard (1...longestLineNumber).contains(number.count), afterNumber.first == space else {
            return nil
        }
        switch Array(afterNumber.dropFirst()) {
        case []:
            return .plain
        case Array("CA".utf8):
            return .authority
        case Array("REVOKED".utf8):
            return .revoked
        default:
            return nil
        }
    }

    // The fingerprint of a line that tells a key of this name: `<name> <TYPE> SHA256:<43 characters>[ <comment>]`.
    private static func fingerprint(in line: ArraySlice<UInt8>, for name: [UInt8]) -> String? {
        guard line.starts(with: name + [space]) else {
            return nil
        }
        let rest = line.dropFirst(name.count + 1)
        let type = rest.prefix { $0 != space }
        // After the type comes a space, or nothing: then the fingerprint is empty, and has not its shape.
        let fingerprint = rest.dropFirst(type.count + 1).prefix(PresentedHostKey.fingerprintPrefix.count + PresentedHostKey.fingerprintDigits)
        let afterFingerprint = rest.dropFirst(type.count + 1 + fingerprint.count)
        // The same shape the key ssh presented has to have, so that the two compare.
        guard afterFingerprint.isEmpty || afterFingerprint.first == space,
              let key = try? PresentedHostKey(type: Array(type), fingerprint: Array(fingerprint))
        else {
            return nil
        }
        return key.fingerprint
    }
}
