// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Darwin

// ssh runs this program in one of three ways, and which one it is comes from the shape of the call, never from a text:
//
// - With one argument, the question of ssh, when it needs something from the person. The question may carry what
//   the server wrote, whatever it says. It goes to the application, which is the one that asks, and the answer is
//   written to the output. Nothing is read from the input, which is the SFTP stream.
// - As its known hosts command, with `--role hostkey`, the name of the server, the type of its key and its
//   fingerprint. They go to the application, and nothing is written: ssh would read it as known keys.
// - As the command of a jump, with `--role jump` alone. The application says what to become, the ssh of the jump,
//   and this program becomes it: same process, with the input and the output ssh gave it.
//
// Any other shape fails at once, talking to nobody. On any failure nothing is written, and the status says it.
//
// ssh takes a helper that fails at a question that takes text for an empty answer: at a
// password question it would send an empty password to the server. So when there is no
// answer to give, because the application is gone, does not listen to this process, cancels
// or its answer cannot be written, ssh is ended before this program fails. As the known hosts
// command or the command of a jump, a failure ends ssh by itself.

func bytes(_ text: UnsafePointer<CChar>) -> [UInt8] {
    // As bytes: ssh passes on what the server sent, which may not be valid text.
    UnsafeBufferPointer(start: text, count: strlen(text)).map { UInt8(bitPattern: $0) }
}

var arguments: [[UInt8]] = []
for index in stride(from: 1, to: Int(CommandLine.argc), by: 1) {
    guard let argument = CommandLine.unsafeArgv[index] else {
        exit(1)
    }
    arguments.append(bytes(argument))
}

// Nobody is ended here: the ssh of the application always has the variable, so without it
// this was run by somebody else, who is left alone.
guard let socketVariable = getenv(SSHCommand.askpassSocketVariable) else {
    exit(1)
}
let socketPath = String(cString: socketVariable)
let hint = getenv("SSH_ASKPASS_PROMPT").map { bytes($0) } ?? []

// Fails without an answer, after ending ssh if it would take the failure for one.
func failUnanswered() -> Never {
    if AskpassClient.failureIsTakenAsAnswer(hint: hint) {
        AskpassClient.endAsker()
    }
    exit(1)
}

// Hands the question to the application and writes its answer, if it gives one.
func answer(_ question: [UInt8]) -> Never {
    let reply: [UInt8]?
    do {
        reply = try AskpassClient.ask(prompt: question, hint: hint, socketPath: socketPath)
    } catch {
        failUnanswered()
    }
    // The application ends the ssh it launched before it cancels; through a jump, the one that ran this program may be
    // the ssh of the jump, which is ended here if it is still there.
    guard let answer = reply else {
        failUnanswered()
    }

    // ssh takes what comes before the end of the line as the answer.
    let line = answer + [UInt8(ascii: "\n")]
    var written = 0
    while written < line.count {
        let result = line.withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress! + written, $0.count - written) }
        if result > 0 {
            written += result
        } else if result == 0 || errno != EINTR {
            failUnanswered()
        }
    }
    exit(0)
}

// Tells the application the key of the server, and succeeds only if it took it.
func tellHostKey(host: [UInt8], type: [UInt8], fingerprint: [UInt8]) -> Never {
    let taken = (try? AskpassClient.tellHostKey(host: host, type: type, fingerprint: fingerprint, socketPath: socketPath)) ?? false
    exit(taken ? 0 : 1)
}

// Becomes what the application says, with exactly its arguments and its environment, and no shell in between.
func becomeJump() -> Never {
    // Nothing to become, or no application: ssh ends when the command of its jump fails.
    guard let command = try? AskpassClient.jumpCommand(socketPath: socketPath) else {
        exit(1)
    }
    // Strings of C, each ended by a zero: the application sends none with a zero inside.
    func strings(_ list: [[UInt8]]) -> [UnsafeMutablePointer<CChar>?] {
        list.map { bytes in
            let string = UnsafeMutablePointer<CChar>.allocate(capacity: bytes.count + 1)
            for (index, byte) in bytes.enumerated() {
                string[index] = CChar(bitPattern: byte)
            }
            string[bytes.count] = 0
            return string
        } + [nil]
    }
    let program = strings([command.program])
    execve(program[0]!, strings([command.program] + command.arguments), strings(command.environment))
    exit(1)
}

let hostKeyCall = [SSHCommand.roleOption, SSHCommand.hostKeyRole].map { Array($0.utf8) }
let jumpCall = [SSHCommand.roleOption, SSHCommand.jumpRole].map { Array($0.utf8) }
if arguments.count == 1 {
    answer(arguments[0])
} else if arguments.count == 5, Array(arguments.prefix(2)) == hostKeyCall {
    tellHostKey(host: arguments[2], type: arguments[3], fingerprint: arguments[4])
} else if arguments == jumpCall {
    becomeJump()
}
exit(1)
