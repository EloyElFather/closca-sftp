// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Environment of ssh")
struct SSHEnvironmentTests {
    // The account that runs the tests, as the system tells it and not as the environment says.
    private static var account: (name: String, home: String) {
        let entry = getpwuid(getuid())!
        return (String(cString: entry.pointee.pw_name), String(cString: entry.pointee.pw_dir))
    }

    @Test("Makes the environment from nothing, with the user and the home of the account")
    func makesBaseFromNothing() {
        let environment = SSHEnvironment.base(agentSocket: nil)

        #expect(environment == [
            "HOME": Self.account.home,
            "USER": Self.account.name,
            "LOGNAME": Self.account.name,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "SHELL": "/bin/sh",
        ])
    }

    @Test("Adds the socket of the key agent when there is one")
    func addsAgentSocket() {
        let environment = SSHEnvironment.base(agentSocket: "/private/tmp/com.apple.launchd.x/Listeners")

        #expect(environment["SSH_AUTH_SOCK"] == "/private/tmp/com.apple.launchd.x/Listeners")
        #expect(Set(environment.keys) == ["HOME", "USER", "LOGNAME", "PATH", "SHELL", "SSH_AUTH_SOCK"])
    }

    @Test("Takes from this program only the socket of the key agent")
    func takesOnlyAgentFromProcess() {
        let environment = SSHEnvironment.current
        let agent = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]

        #expect(environment == SSHEnvironment.base(agentSocket: agent))
    }

    @Test("Adds the helper, its socket and the character set to launch ssh, and nothing else")
    func addsHelper() {
        let environment = SSHEnvironment.launching(
            base: SSHEnvironment.base(agentSocket: "/tmp/agent"),
            askpassURL: URL(fileURLWithPath: "/opt/x/sftp-askpass"),
            socketPath: "/tmp/d/s"
        )

        #expect(environment == SSHEnvironment.base(agentSocket: "/tmp/agent").merging([
            "SSH_ASKPASS": "/opt/x/sftp-askpass",
            "SSH_ASKPASS_REQUIRE": "force",
            "SFTP_ASKPASS_SOCKET": "/tmp/d/s",
            "LC_CTYPE": "UTF-8",
        ]) { _, new in new })
    }

    @Test("Adds the helper as the program of the jump only to launch an ssh that goes through one")
    func addsJumpHelper() {
        let base = SSHEnvironment.base(agentSocket: nil)
        let helper = URL(fileURLWithPath: "/opt/x y/sftp-askpass")

        let through = SSHEnvironment.launching(base: base, askpassURL: helper, socketPath: "/tmp/d/s", throughJump: true)
        let direct = SSHEnvironment.launching(base: base, askpassURL: helper, socketPath: "/tmp/d/s", throughJump: false)

        #expect(through == direct.merging(["SFTP_JUMP_HELPER": "/opt/x y/sftp-askpass"]) { _, new in new })
        #expect(direct["SFTP_JUMP_HELPER"] == nil)
        #expect(SSHEnvironment.launching(base: base, askpassURL: helper, socketPath: "/tmp/d/s") == direct)
    }

    @Test("Takes a leftover prompt hint out of the environment it is given")
    func removesInheritedHint() {
        let environment = SSHEnvironment.launching(
            base: ["SSH_ASKPASS_PROMPT": "none", "HOME": "/Users/x", "SSH_ASKPASS_REQUIRE": "never"],
            askpassURL: URL(fileURLWithPath: "/opt/x/sftp-askpass"),
            socketPath: "/tmp/d/s"
        )

        #expect(environment["SSH_ASKPASS_PROMPT"] == nil)
        #expect(environment["SSH_ASKPASS_REQUIRE"] == "force")
        #expect(environment["HOME"] == "/Users/x")
    }
}
