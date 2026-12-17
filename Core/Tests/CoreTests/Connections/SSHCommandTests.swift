// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("ssh command", .timeLimit(.minutes(1)), .onOwnThreads)
struct SSHCommandTests {
    // What a configuration file would say to undo each thing the command sets.
    // `<proxy>` is replaced by the proxy line under test: ssh obeys only the first of the two kinds.
    private static let hostileConfiguration = """
        Host *
          <proxy>
          ForwardAgent yes
          ForwardX11 yes
          LocalForward 8080 localhost:80
          RemoteForward 9090 localhost:90
          DynamicForward 1080
          Tunnel yes
          PermitLocalCommand yes
          LocalCommand touch /tmp/pwned
          RemoteCommand /bin/sh
          RequestTTY force
          SessionType none
          ForkAfterAuthentication yes
          StdinNull yes
          ControlMaster auto
          ControlPath /tmp/cm-%C
          ControlPersist 10m
          BatchMode yes
          StrictHostKeyChecking no
          VerifyHostKeyDNS yes
          NoHostAuthenticationForLocalhost yes
          UpdateHostKeys yes
          GSSAPIDelegateCredentials yes
          ServerAliveInterval 0
          ServerAliveCountMax 100
          LogLevel QUIET
          VisualHostKey yes
          FingerprintHash md5
          EscapeChar ~
          AddKeysToAgent yes
          CheckHostIP yes
          CanonicalizeHostname yes
          KnownHostsCommand /usr/bin/touch /tmp/pwned-khc
          UserKnownHostsFile /tmp/pwned_known_hosts
          GlobalKnownHostsFile /tmp/pwned_global_known_hosts
          HostKeyAlias pwned
          IdentityAgent /tmp/pwned-agent
          IdentityFile /tmp/pwned-key

        """

    private static let knownHosts = KnownHostsFiles(user: ["/tmp/test-hosts/known_hosts"], global: ["/dev/null"])

    private static func resolved(
        _ account: String = "root@192.168.1.10:2222",
        options: [BoundOption] = [],
        strictHostKeyChecking: Bool = false
    ) throws -> ResolvedHost {
        let account = try #require(ServerAccount(text: account))
        return ResolvedHost(
            account: account, options: options, jump: nil, unapplied: [], configurationChoseAccount: false,
            strictHostKeyChecking: strictHostKeyChecking
        )
    }

    private static let helper = URL(fileURLWithPath: "/Applications/SFTP Client.app/Contents/MacOS/sftp-askpass")
    private static let helperCommand = #"knownhostscommand "/Applications/SFTP Client.app/Contents/MacOS/sftp-askpass" --role hostkey %H %t %f"#

    private static func arguments(
        _ resolved: ResolvedHost,
        knownHosts: KnownHostsFiles = knownHosts,
        helper: URL = helper
    ) -> [String] {
        SSHCommand.arguments(for: resolved, knownHosts: knownHosts, askpassURL: helper)
    }

    // Asks the real ssh which settings it would use, without connecting to anything.
    private func effectiveSettings(proxyLine: String, arguments: [String]) throws -> (status: Int32, lines: [String]) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssh-command-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let configuration = folder.appendingPathComponent("config")
        try Data(Self.hostileConfiguration.replacingOccurrences(of: "<proxy>", with: proxyLine).utf8)
            .write(to: configuration)

        let process = Process()
        let output = Pipe()
        process.executableURL = SSHCommand.executableURL
        process.arguments = ["-G", "-F", configuration.path] + arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        endIfStuck(process)

        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        return (process.terminationStatus, lines)
    }

    @Test("Builds the whole argument list")
    func buildsWholeArgumentList() throws {
        let arguments = Self.arguments(try Self.resolved(options: [
            BoundOption(key: "identityfile", value: "/Users/a/my keys/id"),
            BoundOption(key: "identityfile", value: "%d/.ssh/id_work"),
            BoundOption(key: "ciphers", value: "aes256-ctr"),
        ]))

        #expect(arguments == [
            "-F", "none",
            "-a", "-x", "-T",
            "-o", "ClearAllForwardings=yes", "-o", "Tunnel=no",
            "-o", "PermitLocalCommand=no", "-o", "RemoteCommand=none",
            "-o", "ForkAfterAuthentication=no", "-o", "StdinNull=no",
            "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no",
            "-o", "BatchMode=no",
            "-o", "StrictHostKeyChecking=ask",
            "-o", "VerifyHostKeyDNS=no", "-o", "NoHostAuthenticationForLocalhost=no",
            "-o", "UpdateHostKeys=no",
            "-o", "GSSAPIDelegateCredentials=no",
            "-o", "ProxyCommand=none", "-o", "ProxyJump=none",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
            "-o", "LogLevel=INFO",
            "-o", "VisualHostKey=no", "-o", "FingerprintHash=sha256",
            "-o", "EscapeChar=none",
            "-o", "AddKeysToAgent=no", "-o", "CheckHostIP=no", "-o", "CanonicalizeHostname=no",
            "-o", #"KnownHostsCommand="/Applications/SFTP Client.app/Contents/MacOS/sftp-askpass" --role hostkey %H %t %f"#,
            "-o", #"UserKnownHostsFile="/tmp/test-hosts/known_hosts""#,
            "-o", #"GlobalKnownHostsFile="/dev/null""#,
            "-o", #"identityfile="/Users/a/my keys/id""#,
            "-o", #"identityfile="%d/.ssh/id_work""#,
            "-o", #"ciphers="aes256-ctr""#,
            "-l", "root", "-p", "2222",
            "-s", "--", "192.168.1.10", "sftp",
        ])
    }

    // The arguments of an ssh that goes through a jump, and of the ssh of that jump, for these places.
    private static func throughJump(
        destination: String = "alice@dest.example:2201",
        bastion: String = "bob@bastion.example:2202",
        bastionOptions: [BoundOption] = []
    ) throws -> (main: [String], jump: [String]) {
        let account = try #require(ServerAccount(text: destination))
        let main = ResolvedHost(
            account: account, options: [], jump: try ConnectionTarget(parsing: "bastion"), unapplied: [], configurationChoseAccount: false
        )
        let jump = try resolved(bastion, options: bastionOptions)
        return (
            Self.arguments(main),
            SSHCommand.jumpArguments(bastion: jump, destination: account, knownHosts: knownHosts, askpassURL: helper)
        )
    }

    @Test("Builds the whole argument list of an ssh that goes through a jump: the same list, with the fixed command of the jump")
    func buildsArgumentsThroughJump() throws {
        let arguments = try Self.throughJump(destination: "root@192.168.1.10:2222").main

        #expect(arguments == [
            "-F", "none",
            "-a", "-x", "-T",
            "-o", "ClearAllForwardings=yes", "-o", "Tunnel=no",
            "-o", "PermitLocalCommand=no", "-o", "RemoteCommand=none",
            "-o", "ForkAfterAuthentication=no", "-o", "StdinNull=no",
            "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no",
            "-o", "BatchMode=no",
            "-o", "StrictHostKeyChecking=ask",
            "-o", "VerifyHostKeyDNS=no", "-o", "NoHostAuthenticationForLocalhost=no",
            "-o", "UpdateHostKeys=no",
            "-o", "GSSAPIDelegateCredentials=no",
            "-o", #"ProxyCommand="$SFTP_JUMP_HELPER" --role jump"#, "-o", "ProxyJump=none",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
            "-o", "LogLevel=INFO",
            "-o", "VisualHostKey=no", "-o", "FingerprintHash=sha256",
            "-o", "EscapeChar=none",
            "-o", "AddKeysToAgent=no", "-o", "CheckHostIP=no", "-o", "CanonicalizeHostname=no",
            "-o", #"KnownHostsCommand="/Applications/SFTP Client.app/Contents/MacOS/sftp-askpass" --role hostkey %H %t %f"#,
            "-o", #"UserKnownHostsFile="/tmp/test-hosts/known_hosts""#,
            "-o", #"GlobalKnownHostsFile="/dev/null""#,
            "-l", "root", "-p", "2222",
            "-s", "--", "192.168.1.10", "sftp",
        ])
    }

    @Test("Builds the whole argument list of the ssh of a jump: the whole list, what the bastion resolved to, and a forward to the destination")
    func buildsJumpArguments() throws {
        let arguments = try Self.throughJump(
            destination: "root@192.168.1.10:2222",
            bastionOptions: [BoundOption(key: "identityfile", value: "/Users/a/.ssh/id_jump")]
        ).jump

        #expect(arguments == [
            "-F", "none",
            "-a", "-x", "-T",
            "-o", "ClearAllForwardings=yes", "-o", "Tunnel=no",
            "-o", "PermitLocalCommand=no", "-o", "RemoteCommand=none",
            "-o", "ForkAfterAuthentication=no", "-o", "StdinNull=no",
            "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no",
            "-o", "BatchMode=no",
            "-o", "StrictHostKeyChecking=ask",
            "-o", "VerifyHostKeyDNS=no", "-o", "NoHostAuthenticationForLocalhost=no",
            "-o", "UpdateHostKeys=no",
            "-o", "GSSAPIDelegateCredentials=no",
            "-o", "ProxyCommand=none", "-o", "ProxyJump=none",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
            "-o", "LogLevel=INFO",
            "-o", "VisualHostKey=no", "-o", "FingerprintHash=sha256",
            "-o", "EscapeChar=none",
            "-o", "AddKeysToAgent=no", "-o", "CheckHostIP=no", "-o", "CanonicalizeHostname=no",
            "-o", #"KnownHostsCommand="/Applications/SFTP Client.app/Contents/MacOS/sftp-askpass" --role hostkey %H %t %f"#,
            "-o", #"UserKnownHostsFile="/tmp/test-hosts/known_hosts""#,
            "-o", #"GlobalKnownHostsFile="/dev/null""#,
            "-o", #"identityfile="/Users/a/.ssh/id_jump""#,
            "-l", "bob", "-p", "2202",
            "-W", "[192.168.1.10]:2222", "--", "bastion.example",
        ])
    }

    @Test("Gives the command of the jump before it turns the jumps of ssh off, in the main ssh and in that of the jump")
    func givesProxyCommandFirst() throws {
        let (main, jump) = try Self.throughJump()
        let plain = Self.arguments(try Self.resolved())

        for arguments in [main, jump, plain] {
            let command = try #require(arguments.firstIndex { $0.hasPrefix("ProxyCommand=") })
            let jumps = try #require(arguments.firstIndex(of: "ProxyJump=none"))
            #expect(command < jumps)
            #expect(arguments.filter { $0.hasPrefix("ProxyCommand=") || $0.hasPrefix("ProxyJump=") }.count == 2)
        }
    }

    @Test("Forwards the jump to the destination between brackets, whatever its host", arguments: [
        ("root@[::1]:22", "[::1]:22"),
        ("root@[fe80::1%en0]:2222", "[fe80::1%en0]:2222"),
        ("root@dest.example:22", "[dest.example]:22"),
        ("root@10.0.0.7:65535", "[10.0.0.7]:65535"),
    ])
    func forwardsBetweenBrackets(destination: String, forward: String) throws {
        let jump = try Self.throughJump(destination: destination).jump

        #expect(jump.suffix(4) == ["-W", forward, "--", "bastion.example"])
    }

    @Test("Has no data of the destination or of the bastion in the command of the jump, which goes through a shell")
    func keepsDataOutOfProxyCommand() throws {
        let (main, jump) = try Self.throughJump(destination: "alice@dest.example:2201", bastion: "bob@bastion.example:2202")

        let commands = (main + jump).filter { $0.hasPrefix("ProxyCommand=") }
        #expect(commands == [#"ProxyCommand="$SFTP_JUMP_HELPER" --role jump"#, "ProxyCommand=none"])
        for data in ["alice", "dest.example", "2201", "bob", "bastion.example", "2202"] {
            #expect(!commands.contains { $0.contains(data) }, "\(data) is in a command that a shell runs")
        }
        #expect(SSHCommand.proxyCommand == #""$SFTP_JUMP_HELPER" --role jump"#)
        #expect(SSHCommand.jumpHelperVariable == "SFTP_JUMP_HELPER")
    }

    @Test("Passes an IPv6 address without brackets, after the double dash")
    func passesIPv6Address() throws {
        let arguments = Self.arguments(try Self.resolved("root@[::1]:2222"))

        #expect(arguments.suffix(8) == ["-l", "root", "-p", "2222", "-s", "--", "::1", "sftp"])
    }

    @Test("Writes each file of known hosts between quotes, the percent signs of its own doubled, and none when there are none")
    func writesKnownHostsFiles() throws {
        let files = KnownHostsFiles(user: ["/a b/known_hosts", "/c/100%/k"], global: ["/etc/x \"y\"", "/d/%h"])
        let arguments = Self.arguments(try Self.resolved(), knownHosts: files)
        let none = Self.arguments(try Self.resolved(), knownHosts: KnownHostsFiles(user: [], global: []))

        #expect(arguments.contains(#"UserKnownHostsFile="/a b/known_hosts" "/c/100%%/k""#))
        #expect(arguments.contains(#"GlobalKnownHostsFile="/etc/x \"y\"" "/d/%h""#))
        #expect(none.contains("UserKnownHostsFile=none"))
        #expect(none.contains("GlobalKnownHostsFile=none"))
    }

    @Test("Has ssh tell the helper the key the server presented, with the path of the helper between quotes, as it is", arguments: [
        ("/Applications/SFTPClient.app/Contents/MacOS/sftp-askpass",
         #"KnownHostsCommand="/Applications/SFTPClient.app/Contents/MacOS/sftp-askpass" --role hostkey %H %t %f"#),
        (#"/a b/q"u\o%te/sftp-askpass"#, #"KnownHostsCommand="/a b/q\"u\\o%te/sftp-askpass" --role hostkey %H %t %f"#),
    ])
    func givesHostKeyCommand(path: String, option: String) throws {
        let arguments = Self.arguments(try Self.resolved(), helper: URL(fileURLWithPath: path))

        #expect(arguments.filter { $0.hasPrefix("KnownHostsCommand=") } == [option])
    }

    @Test("Gives the known hosts of the account by default, as ssh would")
    func givesStandardKnownHosts() {
        #expect(KnownHostsFiles.standard == KnownHostsFiles(
            user: ["~/.ssh/known_hosts", "~/.ssh/known_hosts2"],
            global: ["/etc/ssh/ssh_known_hosts", "/etc/ssh/ssh_known_hosts2"]
        ))
    }

    @Test("Quotes a value as ssh reads it back", arguments: [
        ("plain", #""plain""#),
        ("/a b/c", #""/a b/c""#),
        (#"back\slash"#, #""back\\slash""#),
        (#"say "hi""#, #""say \"hi\"""#),
        ("100%", #""100%""#),
        ("", #""""#),
    ])
    func quotes(value: String, quoted: String) {
        #expect(SSHCommand.quoted(value) == quoted)
    }

    @Test(
        "The real ssh agrees that a hostile configuration cannot relax the options, even if it were read",
        arguments: ["ProxyJump jump.example.com", "ProxyCommand nc %h %p"]
    )
    func hostileConfigurationCannotRelaxOptions(proxyLine: String) throws {
        // Without the `-F none` in front: the options alone are a second barrier.
        let arguments = Self.arguments(try Self.resolved())
        #expect(arguments.prefix(2) == ["-F", "none"])
        let settings = try effectiveSettings(proxyLine: proxyLine, arguments: Array(arguments.dropFirst(2)))

        #expect(settings.status == 0)
        let expected = [
            "hostname 192.168.1.10",
            "user root",
            "port 2222",
            "forwardagent no",
            "forwardx11 no",
            "requesttty false",
            "sessiontype subsystem",
            "clearallforwardings yes",
            "tunnel false",
            "permitlocalcommand no",
            "forkafterauthentication no",
            "stdinnull no",
            "controlmaster false",
            "controlpersist no",
            "batchmode no",
            "stricthostkeychecking ask",
            "verifyhostkeydns false",
            "nohostauthenticationforlocalhost no",
            "updatehostkeys false",
            "gssapidelegatecredentials no",
            "serveraliveinterval 15",
            "serveralivecountmax 3",
            "loglevel INFO",
            "visualhostkey no",
            "fingerprinthash SHA256",
            "escapechar none",
            "addkeystoagent false",
            "checkhostip no",
            "canonicalizehostname false",
            "userknownhostsfile /tmp/test-hosts/known_hosts",
            "globalknownhostsfile /dev/null",
            Self.helperCommand,
        ]
        for line in expected {
            #expect(settings.lines.contains(line), "ssh does not report: \(line)")
        }
        let forbidden = [
            "proxyjump ", "proxycommand ", "controlpath ", "remotecommand ",
            "localforward ", "remoteforward ", "dynamicforward ",
        ]
        for prefix in forbidden {
            #expect(!settings.lines.contains { $0.hasPrefix(prefix) }, "ssh still reports: \(prefix)")
        }
        #expect(!settings.lines.contains { $0.contains("pwned-khc") })
    }

    @Test(
        "The real ssh reads no configuration given before the arguments",
        arguments: ["ProxyJump jump.example.com", "ProxyCommand nc %h %p"]
    )
    func readsNoConfigurationBeforeArguments(proxyLine: String) throws {
        let settings = try effectiveSettings(proxyLine: proxyLine, arguments: Self.arguments(try Self.resolved()))

        #expect(settings.status == 0)
        #expect(settings.lines.contains("userknownhostsfile /tmp/test-hosts/known_hosts"))
        #expect(settings.lines.contains("forwardagent no"))
        #expect(settings.lines.filter { $0.hasPrefix("knownhostscommand ") } == [Self.helperCommand])
        let forbidden = [
            "hostkeyalias ", "identityagent ", "localcommand ", "proxyjump ", "proxycommand ",
            "identityfile /tmp/pwned-key",
        ]
        for prefix in forbidden {
            #expect(!settings.lines.contains { $0.hasPrefix(prefix) }, "ssh still reports: \(prefix)")
        }
    }

    @Test(
        "The real ssh agrees that a hostile configuration cannot relax the options of the ssh of a jump, even if it were read",
        arguments: ["ProxyJump jump.example.com", "ProxyCommand nc %h %p"]
    )
    func hostileConfigurationCannotRelaxJump(proxyLine: String) throws {
        let jump = try Self.throughJump(destination: "root@192.168.1.10:2222", bastion: "bob@10.0.0.9:2202").jump
        #expect(jump.prefix(2) == ["-F", "none"])
        let settings = try effectiveSettings(proxyLine: proxyLine, arguments: Array(jump.dropFirst(2)))

        #expect(settings.status == 0)
        for line in [
            "hostname 10.0.0.9", "user bob", "port 2202", "forwardagent no", "stricthostkeychecking ask",
            "updatehostkeys false", "permitlocalcommand no", "controlmaster false", "addkeystoagent false",
            "userknownhostsfile /tmp/test-hosts/known_hosts", "globalknownhostsfile /dev/null", Self.helperCommand,
        ] {
            #expect(settings.lines.contains(line), "ssh does not report: \(line)")
        }
        for prefix in ["proxyjump ", "proxycommand ", "controlpath ", "localforward ", "remotecommand "] {
            #expect(!settings.lines.contains { $0.hasPrefix(prefix) }, "ssh still reports: \(prefix)")
        }
    }

    @Test("The real ssh takes the command of the jump as it is written, for a shell to run")
    func readsProxyCommandBack() throws {
        let main = try Self.throughJump().main
        let settings = try effectiveSettings(proxyLine: "", arguments: main)

        #expect(settings.status == 0)
        #expect(settings.lines.filter { $0.hasPrefix("proxycommand ") } == [#"proxycommand "$SFTP_JUMP_HELPER" --role jump"#])
        #expect(!settings.lines.contains { $0.hasPrefix("proxyjump ") })
    }

    @Test("The real ssh reads the options bound from a configuration back as they were written")
    func readsBoundOptionsBack() throws {
        let options = [
            BoundOption(key: "identityfile", value: #"/tmp/a b/q"uote\slash"#),
            BoundOption(key: "identityfile", value: "%d/.ssh/id_work"),
            BoundOption(key: "pubkeyauthentication", value: "false"),
            BoundOption(key: "hostkeyalgorithms", value: "+ssh-rsa"),
            BoundOption(key: "preferredauthentications", value: "publickey,password"),
        ]
        let settings = try effectiveSettings(proxyLine: "", arguments: Self.arguments(try Self.resolved(options: options)))

        #expect(settings.lines.filter { $0.hasPrefix("identityfile ") } == [
            #"identityfile /tmp/a b/q"uote\slash"#, "identityfile %d/.ssh/id_work",
        ])
        #expect(settings.lines.contains("pubkeyauthentication false"))
        #expect(settings.lines.contains("preferredauthentications publickey,password"))
        #expect(settings.lines.contains { $0.hasPrefix("hostkeyalgorithms ") && $0.hasSuffix(",ssh-rsa") })
    }

    @Test("Refuses servers it does not know without asking, in the place of the question, for the ssh whose configuration says so")
    func refusesUnknownServersWhenStrict() throws {
        let strict = Self.arguments(try Self.resolved(strictHostKeyChecking: true))
        let main = ResolvedHost(
            account: try #require(ServerAccount(text: "alice@dest.example:2201")), options: [],
            jump: try ConnectionTarget(parsing: "bastion"), unapplied: [], configurationChoseAccount: false, strictHostKeyChecking: true
        )
        let jump = SSHCommand.jumpArguments(
            bastion: try Self.resolved("bob@bastion.example:2202"), destination: main.account, knownHosts: Self.knownHosts, askpassURL: Self.helper
        )

        #expect(strict.filter { $0.hasPrefix("StrictHostKeyChecking=") } == ["StrictHostKeyChecking=yes"])
        #expect(strict.firstIndex(of: "StrictHostKeyChecking=yes") == Self.arguments(try Self.resolved()).firstIndex(of: "StrictHostKeyChecking=ask"))
        #expect(Self.arguments(main).filter { $0.hasPrefix("StrictHostKeyChecking=") } == ["StrictHostKeyChecking=yes"])
        #expect(jump.filter { $0.hasPrefix("StrictHostKeyChecking=") } == ["StrictHostKeyChecking=ask"])
    }

    @Test("The real ssh reads back the protections bound from a configuration, and the socket of the agent, as ssh -G wrote them")
    func readsProtectionsBack() throws {
        let options = [
            BoundOption(key: "identityagent", value: "/tmp/q%%r/agent"),
            BoundOption(key: "hashknownhosts", value: "yes"),
            BoundOption(key: "revokedhostkeys", value: "/tmp/a b/100%%/revoked"),
        ]
        let strict = try effectiveSettings(
            proxyLine: "", arguments: Self.arguments(try Self.resolved(options: options, strictHostKeyChecking: true))
        )
        let asking = try effectiveSettings(proxyLine: "", arguments: Self.arguments(try Self.resolved()))

        #expect(strict.status == 0)
        #expect(strict.lines.contains("stricthostkeychecking true"))
        #expect(strict.lines.contains("hashknownhosts yes"))
        #expect(strict.lines.contains("revokedhostkeys /tmp/a b/100%/revoked"))
        #expect(strict.lines.contains("identityagent /tmp/q%r/agent"))
        #expect(asking.lines.contains("stricthostkeychecking ask"))
        #expect(asking.lines.contains("revokedhostkeys none"))
    }

    @Test("The real ssh takes the known hosts of the account as its own by default")
    func takesStandardKnownHosts() throws {
        let settings = try effectiveSettings(
            proxyLine: "",
            arguments: Self.arguments(try Self.resolved(), knownHosts: .standard)
        )
        let home = String(cString: getpwuid(getuid())!.pointee.pw_dir)

        #expect(settings.lines.contains("userknownhostsfile \(home)/.ssh/known_hosts \(home)/.ssh/known_hosts2"))
        #expect(settings.lines.contains("globalknownhostsfile /etc/ssh/ssh_known_hosts /etc/ssh/ssh_known_hosts2"))
    }

    @Test("The hostile configuration does apply when the options are not given")
    func hostileConfigurationAppliesWithoutOptions() throws {
        let jump = try effectiveSettings(proxyLine: "ProxyJump jump.example.com", arguments: ["--", "192.168.1.10"])
        let command = try effectiveSettings(proxyLine: "ProxyCommand nc %h %p", arguments: ["--", "192.168.1.10"])

        #expect(jump.status == 0)
        #expect(jump.lines.contains("proxyjump jump.example.com"))
        #expect(jump.lines.contains("forwardagent yes"))
        #expect(jump.lines.contains("stricthostkeychecking false"))
        #expect(jump.lines.contains("sessiontype none"))
        #expect(jump.lines.contains("updatehostkeys true"))
        #expect(jump.lines.contains("gssapidelegatecredentials yes"))
        #expect(jump.lines.contains("serveraliveinterval 0"))
        #expect(jump.lines.contains("serveralivecountmax 100"))
        #expect(jump.lines.contains { $0.hasPrefix("controlpath ") })
        #expect(command.lines.contains { $0.hasPrefix("proxycommand nc ") })
    }
}
