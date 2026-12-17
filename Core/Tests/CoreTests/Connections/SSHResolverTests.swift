// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("ssh configuration resolver", .timeLimit(.minutes(1)), .onOwnThreads)
struct SSHResolverTests {
    // A script in the place of `ssh -G`: it notes each call and writes what the test prepared.
    private struct FakeResolver {
        let folder: URL
        let url: URL

        init(_ body: String = #"if [ "$2" = none ]; then cat "$here/baseline"; else cat "$here/configured"; fi"#) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("fake-ssh-g-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            url = folder.appendingPathComponent("ssh")
            let script = """
                #!/bin/sh
                here=\(FakeSSH.quoted(folder.path))
                n=$(($(cat "$here/count" 2>/dev/null || echo 0) + 1))
                echo "$n" > "$here/count"
                printf '%s\\n' "$@" > "$here/arguments.$n"
                env > "$here/environment.$n"
                \(body)

                """
            try Data(script.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        func prepare(configured: String, baseline: String) throws {
            try Data(configured.utf8).write(to: folder.appendingPathComponent("configured"))
            try Data(baseline.utf8).write(to: folder.appendingPathComponent("baseline"))
        }

        func lines(of name: String) -> [String]? {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else {
                return nil
            }
            var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            if lines.last == "" {
                lines.removeLast()
            }
            return lines
        }

        var calls: Int {
            lines(of: "count")?.first.flatMap { Int($0) } ?? 0
        }

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static let configured = """
        host raspi
        user root
        hostname 192.168.1.10
        port 2222
        identitiesonly yes
        ciphers aes256-ctr
        userknownhostsfile /tmp/elsewhere
        sendenv LANG
        sendenv LC_*

        """

    private static let baseline = """
        host 192.168.1.10
        user eloy
        hostname 192.168.1.10
        port 22
        identitiesonly no
        ciphers chacha20-poly1305@openssh.com,aes256-ctr
        userknownhostsfile /Users/someone/.ssh/known_hosts

        """

    private static let environment = SSHEnvironment.base(agentSocket: "/tmp/agent.sock")
    private static let helper = URL(fileURLWithPath: "/Applications/SFTPClient.app/Contents/MacOS/sftp-askpass")

    private static func request(_ text: String = "raspi") throws -> ConnectionRequest {
        ConnectionRequest(target: try ConnectionTarget(parsing: text))
    }

    // Resolves on a thread of its own, so that a resolution that never ends makes the test fail instead of hang.
    private static func resolve(
        with resolver: SSHResolver,
        _ request: ConnectionRequest,
        cancellation: ConnectionCancellation = ConnectionCancellation()
    ) throws -> Result<ResolvedHost, any Error> {
        try #require(start(with: resolver, request, cancellation: cancellation).wait(until: Date().addingTimeInterval(30)))
    }

    private static func start(
        with resolver: SSHResolver,
        _ request: ConnectionRequest,
        cancellation: ConnectionCancellation
    ) -> Latch<Result<ResolvedHost, any Error>> {
        let result = Latch<Result<ResolvedHost, any Error>>()
        Thread.detachNewThread {
            result.set(Result { try resolver.resolve(request, cancellation: cancellation) })
        }
        return result
    }

    private static func error(of result: Result<ResolvedHost, any Error>) -> (any Error)? {
        if case .failure(let error) = result {
            return error
        }
        return nil
    }

    @Test("Reads the configuration and binds what it changed")
    func resolves() throws {
        let fake = try FakeResolver()
        defer { fake.remove() }
        try fake.prepare(configured: Self.configured, baseline: Self.baseline)
        let resolver = SSHResolver(sshURL: fake.url, configFile: nil, environment: Self.environment)

        let resolved = try Self.resolve(with: resolver, try Self.request()).get()

        #expect(resolved.account == (try ServerAccount(user: "root", host: "192.168.1.10", port: 2222)))
        #expect(resolved.options == [BoundOption(key: "identitiesonly", value: "yes"), BoundOption(key: "ciphers", value: "aes256-ctr")])
        #expect(resolved.unapplied == ["userknownhostsfile"])
        #expect(resolved.differs(from: try ConnectionTarget(parsing: "raspi")))
    }

    @Test("Asks for what was chosen, with its user and port, and then for the host it resolved to with no configuration")
    func asksTwice() throws {
        let fake = try FakeResolver()
        defer { fake.remove() }
        try fake.prepare(configured: Self.configured, baseline: Self.baseline)
        let plain = SSHResolver(sshURL: fake.url, configFile: nil, environment: Self.environment)
        let withFile = SSHResolver(sshURL: fake.url, configFile: "/tmp/test config", environment: Self.environment)

        _ = try Self.resolve(with: plain, try Self.request("admin@raspi:2200")).get()
        _ = try Self.resolve(with: withFile, try Self.request("raspi")).get()

        #expect(fake.calls == 4)
        #expect(fake.lines(of: "arguments.1") == ["-G", "-l", "admin", "-p", "2200", "--", "raspi"])
        #expect(fake.lines(of: "arguments.2") == ["-F", "none", "-G", "--", "192.168.1.10"])
        #expect(fake.lines(of: "arguments.3") == ["-F", "/tmp/test config", "-G", "--", "raspi"])
        #expect(fake.lines(of: "arguments.4") == ["-F", "none", "-G", "--", "192.168.1.10"])
    }

    @Test("Runs ssh -G with the environment it is given, without the helper or its socket")
    func runsWithoutHelper() throws {
        let fake = try FakeResolver()
        defer { fake.remove() }
        try fake.prepare(configured: Self.configured, baseline: Self.baseline)
        let resolver = SSHResolver(sshURL: fake.url, configFile: nil, environment: Self.environment)

        _ = try Self.resolve(with: resolver, try Self.request()).get()

        for call in 1...2 {
            let names = Set((fake.lines(of: "environment.\(call)") ?? []).map { String($0.prefix { $0 != "=" }) })
            // What the shell that runs the script adds.
            #expect(names.subtracting(["PWD", "SHLVL", "_"]) == Set(Self.environment.keys))
            #expect(fake.lines(of: "environment.\(call)")?.contains("SSH_AUTH_SOCK=/tmp/agent.sock") == true)
        }
    }

    @Test("Asks nothing more when the host it resolved to is not safe to give ssh", arguments: [
        "-oProxyCommand=touch", "pwn;touch x", "$(touch x)",
    ])
    func refusesUnsafeHostBeforeAskingAgain(host: String) throws {
        let fake = try FakeResolver()
        defer { fake.remove() }
        try fake.prepare(configured: Self.configured.replacingOccurrences(of: "hostname 192.168.1.10", with: "hostname \(host)"), baseline: Self.baseline)
        let resolver = SSHResolver(sshURL: fake.url, configFile: nil, environment: Self.environment)

        let error = Self.error(of: try Self.resolve(with: resolver, try Self.request()))

        #expect(error as? ResolveError == .invalidValue(option: "hostname"))
        #expect(fake.calls == 1)
    }

    @Test("Says what ssh -G wrote when it fails, and asks nothing more")
    func reportsFailure() throws {
        let fake = try FakeResolver(#"echo "line 3: Bad configuration option: pwn" >&2; echo "terminating" >&2; exit 255"#)
        defer { fake.remove() }
        let resolver = SSHResolver(sshURL: fake.url, configFile: nil, environment: Self.environment)

        let error = Self.error(of: try Self.resolve(with: resolver, try Self.request()))

        #expect(error as? ResolveError == .sshFailed(lines: [Array("line 3: Bad configuration option: pwn".utf8), Array("terminating".utf8)]))
        #expect(fake.calls == 1)
    }

    @Test("Takes as a failure an ssh -G that ends well without writing anything, or that is ended by a signal")
    func reportsEmptyOrSignalled() throws {
        let empty = try FakeResolver("exit 0")
        defer { empty.remove() }
        let killed = try FakeResolver("kill -9 $$")
        defer { killed.remove() }

        let nothing = Self.error(of: try Self.resolve(with: SSHResolver(sshURL: empty.url, environment: Self.environment), try Self.request()))
        let signalled = Self.error(of: try Self.resolve(with: SSHResolver(sshURL: killed.url, environment: Self.environment), try Self.request()))

        #expect(nothing as? ResolveError == .outputMalformed)
        #expect(signalled as? ResolveError == .sshFailed(lines: []))
    }

    @Test("Keeps 64 KiB at most of what ssh -G writes when it fails")
    func keepsBoundedLines() throws {
        let fake = try FakeResolver(#"head -c 1000000 /dev/zero | tr '\0' x >&2; echo >&2; echo last >&2; exit 255"#)
        defer { fake.remove() }
        let resolver = SSHResolver(sshURL: fake.url, environment: Self.environment)

        let error = Self.error(of: try Self.resolve(with: resolver, try Self.request()))

        guard case .sshFailed(let lines) = error as? ResolveError else {
            Issue.record("not a failure of ssh: \(String(describing: error))")
            return
        }
        #expect(lines.last == Array("last".utf8))
        #expect(lines.reduce(0) { $0 + $1.count } <= 64 * 1024)
    }

    @Test("Refuses an output of more than 256 KiB, and ends the ssh that writes it")
    func refusesTooMuch() throws {
        let fake = try FakeResolver(#"echo $$ > "$here/pid"; head -c 307200 /dev/zero | tr '\0' a; exec sleep 30"#)
        defer { fake.remove() }
        let resolver = SSHResolver(sshURL: fake.url, environment: Self.environment)

        let error = Self.error(of: try Self.resolve(with: resolver, try Self.request()))

        #expect(error as? ResolveError == .outputTooLarge)
        let pid = try #require(fake.lines(of: "pid")?.first.flatMap { Int32($0) })
        #expect(FakeSSH.waitForEnd(of: pid, seconds: 5))
    }

    @Test("Gives up an ssh -G that never ends when the connection is given up, and leaves nothing it launched")
    func givesUp() throws {
        let fake = try FakeResolver(#"sleep 30 & echo $! > "$here/child"; echo $$ > "$here/pid"; wait"#)
        defer { fake.remove() }
        let resolver = SSHResolver(sshURL: fake.url, environment: Self.environment)
        let cancellation = ConnectionCancellation()
        let result = Self.start(with: resolver, try Self.request(), cancellation: cancellation)
        try #require(waitUntil { fake.lines(of: "pid") != nil && fake.lines(of: "child") != nil })
        let pid = try #require(fake.lines(of: "pid")?.first.flatMap { Int32($0) })
        let child = try #require(fake.lines(of: "child")?.first.flatMap { Int32($0) })
        defer { kill(child, SIGKILL) }

        cancellation.cancel()

        #expect(!FakeSSH.isRunning(pid))
        #expect(FakeSSH.waitForEnd(of: child, seconds: 5))
        let ended = try #require(result.wait(until: Date().addingTimeInterval(10)))
        #expect(Self.error(of: ended) as? ResolveError == .cancelled)
    }

    @Test("Launches nothing once the connection has been given up")
    func launchesNothingOnceGivenUp() throws {
        let fake = try FakeResolver()
        defer { fake.remove() }
        let cancellation = ConnectionCancellation()
        cancellation.cancel()

        let error = Self.error(of: try Self.resolve(with: SSHResolver(sshURL: fake.url, environment: Self.environment), try Self.request(), cancellation: cancellation))

        #expect(error as? ResolveError == .cancelled)
        #expect(fake.calls == 0)
    }

    @Test("Passes on the error of an ssh that cannot be launched")
    func passesOnLaunchFailure() throws {
        let fake = try FakeResolver()
        fake.remove()

        let error = Self.error(of: try Self.resolve(with: SSHResolver(sshURL: fake.url, environment: Self.environment), try Self.request()))

        #expect(error is CocoaError)
    }

    // MARK: - With the real ssh

    // What the real ssh -G says for the arguments, with no configuration read but the one given.
    private static func settings(_ arguments: [String]) throws -> [String] {
        let outcome = try Launched(SSHCommand.executableURL, ["-G"] + arguments, environment: environment).finish()
        try #require(outcome.status == 0, "ssh -G failed: \(String(decoding: outcome.errors, as: UTF8.self))")
        return outcome.text.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    private static func listed(_ lines: [String]) -> [String] {
        lines.filter { line in BoundOptions.keys.contains(String(line.prefix { $0 != " " })) }
    }

    private static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("resolver-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    @Test("Binds a usual configuration so that the real ssh, reading none, gets the same options")
    func bindsUsualConfiguration() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = folder.appendingPathComponent("config")
        try Data("""
            Host typical
              HostName 127.0.0.1
              User someone
              Port 2222
              IdentityFile "\(folder.path)/keys dir/id with space"
              IdentityFile \(folder.path)/id_%h
              IdentitiesOnly yes
              CertificateFile \(folder.path)/id-cert.pub
              IdentityAgent \(folder.path)/agent.sock
              Ciphers +aes128-cbc
              KexAlgorithms curve25519-sha256,ecdh-sha2-nistp256
              HostKeyAlgorithms +ssh-rsa
              PubkeyAcceptedAlgorithms +ssh-rsa
              CASignatureAlgorithms ssh-ed25519
              MACs hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com
              Compression yes
              ConnectTimeout 7
              ConnectionAttempts 2
              AddressFamily inet
              PreferredAuthentications publickey,password
              PubkeyAuthentication unbound
              PasswordAuthentication no
              KbdInteractiveAuthentication no
              NumberOfPasswordPrompts 2
              ServerAliveInterval 99
              HostKeyAlias other

            """.utf8).write(to: config)
        let resolver = SSHResolver(configFile: config.path, environment: Self.environment)
        let knownHosts = KnownHostsFiles(user: [folder.appendingPathComponent("known_hosts").path], global: ["/dev/null"])

        let resolved = try Self.resolve(with: resolver, try Self.request("typical")).get()
        let bound = Self.listed(try Self.settings(SSHCommand.arguments(for: resolved, knownHosts: knownHosts, askpassURL: Self.helper)))
        let direct = Self.listed(try Self.settings(["-F", config.path, "--", "typical"]))

        #expect(bound == direct)
        #expect(direct.count >= 22)
        #expect(resolved.unapplied == ["hostkeyalias", "serveraliveinterval"])
        #expect(resolved.options.contains(BoundOption(key: "hostkeyalgorithms", value: "+ssh-rsa")))
    }

    @Test("Binds only the algorithms macOS sets, and names nothing, for a person without a configuration of their own")
    func bindsSystemConfiguration() throws {
        let resolver = SSHResolver(configFile: "/etc/ssh/ssh_config", environment: Self.environment)

        let resolved = try Self.resolve(with: resolver, try Self.request("127.0.0.1")).get()

        let algorithms: Set = ["ciphers", "macs", "kexalgorithms", "hostkeyalgorithms", "pubkeyacceptedalgorithms", "casignaturealgorithms"]
        #expect(resolved.options.allSatisfy { algorithms.contains($0.key) })
        #expect(resolved.unapplied.isEmpty)
        #expect(resolved.jump == nil)
        #expect(!resolved.differs(from: try ConnectionTarget(parsing: "127.0.0.1")))
        let knownHosts = KnownHostsFiles(user: ["/dev/null"], global: ["/dev/null"])
        #expect(Self.listed(try Self.settings(SSHCommand.arguments(for: resolved, knownHosts: knownHosts, askpassURL: Self.helper)))
            == Self.listed(try Self.settings(["-F", "/etc/ssh/ssh_config", "--", "127.0.0.1"])))
    }

    @Test("Gives up a real ssh -G waiting for the command of a Match exec, and leaves the command no time to go on")
    func givesUpMatchExec() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sleeper = folder.appendingPathComponent("sleeper")
        try Data("#!/bin/sh\necho $$ > \(FakeSSH.quoted(folder.appendingPathComponent("pid").path))\nexec /bin/sleep 30\n".utf8)
            .write(to: sleeper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sleeper.path)
        let config = folder.appendingPathComponent("config")
        try Data("Match exec \"\(sleeper.path)\"\n  Port 2222\n".utf8).write(to: config)
        let resolver = SSHResolver(configFile: config.path, environment: Self.environment)
        let cancellation = ConnectionCancellation()
        let result = Self.start(with: resolver, try Self.request("127.0.0.1"), cancellation: cancellation)
        let pidFile = folder.appendingPathComponent("pid")
        try #require(waitUntil { (try? String(contentsOf: pidFile, encoding: .utf8))?.hasSuffix("\n") == true })
        let pid = try #require(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(pid, SIGKILL) }

        cancellation.cancel()

        #expect(FakeSSH.waitForEnd(of: pid, seconds: 5))
        let ended = try #require(result.wait(until: Date().addingTimeInterval(10)))
        #expect(Self.error(of: ended) as? ResolveError == .cancelled)
    }
}
