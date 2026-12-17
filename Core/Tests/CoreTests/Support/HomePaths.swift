// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

/// Finds, among the arguments a test launched `ssh` with, any path inside the real home of the account.
///
/// No test may have `ssh` read or write the files of the person: its configuration, its keys or its known hosts.
enum HomePaths {
    /// The home of the account, as the system has it.
    static let home = String(cString: getpwuid(getuid())!.pointee.pw_dir)

    /// The askpass helper of this build, as the tests and `sftp-probe` name it, which `ssh` runs with the key of the server.
    ///
    /// It is no file of the person, though the build may be inside the home: between quotes, as `ssh` gets it, it is
    /// the only path of the home allowed.
    static let helper: [String] = {
        let url = builtProductURL("sftp-askpass")
        return [url.path, url.resolvingSymlinksInPath().path]
    }()

    /// Returns the arguments that name the home: with its path, or with `~`, once the programs allowed are left out.
    static func found(in arguments: [String], home: String = home, allowing programs: [String] = helper) -> [String] {
        arguments.filter { argument in
            let rest = programs.reduce(argument) { $0.replacingOccurrences(of: SSHCommand.quoted($1), with: "") }
            return rest.contains(home + "/") || rest.hasSuffix(home) || rest.contains("~")
        }
    }

    /// Records an issue in the running test for each argument that names the home.
    static func check(_ arguments: [String], launchedBy who: String) {
        for argument in found(in: arguments) {
            Issue.record("\(who) was launched with a path in the home of the account: \(argument)")
        }
    }
}

extension KnownHostsFiles {
    /// Files of known hosts for a test that never connects: none of them is the person's.
    static let forTests = KnownHostsFiles(user: ["/dev/null"], global: ["/dev/null"])
}
