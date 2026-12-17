// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// A script to launch in the place of `ssh`: it asks through the askpass helper what a
/// test tells it to, and then becomes an SFTP server or fails, as `ssh` would.
///
/// Asked to read the configuration (`-G`), it hands the question to the real `ssh` with no
/// configuration of the person (`-F none`, or the file the test gives after it).
struct FakeSSH {
    /// The script.
    let url: URL

    private let folder: URL

    /// What the script does by default when asked to read the configuration: what the real `ssh` says with none.
    static let resolvesPlainly = #"exec /usr/bin/ssh -F none "$@""#

    /// Writes the script: a few functions for the body to use, and the body.
    ///
    /// `ask question [hint]` runs the helper and leaves what it wrote in `$answer`,
    /// `fail line` ends as `ssh` does when it fails, and `serve` becomes the SFTP server.
    /// `jump` runs the command of the jump it was given, as `ssh` does, with its output in a file; the script it
    /// becomes runs the same body with `$role` set to `jump` (and to `main` otherwise), and leaves what it was launched
    /// with in files of its own. `resolving` is what it does when asked to read the configuration (`-G`), with `$here` set.
    init(_ body: String, resolving: String = resolvesPlainly) throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-ssh-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        url = folder.appendingPathComponent("ssh")
        // The helper is run as a command of its own and not inside $(...), so that it is
        // a child of this script whatever the shell: only the children of ssh are answered.
        let script = """
            #!/bin/sh
            here=\(Self.quoted(folder.path))
            case " $* " in *" -G "*) printf '%s\\n' "$@" >> "$here/resolved"; \(resolving);; esac
            case " $* " in *" -W "*) role=jump; mark=jump.;; *) role=main; mark=;; esac
            printf '%s\\n' "$@" > "$here/${mark}arguments"
            printf '%s\\n' "$@" >> "$here/launches"
            env > "$here/${mark}environment"
            echo $$ > "$here/${mark}pid"
            proxy=; for word in "$@"; do case $word in ProxyCommand=*) proxy=${word#ProxyCommand=};; esac; done
            jump() { "$SHELL" -c "exec $proxy" < /dev/null > "$here/jump.out"; }
            ask() {
                if [ -n "$2" ]; then SSH_ASKPASS_PROMPT="$2" "$SSH_ASKPASS" "$1" > "$here/answer"
                else "$SSH_ASKPASS" "$1" > "$here/answer"; fi
                status=$?
                answer=$(cat "$here/answer")
                printf '%s:%s\\n' "$status" "$answer" >> "$here/answers"
            }
            fail() { printf '%s\\n' "$1" >&2; exit 255; }
            serve() { exec /usr/libexec/sftp-server; }
            \(body)

            """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// How the helper ended and what it wrote each time the script asked, as `status:answer`,
    /// or `nil` if the script never got to the end of a question.
    var answers: [String]? {
        lines(of: "answers")
    }

    /// The arguments the script was launched with, or `nil` if it was never launched.
    var arguments: [String]? {
        lines(of: "arguments")
    }

    /// The files of known hosts of the test, which nothing writes.
    var knownHosts: KnownHostsFiles {
        KnownHostsFiles(user: [folder.appendingPathComponent("known_hosts").path], global: ["/dev/null"])
    }

    /// Writes the user file of `knownHosts`, which the connector compares a key the script told with.
    func writeKnownHosts(_ lines: [String]) throws {
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: folder.appendingPathComponent("known_hosts"))
    }

    /// Writes a program to run in the place of `ssh-keygen`: it notes in `keygen` the name it is asked about and in
    /// `keygen.environment` its environment, waits as many seconds as given, and runs the real one.
    func keygen(waiting seconds: Int = 0) throws -> URL {
        let url = folder.appendingPathComponent("ssh-keygen")
        let script = """
            #!/bin/sh
            printf '%s\\n' "$5" >> \(Self.quoted(folder.appendingPathComponent("keygen").path))
            env > \(Self.quoted(folder.appendingPathComponent("keygen.environment").path))
            \(seconds > 0 ? "sleep \(seconds)" : "")
            exec /usr/bin/ssh-keygen "$@"

            """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// The names the program of `keygen(waiting:)` was asked about, one each time it ran, or `nil` if it never ran.
    var keygenNames: [String]? {
        lines(of: "keygen")
    }

    /// The arguments the script was given each time it was asked to read the configuration, one after the other.
    var resolveArguments: [String]? {
        lines(of: "resolved")
    }

    /// The environment the script was launched with, as `name=value`, or `nil` if it was never launched.
    var environment: [String]? {
        lines(of: "environment")
    }

    /// The arguments the script was launched with as the `ssh` of a jump, or `nil` if it never was.
    var jumpArguments: [String]? {
        lines(of: "jump.arguments")
    }

    /// The environment the script was launched with as the `ssh` of a jump, or `nil` if it never was.
    var jumpEnvironment: [String]? {
        lines(of: "jump.environment")
    }

    /// The process of the script launched as the `ssh` of a jump, or `nil` if it never was.
    var jumpIdentifier: Int32? {
        lines(of: "jump.pid")?.first.flatMap { Int32($0) }
    }

    /// Waits for the script to be running and returns the identifier of its process, or
    /// `nil` if it has not started in that time.
    func waitForStart(seconds: TimeInterval = 10) -> Int32? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let line = lines(of: "pid")?.first, let pid = Int32(line) {
                return pid
            }
            usleep(10_000)
        }
        return nil
    }

    /// Waits for the process to no longer exist, and tells whether it is gone.
    static func waitForEnd(of pid: Int32, seconds: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while isRunning(pid) {
            guard Date() < deadline else {
                return false
            }
            usleep(10_000)
        }
        return true
    }

    /// Tells whether a process with this identifier exists.
    static func isRunning(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Creates an empty file in the folder of the script, for a script that waits for it.
    func touch(_ name: String) throws {
        try Data().write(to: folder.appendingPathComponent(name))
    }

    /// Writes a loop that waits, 20 seconds at most, for the test to create this file.
    static func waitFor(_ name: String) -> String {
        "i=0; while [ ! -e \"$here/\(name)\" ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i+1)); done"
    }

    /// Removes the script and what it left, after checking that no launch named a path in the home of the account.
    func remove() {
        HomePaths.check((lines(of: "launches") ?? []) + (lines(of: "resolved") ?? []), launchedBy: "The fake ssh")
        try? FileManager.default.removeItem(at: folder)
    }

    /// Returns the text as one word of a shell script, whatever characters it has.
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The lines of a file the script left in its folder, or `nil` if there is no such file.
    func lines(of name: String) -> [String]? {
        guard let contents = try? Data(contentsOf: folder.appendingPathComponent(name)) else {
            return nil
        }
        var lines = String(decoding: contents, as: UTF8.self).components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }
}
