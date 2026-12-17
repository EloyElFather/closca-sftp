// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The environment `ssh` runs with, made from nothing: no variable of this program reaches it but the socket of the key agent.
///
/// An inherited variable can change what a shell started by `ssh` does (measured: `SHELLOPTS` and
/// `PS4` ran a command), so none is passed on.
enum SSHEnvironment {
    /// The `PATH` an app opened from the Finder has, with no `.` in it.
    static let path = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// Returns the user, the home and the login of the account, a `PATH`, `/bin/sh` as the shell, and the agent if there is one.
    ///
    /// The account is the one the system has for this user, not what the environment says.
    static func base(agentSocket: String?) -> [String: String] {
        var environment = ["PATH": path, "SHELL": "/bin/sh"]
        if let entry = getpwuid(getuid()) {
            let name = String(cString: entry.pointee.pw_name)
            environment["USER"] = name
            environment["LOGNAME"] = name
            environment["HOME"] = String(cString: entry.pointee.pw_dir)
        }
        environment["SSH_AUTH_SOCK"] = agentSocket
        return environment
    }

    /// The environment of `base`, with the socket of the key agent of this program, if it has one.
    static var current: [String: String] {
        base(agentSocket: ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"])
    }

    /// Returns the environment to launch `ssh` with: the one given, the helper that answers its questions, and UTF-8.
    ///
    /// With `LC_CTYPE=UTF-8`, `ssh` hands over what the server writes as its bytes, and not escaped. Through a
    /// jump, the helper is also the program the fixed command of the jump runs.
    static func launching(base: [String: String], askpassURL: URL, socketPath: String, throughJump: Bool = false) -> [String: String] {
        var environment = base
        environment["SSH_ASKPASS"] = askpassURL.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment[SSHCommand.askpassSocketVariable] = socketPath
        environment["LC_CTYPE"] = "UTF-8"
        environment[SSHCommand.jumpHelperVariable] = throughJump ? askpassURL.path : nil
        // ssh sets this hint for some questions only. For the rest a value left in the base
        // would reach the helper, which would take it for the kind of question.
        environment["SSH_ASKPASS_PROMPT"] = nil
        return environment
    }
}
