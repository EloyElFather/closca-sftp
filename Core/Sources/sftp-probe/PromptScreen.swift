// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// What the program shows for a question of `ssh`, and how it takes the answer.
struct PromptScreen: Equatable {
    /// What the person is asked to type.
    enum Input: Equatable, Sendable {
        /// A yes or a no, which can be seen while it is typed.
        case yesOrNo

        /// Text that is not shown while it is typed, because it may be a secret.
        case hiddenText
    }

    /// The lines shown before the question, already safe to print.
    let lines: [String]

    /// The question, which is answered on its same line.
    let question: String

    /// What the person is asked to type.
    let input: Input
}

extension PromptScreen {
    /// Creates what is shown for a question, or returns `nil` if the person is asked nothing for it.
    init?(for request: PromptRequest) {
        let again = request.attempt > 1 ? ["Not accepted, try again."] : []
        switch request.prompt {
        case .newHostKey(let hostKey):
            let server = hostKey.hostNamedOnce.map { ["New server: \(String(displaying: $0))"] } ?? []
            let key = "\(String(displaying: hostKey.keyType)) fingerprint: \(String(displaying: hostKey.fingerprint))"
            self.init(
                lines: server + [key] + hostKey.otherLines.map { String(displaying: $0) },
                question: "Trust this server? [y/N] ",
                input: .yesOrNo
            )
        case .password(let account):
            self.init(lines: again, question: "Password for \(String(displaying: account)): ", input: .hiddenText)
        case .passphrase(let keyPath):
            self.init(lines: again, question: "Passphrase for key \(String(displaying: keyPath)): ", input: .hiddenText)
        case .serverQuestion(_, let text):
            // Said to be the server's, so that it cannot pass for a question of this program:
            // before its text and again on the line where the answer is typed, which is the
            // one line the server cannot write over or push out of sight.
            self.init(lines: ["The server asks:"] + Self.shown(text), question: "Answer for the server: ", input: .hiddenText)
        case .unknown(let text):
            self.init(lines: ["ssh asks:"] + Self.shown(text), question: "Answer for ssh: ", input: .hiddenText)
        case .confirmation(let text):
            self.init(lines: Self.shown(text), question: "Allow? [y/N] ", input: .yesOrNo)
        case .hostKeyNotAccepted, .notice:
            return nil
        }
    }

    /// Turns what the person typed into the reply, or cancels if the input ended instead.
    func reply(to typed: [UInt8]?) -> PromptReply {
        guard let typed else {
            return .cancel
        }
        switch input {
        case .yesOrNo:
            // Anything that is not plainly a yes is a no.
            let capitals = UInt8(ascii: "A")...UInt8(ascii: "Z")
            let answer = typed.map { capitals.contains($0) ? $0 + 0x20 : $0 }
            return answer == Array("y".utf8) || answer == Array("yes".utf8) ? .accept : .decline
        case .hiddenText:
            return .text(typed)
        }
    }

    // The lines of a text that came from outside, as many as fit in sight.
    private static func shown(_ text: [UInt8]) -> [String] {
        ClippedLines(displaying: text).lines { "(\($0) lines not shown)" }
    }
}
