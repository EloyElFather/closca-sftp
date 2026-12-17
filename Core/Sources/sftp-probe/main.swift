// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Prints what the server answers about a folder: its extensions, the real path and each entry.
func list(_ path: String, in session: SFTPSession) throws {
    print("server: SFTP version \(SFTPSession.protocolVersion), \(session.extensions.count) extensions")
    for pair in session.extensions {
        print("  \(String(displaying: pair.name)) = \(String(displaying: pair.data))")
    }

    let directory = try session.realPath(Array(path.utf8))
    print("directory: \(String(displaying: directory))")

    var count = 0
    try session.listDirectory(directory) { batch in
        for entry in batch {
            let mode = entry.attributes.permissions.map { String($0, radix: 8) } ?? "-"
            let size = entry.attributes.size.map { String($0) } ?? "-"
            print("\(padded(mode, to: 6)) \(padded(size, to: 12)) \(String(displaying: entry.name.bytes))")
        }
        count += batch.count
    }
    print("\(count) entries")
}

/// Lists a folder of this Mac through its own SFTP server.
func listLocal(path: String) throws {
    let server = URL(fileURLWithPath: "/usr/libexec/sftp-server")
    let session = try SFTPSession(transport: ProcessTransport(executableURL: server))
    defer { session.close() }
    try list(path, in: session)
}

/// Lists a folder of a server through `ssh`, asking at the terminal whatever `ssh` asks, and ends the program.
func listRemote(target: ConnectionTarget, path: String, sshProgram: String?, knownHosts: String?) -> Never {
    let terminal = TerminalPrompter()
    let cancellation = ConnectionCancellation()
    let interruption = Interruption {
        // First ssh: left with a question and nobody to answer it, it would take that
        // for an empty answer and send it to the server. Then the terminal: a question
        // that is still open when the program ends would leave it hiding what is typed.
        cancellation.cancel()
        terminal?.close()
    }
    let connector = SSHConnector(
        askpassURL: helperURL(),
        sshURL: sshProgram.map { URL(fileURLWithPath: $0) } ?? SSHCommand.executableURL,
        knownHosts: knownHosts.map { KnownHostsFiles(user: [$0], global: ["/dev/null"]) } ?? .standard,
        onPrompt: { answer($0, at: terminal) },
        onErrorLine: { complain("ssh: \(String(displaying: $0))") }
    )
    do {
        let session = try connector.connect(to: ConnectionRequest(target: target), cancellation: cancellation)
        defer { session.close() }
        try list(path, in: session)
    } catch {
        interruption.leave(1, saying: "sftp-probe: \(describe(error))")
    }
    interruption.leave(0)
}

/// Returns where the askpass helper is: the build leaves it in the same folder as this program.
func helperURL() -> URL {
    let program = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    return program.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("sftp-askpass")
}

/// Answers a question of `ssh` by asking the person at the terminal, or cancels if there is no terminal.
func answer(_ request: PromptRequest, at terminal: TerminalPrompter?) -> PromptReply {
    if case .notice(let text) = request.prompt {
        // A notice asks nothing, so it is shown even when there is nobody to ask.
        for line in String.lines(displaying: text) {
            complain("ssh: \(line)")
        }
        return .accept
    }
    guard let terminal, let screen = PromptScreen(for: request) else {
        return .cancel
    }
    terminal.show(screen.lines)
    return screen.reply(to: terminal.ask(screen.question, hidden: screen.input == .hiddenText))
}

/// Returns the text aligned to the right in a column of the given width.
func padded(_ text: String, to width: Int) -> String {
    String(repeating: " ", count: max(0, width - text.count)) + text
}

/// Returns a line that explains the error, with any text from the server made safe to print.
func describe(_ error: any Error) -> String {
    switch error {
    case let error as ConnectionError:
        explain(error)
    case let error as ConnectionTargetError:
        "invalid target: \(error)"
    case SFTPError.status(let code, let message):
        // As much of the message as fits in sight: the server chooses how long it is.
        "the server refused the request (status \(code.rawValue)): \(ClippedLines(displaying: message).lines.joined(separator: " "))"
    case SFTPError.invalidFileName(let name):
        "the server listed an unsafe file name: \(String(displaying: name))"
    case SFTPError.invalidPath(let path):
        "the server resolved the path to something that is not an absolute path: \(String(displaying: path))"
    default:
        "\(error)"
    }
}

/// Returns a line that says why there is no connection.
func explain(_ error: ConnectionError) -> String {
    switch error.reason {
    case .helperMissing:
        "sftp-askpass was not found next to sftp-probe"
    case .hostKeyRejected:
        "the server was not trusted; no password or key was offered to it"
    case .cancelled:
        "cancelled"
    case .hostKeyNotAccepted:
        "ssh did not accept the fingerprint that was shown; the connection was closed"
    case .unsendableAnswer:
        "the answer cannot be given to ssh: it is longer than 1023 bytes or has a line break"
    case .helperNotTrusted:
        "the helper of this build is not the one expected; if it was just built again, connect again"
    case .hostKeyChanged:
        "the key of this server is not the one saved for it; the connection was refused"
    case .permissionDenied:
        "the server refused the login"
    case .noSFTPSubsystem:
        "the server does not offer SFTP"
    case .unreachable:
        "could not reach the server"
    case .notSFTP:
        "the server answered something that is not SFTP; a login script that prints text does this"
    case .connectionReset:
        "the server closed the connection; it may be refusing this address for a while after failed attempts"
    case .sshFailed:
        switch error.exit {
        case .exited(let status):
            "ssh failed (exit status \(status))"
        case .signaled(let signal):
            "ssh failed (signal \(signal))"
        case nil:
            "ssh failed and did not end in time"
        }
    case .configurationRejected(let reason):
        explain(reason)
    }
}

/// Returns a line that says why the configuration of `ssh` gave nothing to connect with.
func explain(_ reason: ResolveError) -> String {
    let notTried = "; the connection was not tried"
    switch reason {
    case .invalidValue(let option):
        return "the ssh configuration sets a value of \(option) that is not accepted" + notTried
    case .proxyCommand:
        return "the ssh configuration sets a ProxyCommand, which is not run" + notTried
    case .severalJumps:
        return "the connection needs more than one jump server, and only one is supported" + notTried
    case .jumpTooLong:
        return "what the ssh configuration gives the jump server makes its command too long for the helper" + notTried
    case .outputTooLarge:
        return "ssh -G wrote more than is read" + notTried
    case .outputMalformed:
        return "ssh -G wrote something that is not its output" + notTried
    case .sshFailed(let lines):
        // What ssh wrote last says which line of the configuration is wrong.
        guard let last = lines.last(where: { !$0.isEmpty }) else {
            return "the ssh configuration could not be read"
        }
        return "the ssh configuration could not be read: " + ClippedLines(displaying: last).lines.joined(separator: " ")
    case .cancelled:
        return "cancelled"
    }
}

/// Writes a line to standard error.
func complain(_ line: String) {
    // The version of `write` that does not throw raises an Objective-C exception when
    // standard error is closed, which would end the program with a crash instead of
    // the exit status. If the line cannot be written there is nowhere left to say so.
    try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
}

guard let command = Command(arguments: Array(CommandLine.arguments.dropFirst())) else {
    complain(Command.usage)
    exit(2)
}

switch command {
case .local(let path):
    do {
        try listLocal(path: path)
    } catch {
        complain("sftp-probe: \(describe(error))")
        exit(1)
    }
case .remote(let target, let path, let sshProgram, let knownHosts):
    do {
        listRemote(target: try ConnectionTarget(parsing: target), path: path, sshProgram: sshProgram, knownHosts: knownHosts)
    } catch {
        complain("sftp-probe: \(describe(error))")
        exit(2)
    }
}
