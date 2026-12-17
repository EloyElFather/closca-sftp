// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import sftp_probe

@Suite("sftp-probe command line")
struct CommandTests {
    @Test("Lists the current folder of this Mac when it is given nothing")
    func defaultsToLocalFolder() {
        #expect(Command(arguments: []) == .local(path: "."))
    }

    @Test("Takes a single argument as a folder of this Mac, whatever it looks like", arguments: ["/tmp", "-x", "--help"])
    func takesLocalPath(path: String) {
        #expect(Command(arguments: [path]) == .local(path: path))
    }

    @Test("Takes what follows --ssh as the target, and the folder after it if there is one")
    func takesTarget() {
        #expect(Command(arguments: ["--ssh", "root@h"]) == .remote(target: "root@h", path: ".", sshProgram: nil, knownHosts: nil))
        #expect(Command(arguments: ["--ssh", "root@h:22", "/etc"]) == .remote(target: "root@h:22", path: "/etc", sshProgram: nil, knownHosts: nil))
    }

    @Test("Takes what follows --ssh as the target even if it looks like an option", arguments: [
        "-oProxyCommand=x", "--ssh", "--ssh-program",
    ])
    func takesOptionLookingTarget(target: String) {
        #expect(Command(arguments: ["--ssh", target]) == .remote(target: target, path: ".", sshProgram: nil, knownHosts: nil))
    }

    @Test("Takes the ssh to launch from --ssh-program")
    func takesProgram() {
        #expect(
            Command(arguments: ["--ssh-program", "/x/ssh", "--ssh", "h", "/etc"])
                == .remote(target: "h", path: "/etc", sshProgram: "/x/ssh", knownHosts: nil)
        )
    }

    @Test("Takes the known hosts from --known-hosts, alone or after --ssh-program")
    func takesKnownHosts() {
        #expect(
            Command(arguments: ["--known-hosts", "/t/kh", "--ssh", "h"])
                == .remote(target: "h", path: ".", sshProgram: nil, knownHosts: "/t/kh")
        )
        #expect(
            Command(arguments: ["--ssh-program", "/x/ssh", "--known-hosts", "/t/kh", "--ssh", "h", "/etc"])
                == .remote(target: "h", path: "/etc", sshProgram: "/x/ssh", knownHosts: "/t/kh")
        )
    }

    @Test("Refuses arguments that are neither of its two forms", arguments: [
        ["/tmp", "/var"],
        ["--ssh"],
        ["--ssh", "h", "/etc", "more"],
        ["--ssh-program"],
        ["--ssh-program", "/x/ssh"],
        ["--ssh-program", "/x/ssh", "/tmp"],
        ["--ssh-program", "/x/ssh", "--ssh"],
        ["--ssh-program", "--ssh", "h"],
        ["/tmp", "--ssh", "h"],
        ["--known-hosts"],
        ["--known-hosts", "/t/kh"],
        ["--known-hosts", "/t/kh", "/tmp"],
        ["--known-hosts", "--ssh", "h"],
        ["--known-hosts", "/t/kh", "--ssh-program", "/x/ssh", "--ssh", "h"],
        ["--ssh-program", "/x/ssh", "--known-hosts", "/t/kh"],
        ["--known-hosts", "/t/kh", "--known-hosts", "/t/other", "--ssh", "h"],
    ])
    func refusesOtherForms(arguments: [String]) {
        #expect(Command(arguments: arguments) == nil)
    }
}
