// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("sftp-probe program", .timeLimit(.minutes(1)), .onOwnThreads)
struct ProbeTests {
    // A target that cannot leave this Mac and that nothing listens at: were a test ever
    // to launch the real ssh by mistake, it would reach no server.
    private static let target = "root@127.0.0.1:1"
    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"

    // The question as OpenSSH asks it about a server at a port of its own.
    private static let hostKeyQuestion = [
        "The authenticity of host '[127.0.0.1]:1 ([127.0.0.1]:1)' can't be established.",
        "ED25519 key fingerprint is: \(fingerprint)",
        "This key is not known by any other names.",
        "Are you sure you want to continue connecting (yes/no/[fingerprint])? ",
    ].joined(separator: "\n")

    private static let passwordQuestion = "Password for root@127.0.0.1: "
    private static let askPassword = "ask \(FakeSSH.quoted("root@127.0.0.1's password: "))"

    // A server that greets and then answers nothing more, behind an ssh that stays when
    // nobody is left to talk to it.
    private static let greetAndStay = #"head -c 9 > /dev/null; printf '\000\000\000\005\002\000\000\000\003'; exec sleep 30"#

    // What ssh does about a server it does not know: it goes on only if it is answered
    // with the fingerprint of the key it has in front.
    private static let askHostKey = """
        ask \(FakeSSH.quoted(hostKeyQuestion))
        [ "$answer" = \(FakeSSH.quoted(fingerprint)) ] || fail "Host key verification failed."
        """

    private struct Outcome {
        var status: Int32
        var output: [UInt8]
        var errors: String

        var lines: [Substring] {
            String(decoding: output, as: UTF8.self).split(separator: "\n")
        }
    }

    private func probe() throws -> URL {
        try builtProduct("sftp-probe")
    }

    private func run(_ executable: URL, _ arguments: [String]) throws -> Outcome {
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        endIfStuck(process)

        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Outcome(
            status: process.terminationStatus,
            output: Array(outputData),
            errors: String(decoding: errorData, as: UTF8.self)
        )
    }

    // Runs the program against a script in the place of ssh, with the test in the place of the person.
    private func connect(
        using fake: FakeSSH,
        to target: String = Self.target,
        path: String? = nil,
        terminal: Bool = true
    ) throws -> TerminalRun {
        let arguments = ["--ssh-program", fake.url.path, "--known-hosts", fake.knownHosts.user[0], "--ssh", target] + (path.map { [$0] } ?? [])
        return try TerminalRun(probe(), arguments, terminal: terminal)
    }

    // Runs the program under a shell that outlives it, so that the terminal stays to be
    // looked at once the program is gone. The shell says how the program ended, waits for a
    // line and says what it read: whatever the program left typed in the terminal is in it.
    private func connectUnderShell(using fake: FakeSSH) throws -> TerminalRun {
        let script = #"trap : INT TERM HUP QUIT; "$0" "$@"; echo "ended:$?"; read line; echo "left:$line""#
        let arguments = ["-c", script, try probe().path, "--ssh-program", fake.url.path, "--known-hosts", fake.knownHosts.user[0], "--ssh", Self.target]
        return try TerminalRun(URL(fileURLWithPath: "/bin/sh"), arguments)
    }

    // Tells whether the folder the program made for the askpass socket of this ssh is still there.
    private func leftSocketFolder(for fake: FakeSSH) throws -> Bool {
        let name = "SFTP_ASKPASS_SOCKET="
        let line = try #require(fake.environment?.first { $0.hasPrefix(name) })
        let folder = URL(fileURLWithPath: String(line.dropFirst(name.count))).deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: folder.path)
    }

    private func text(_ transcript: [UInt8]) -> String {
        String(decoding: transcript, as: UTF8.self)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sftp-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    @Test("Lists a directory and exits with success")
    func listsDirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.txt")
        try Data("hola\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)

        let outcome = try run(probe(), [directory.path])

        #expect(outcome.status == 0)
        #expect(outcome.lines.contains(Substring("100640" + String(repeating: " ", count: 12) + "5 notes.txt")))
        #expect(outcome.lines.last == "1 entries")
    }

    @Test("Prints a hostile file name as symbols, with no escape byte in what it writes")
    func printsHostileNameSafely() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("evil\u{1B}[31mred\nsecond-line"))

        let outcome = try run(probe(), [directory.path])

        #expect(outcome.status == 0)
        #expect(!outcome.output.contains(0x1B))
        #expect(outcome.lines.contains { $0.hasSuffix(" evil\u{241B}[31mred\u{240A}second-line") })
        #expect(outcome.lines.last == "1 entries")
    }

    @Test("Reports a missing directory on standard error and exits with failure")
    func reportsMissingDirectory() throws {
        let outcome = try run(probe(), ["/nonexistent-\(UUID().uuidString)"])

        #expect(outcome.status == 1)
        #expect(outcome.errors.contains("status 2"))
    }

    @Test("Refuses more than one path")
    func refusesExtraArguments() throws {
        let outcome = try run(probe(), ["/tmp", "/var"])

        #expect(outcome.status == 2)
        #expect(outcome.errors.contains("usage"))
        #expect(outcome.output.isEmpty)
    }

    @Test("Exits with failure, not with a crash, when it has nowhere to write the error")
    func survivesClosedStandardError() throws {
        let shell = URL(fileURLWithPath: "/bin/sh")

        let outcome = try run(shell, ["-c", #""$0" /nonexistent-directory 2>&-"#, probe().path])

        #expect(outcome.status == 1)
    }

    @Test("Refuses --ssh without a target")
    func refusesMissingTarget() throws {
        let outcome = try run(probe(), ["--ssh"])

        #expect(outcome.status == 2)
        #expect(outcome.errors.contains("usage: sftp-probe [path]"))
        #expect(outcome.errors.contains("--ssh [user@]host[:port] [path]"))
        #expect(outcome.output.isEmpty)
    }

    @Test("Refuses a target that would be read as an option, and launches nothing")
    func refusesOptionAsTarget() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }

        let (exit, transcript) = try connect(using: fake, to: "-oProxyCommand=x", terminal: false).finish()

        #expect(exit == .exited(2))
        #expect(text(transcript) == "sftp-probe: invalid target: invalidHost\n")
        #expect(fake.arguments == nil)
    }

    @Test("Asks about a new server and for the password, then lists the folder")
    func asksThenLists() throws {
        let fake = try FakeSSH("\(Self.askHostKey); \(Self.askPassword); serve")
        defer { fake.remove() }
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hola\n".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        let run = try connect(using: fake, path: directory.path)

        #expect(run.waitFor("Trust this server? [y/N] "))
        run.type("y\n")
        #expect(run.waitFor(Self.passwordQuestion))
        run.type("s3cret\n")
        let (exit, transcript) = run.finish()

        let written = text(transcript)
        #expect(exit == .exited(0))
        #expect(written.hasPrefix("""
            New server: [127.0.0.1]:1\r
            ED25519 fingerprint: \(Self.fingerprint)\r
            This key is not known by any other names.\r
            Trust this server? [y/N] y\r
            \(Self.passwordQuestion)\r
            server: SFTP version 3
            """))
        #expect(written.contains(" notes.txt\r\n1 entries\r\n"))
        #expect(!written.contains("s3cret"))
        #expect(fake.answers == ["0:\(Self.fingerprint)", "0:s3cret"])
        let resolved = ResolvedHost(
            account: try ServerAccount(user: "root", host: "127.0.0.1", port: 1),
            options: [], jump: nil, unapplied: [], configurationChoseAccount: false
        )
        // sftp-probe finds its helper next to itself, following links.
        let helper = try builtProduct("sftp-askpass").resolvingSymlinksInPath()
        #expect(fake.arguments == SSHCommand.arguments(for: resolved, knownHosts: fake.knownHosts, askpassURL: helper))
    }

    @Test("Asks at the terminal and lists to its output, when they are not the same")
    func asksAtTerminalAndListsToOutput() throws {
        let fake = try FakeSSH("\(Self.askPassword); echo warned >&2; serve")
        defer { fake.remove() }
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("output")
        let errors = directory.appendingPathComponent("errors")
        let script = #""$0" "$@" > "$OUTPUT" 2> "$ERRORS""#
            .replacingOccurrences(of: "$OUTPUT", with: output.path)
            .replacingOccurrences(of: "$ERRORS", with: errors.path)
        let arguments = ["-c", script, try probe().path, "--ssh-program", fake.url.path, "--known-hosts", fake.knownHosts.user[0], "--ssh", Self.target, "/tmp"]
        let run = try TerminalRun(URL(fileURLWithPath: "/bin/sh"), arguments)

        #expect(run.waitFor(Self.passwordQuestion))
        run.type("s3cret\n")
        let (exit, transcript) = run.finish()

        #expect(exit == .exited(0))
        #expect(text(transcript) == "\(Self.passwordQuestion)\r\n")
        #expect(try String(contentsOf: output, encoding: .utf8).contains("directory: /private/tmp\n"))
        #expect(try String(contentsOf: errors, encoding: .utf8) == "ssh: warned\n")
    }

    @Test("Does not trust a server unless the answer is yes")
    func doesNotTrustByDefault() throws {
        let fake = try FakeSSH("\(Self.askHostKey); serve")
        defer { fake.remove() }
        let run = try connect(using: fake)

        #expect(run.waitFor("Trust this server? [y/N] "))
        run.type("\n")
        let (exit, transcript) = run.finish()

        let written = text(transcript)
        #expect(exit == .exited(1))
        #expect(written.contains("ssh: Host key verification failed.\r\n"))
        #expect(written.hasSuffix("sftp-probe: the server was not trusted; no password or key was offered to it\r\n"))
        #expect(!written.contains("entries"))
        #expect(fake.answers == ["0:no"])
    }

    @Test("Cancels at the end of input, and sends nothing")
    func cancelsAtEndOfInput() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let run = try connect(using: fake)

        #expect(run.waitFor(Self.passwordQuestion))
        run.type([0x04])
        let (exit, transcript) = run.finish()

        #expect(exit == .exited(1))
        #expect(text(transcript) == "\(Self.passwordQuestion)\r\nsftp-probe: cancelled\r\n")
        #expect(fake.answers == nil)
    }

    @Test("Says that a password is being asked again")
    func saysPasswordIsAskedAgain() throws {
        let fake = try FakeSSH("\(Self.askPassword); \(Self.askPassword); serve")
        defer { fake.remove() }
        let run = try connect(using: fake, path: "/tmp")

        #expect(run.waitFor(Self.passwordQuestion))
        run.type("one\n")
        #expect(run.waitFor("Not accepted, try again.\r\n\(Self.passwordQuestion)"))
        run.type("two\n")
        let (exit, transcript) = run.finish()

        #expect(exit == .exited(0))
        #expect(text(transcript).hasPrefix("\(Self.passwordQuestion)\r\nNot accepted, try again.\r\n\(Self.passwordQuestion)\r\nserver: "))
        #expect(fake.answers == ["0:one", "0:two"])
    }

    @Test("Cancels every question when there is no terminal, and trusts no server", arguments: [
        askHostKey,
        askPassword,
        #"ask "Enter passphrase for key '/k': ""#,
        #"ask "(root@h) Code: ""#,
        #"ask "Enter PIN for ED25519-SK key /k: ""#,
        #"ask "Allow use of key /k?" confirm"#,
    ])
    func cancelsWithoutTerminal(question: String) throws {
        let fake = try FakeSSH("\(question); serve")
        defer { fake.remove() }

        let (exit, transcript) = try connect(using: fake, terminal: false).finish()

        #expect(exit == .exited(1))
        #expect(text(transcript) == "sftp-probe: cancelled\n")
        #expect(fake.answers == nil)
    }

    @Test("Shows a notice of ssh even when there is no terminal, and goes on")
    func showsNoticeWithoutTerminal() throws {
        let fake = try FakeSSH(#"ask "$(printf 'Confirm user presence\nfor key \033[1mED25519-SK')" none; serve"#)
        defer { fake.remove() }

        let (exit, transcript) = try connect(using: fake, path: "/tmp", terminal: false).finish()

        let written = text(transcript)
        #expect(exit == .exited(0))
        #expect(written.contains("ssh: Confirm user presence\nssh: for key \u{241B}[1mED25519-SK\n"))
        #expect(written.contains("directory: /private/tmp\n"))
        #expect(!transcript.contains(0x1B))
        #expect(fake.answers == ["0:"])
    }

    @Test("Shows a question from the server as such, with its controls made visible, and hides the answer")
    func showsServerQuestion() throws {
        let fake = try FakeSSH(#"ask "$(printf '(root@h) \033[2JCode: ')"; serve"#)
        defer { fake.remove() }
        let run = try connect(using: fake, path: "/tmp")

        #expect(run.waitFor("The server asks:\r\n\u{241B}[2JCode: \r\nAnswer for the server: "))
        run.type("123456\n")
        let (exit, transcript) = run.finish()

        #expect(exit == .exited(0))
        #expect(!transcript.contains(0x1B))
        #expect(!text(transcript).contains("123456"))
        #expect(fake.answers == ["0:123456"])
    }

    @Test("Prints what ssh writes with its controls made visible")
    func printsSSHLinesSafely() throws {
        let fake = try FakeSSH(#"printf 'bad\033[31m\n' >&2; serve"#)
        defer { fake.remove() }

        let (exit, transcript) = try connect(using: fake, path: "/tmp", terminal: false).finish()

        #expect(exit == .exited(0))
        #expect(text(transcript).contains("ssh: bad\u{241B}[31m\n"))
        #expect(!transcript.contains(0x1B))
    }

    @Test("Explains that the real ssh could not reach the server")
    func explainsUnreachableServer() throws {
        // The real ssh, with no configuration of the person, and known hosts of the test.
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ssh = directory.appendingPathComponent("ssh")
        try Data("#!/bin/sh\nexec /usr/bin/ssh -F none \"$@\"\n".utf8).write(to: ssh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        let knownHosts = directory.appendingPathComponent("known_hosts").path
        let run = try TerminalRun(
            probe(),
            ["--ssh-program", ssh.path, "--known-hosts", knownHosts, "--ssh", "127.0.0.1:1"],
            terminal: false
        )

        let (exit, transcript) = run.finish()

        let written = text(transcript)
        #expect(exit == .exited(1))
        #expect(written.contains("ssh: ssh: connect to host 127.0.0.1 port 1: Connection refused\n"))
        #expect(written.hasSuffix("sftp-probe: could not reach the server\n"))
    }

    @Test("Explains a server that does not speak SFTP")
    func explainsServerThatIsNotSFTP() throws {
        let fake = try FakeSSH("echo hello; serve")
        defer { fake.remove() }

        let (exit, transcript) = try connect(using: fake, terminal: false).finish()

        #expect(exit == .exited(1))
        #expect(text(transcript) == "sftp-probe: the server answered something that is not SFTP; a login script that prints text does this\n")
    }

    @Test("Reports a folder the server does not have, and exits with failure")
    func reportsMissingRemoteFolder() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }

        let (exit, transcript) = try connect(using: fake, path: "/nonexistent-\(UUID().uuidString)", terminal: false).finish()

        #expect(exit == .exited(1))
        #expect(text(transcript).contains("sftp-probe: the server refused the request (status 2)"))
    }

    @Test("Launches nothing when its helper is not next to it")
    func launchesNothingWithoutHelper() throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let alone = directory.appendingPathComponent("sftp-probe")
        try FileManager.default.copyItem(at: probe(), to: alone)

        let arguments = ["--ssh-program", fake.url.path, "--known-hosts", fake.knownHosts.user[0], "--ssh", Self.target]
        let (exit, transcript) = try TerminalRun(alone, arguments, terminal: false).finish()

        #expect(exit == .exited(1))
        #expect(text(transcript) == "sftp-probe: sftp-askpass was not found next to sftp-probe\n")
        #expect(fake.arguments == nil)
    }

    @Test("Finds its helper when it is run through a link in another folder")
    func findsHelperThroughLink() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("probe-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: probe())

        let arguments = ["--ssh-program", fake.url.path, "--known-hosts", fake.knownHosts.user[0], "--ssh", Self.target]
        let (exit, transcript) = try TerminalRun(link, arguments, terminal: false).finish()

        #expect(exit == .exited(1))
        #expect(text(transcript) == "sftp-probe: cancelled\n")
    }

    @Test("Ends ssh before it ends itself when Ctrl-C is typed at a password, and shows typing again")
    func endsSSHOnControlC() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let run = try connectUnderShell(using: fake)
        defer { _ = run.finish(seconds: 0) }

        try #require(run.waitFor(Self.passwordQuestion))
        let pid = try #require(fake.waitForStart())
        let showedTypingAtQuestion = run.showsTyping
        run.type([0x03])
        let ended = run.waitFor("ended:")

        #expect(ended)
        #expect(showedTypingAtQuestion == false)
        #expect(run.showsTyping == true)
        #expect(FakeSSH.waitForEnd(of: pid))
        #expect(fake.answers == nil)
        run.type("\n")
        let (exit, transcript) = run.finish()
        #expect(exit == .exited(0))
        #expect(text(transcript) == "\(Self.passwordQuestion)\r\nended:\(128 + SIGINT)\r\n\r\nleft:\r\n")
        #expect(try !leftSocketFolder(for: fake))
    }

    @Test("Ends ssh before it ends itself when it is told to end at a password", arguments: [SIGTERM, SIGHUP, SIGQUIT])
    func endsSSHOnSignal(signal: Int32) throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let run = try connectUnderShell(using: fake)
        defer { _ = run.finish(seconds: 0) }

        try #require(run.waitFor(Self.passwordQuestion))
        let pid = try #require(fake.waitForStart())
        run.signal(signal)
        let ended = run.waitFor("ended:\(128 + signal)\r\n")

        #expect(ended)
        #expect(run.showsTyping == true)
        #expect(FakeSSH.waitForEnd(of: pid))
        #expect(fake.answers == nil)
        #expect(try !leftSocketFolder(for: fake))
    }

    @Test("Keeps typing hidden until ssh is gone, when it is told to end and ssh will not end when asked to")
    func keepsTypingHiddenUntilSSHIsGone() throws {
        let fake = try FakeSSH("trap '' TERM; \(Self.askPassword); serve")
        defer { fake.remove() }
        let run = try connectUnderShell(using: fake)
        defer { _ = run.finish(seconds: 0) }

        try #require(run.waitFor(Self.passwordQuestion))
        let pid = try #require(fake.waitForStart())
        run.signal(SIGTERM)
        // ssh is given two seconds before it is killed: this looks in the middle of them.
        usleep(500_000)
        let showedTypingMeanwhile = run.showsTyping
        let wasRunningMeanwhile = FakeSSH.isRunning(pid)
        let ended = run.waitFor("ended:\(128 + SIGTERM)\r\n")

        #expect(showedTypingMeanwhile == false)
        #expect(wasRunningMeanwhile)
        #expect(ended)
        #expect(run.showsTyping == true)
        #expect(FakeSSH.waitForEnd(of: pid))
        #expect(fake.answers == nil)
    }

    @Test("Ends at once the ssh it launched when it is told to end while connecting")
    func endsSSHAtOnceWhileConnecting() throws {
        // The signal may come before the child is known: then there is nothing to end, and nothing is written.
        let fake = try FakeSSH(#"trap 'kill $child 2>/dev/null; echo asked > "$here/asked"; exit 143' TERM; sleep 30 & child=$!; wait"#)
        defer { fake.remove() }
        let run = try connect(using: fake, terminal: false)

        let pid = try #require(fake.waitForStart())
        run.signal(SIGTERM)
        let (exit, transcript) = run.finish()

        // The signal ends the program, unless the program is quicker to notice that ssh is gone.
        #expect(exit == .signaled(SIGTERM) || exit == .exited(1))
        #expect(["", "sftp-probe: cancelled\n"].contains(text(transcript)))
        #expect(FakeSSH.waitForEnd(of: pid))
        #expect(fake.lines(of: "asked") == ["asked"])
        #expect(try !leftSocketFolder(for: fake))
    }

    @Test("Leaves nothing of a password that was being typed for the shell to read, when ssh ends at the question")
    func leavesNoHalfTypedPassword() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let run = try connectUnderShell(using: fake)
        defer { _ = run.finish(seconds: 0) }

        try #require(run.waitFor(Self.passwordQuestion))
        let pid = try #require(fake.waitForStart())
        run.type("hunter2")
        kill(pid, SIGKILL)
        try #require(run.waitFor("ended:1\r\n"))
        run.type("\n")
        let (_, transcript) = run.finish()

        #expect(text(transcript).hasSuffix("ended:1\r\n\r\nleft:\r\n"))
        #expect(!text(transcript).contains("hunter2"))
    }

    @Test("Ends the ssh of an established connection before it ends itself when it is told to end", arguments: [SIGINT, SIGTERM])
    func endsSSHOfEstablishedConnection(signal: Int32) throws {
        let fake = try FakeSSH(Self.greetAndStay)
        defer { fake.remove() }
        let run = try connect(using: fake)
        defer { _ = run.finish(seconds: 0) }

        try #require(run.waitFor("server: SFTP version 3"))
        let pid = try #require(fake.waitForStart())
        run.signal(signal)
        let (exit, _) = run.finish()

        // The signal ends the program, unless the program is quicker to notice that ssh is gone.
        #expect(exit == .signaled(signal) || exit == .exited(1))
        #expect(FakeSSH.waitForEnd(of: pid, seconds: 3))
    }

    @Test("Does not end by itself while the ssh it was told to end is still there")
    func waitsForSSHThatLingers() throws {
        // An ssh that, told to end, stops talking at once and takes a second to be gone.
        let fake = try FakeSSH(#"""
            trap 'exec 1>&-; kill $child; sleep 1; exit 143' TERM
            head -c 9 > /dev/null
            printf '\000\000\000\005\002\000\000\000\003'
            sleep 30 > /dev/null & child=$!
            wait
            """#)
        defer { fake.remove() }
        let run = try connect(using: fake)
        defer { _ = run.finish(seconds: 0) }

        try #require(run.waitFor("server: SFTP version 3"))
        let pid = try #require(fake.waitForStart())
        run.signal(SIGTERM)
        let (exit, _) = run.finish()
        let wasRunning = FakeSSH.isRunning(pid)

        #expect(exit == .signaled(SIGTERM) || exit == .exited(1))
        #expect(!wasRunning)
        #expect(try !leftSocketFolder(for: fake))
    }

    @Test("Ends ssh before it ends itself when nobody reads what it lists any more")
    func endsSSHWhenOutputIsClosed() throws {
        // An ssh that lists, a little late so that the reader is gone by then, and that
        // stays when nobody is left to talk to it.
        let fake = try FakeSSH("sleep 0.3; /usr/libexec/sftp-server; exec sleep 30")
        defer { fake.remove() }
        let script = #""$0" "$@" | true; echo "ended:${PIPESTATUS[0]}""#
        let arguments = ["-c", script, try probe().path, "--ssh-program", fake.url.path, "--known-hosts", fake.knownHosts.user[0], "--ssh", Self.target, "/usr/bin"]
        let run = try TerminalRun(URL(fileURLWithPath: "/bin/sh"), arguments, terminal: false)

        let (exit, transcript) = run.finish()
        let pid = try #require(fake.waitForStart())

        #expect(exit == .exited(0))
        // The signal ends the program, unless the program is quicker to end by itself.
        #expect(["ended:\(128 + SIGPIPE)\n", "ended:0\n"].contains(text(transcript)))
        #expect(FakeSSH.waitForEnd(of: pid, seconds: 3))
    }

    @Test("Shows typing again when ssh ends with a password question still open")
    func showsTypingWhenSSHEndsAtQuestion() throws {
        let fake = try FakeSSH("\(Self.askPassword); serve")
        defer { fake.remove() }
        let run = try connectUnderShell(using: fake)
        defer { _ = run.finish(seconds: 0) }

        try #require(run.waitFor(Self.passwordQuestion))
        let pid = try #require(fake.waitForStart())
        let showedTypingAtQuestion = run.showsTyping
        kill(pid, SIGKILL)
        let ended = run.waitFor("ended:1\r\n")

        #expect(showedTypingAtQuestion == false)
        #expect(ended)
        #expect(run.showsTyping == true)
        run.type("\n")
        let (_, transcript) = run.finish()
        #expect(text(transcript).hasPrefix("\(Self.passwordQuestion)\r\nsftp-probe: ssh failed (signal 9)\r\nended:1\r\n"))
    }
}
