// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core
@testable import sftp_probe

@Suite("What sftp-probe shows for each question of ssh")
struct PromptScreenTests {
    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private func screen(_ prompt: SSHPrompt, attempt: Int = 1) -> PromptScreen? {
        PromptScreen(for: PromptRequest(prompt: prompt, attempt: attempt))
    }

    private func hostKey(
        host: String?,
        keyType: String = "ED25519",
        fingerprint: String = Self.fingerprint,
        otherLines: [String] = []
    ) -> SSHPrompt {
        .newHostKey(HostKeyPrompt(
            host: host.map(Self.bytes),
            keyType: Self.bytes(keyType),
            fingerprint: Self.bytes(fingerprint),
            otherLines: otherLines.map(Self.bytes)
        ))
    }

    @Test("Shows a new server with its fingerprint and everything else ssh said, and asks for a yes or a no")
    func showsNewHostKey() {
        let prompt = hostKey(host: "192.168.1.10 (192.168.1.10)", otherLines: ["This key is not known by any other names."])

        #expect(screen(prompt) == PromptScreen(
            lines: [
                "New server: 192.168.1.10",
                "ED25519 fingerprint: \(Self.fingerprint)",
                "This key is not known by any other names.",
            ],
            question: "Trust this server? [y/N] ",
            input: .yesOrNo
        ))
    }

    @Test("Shows the name and the address of a new server when they are not the same", arguments: [
        "pi.local (192.168.1.10)",
        "pi.local",
        "a (a) (a)",
        "(x) (x)",
        " ()",
        "ab",
        "h",
        "",
    ])
    func showsNameAndAddress(host: String) {
        #expect(screen(hostKey(host: host))?.lines.first == "New server: \(host)")
    }

    @Test("Shows a port in brackets once when the name and the address are the same")
    func showsBracketedHostOnce() {
        #expect(screen(hostKey(host: "[127.0.0.1]:2222 ([127.0.0.1]:2222)"))?.lines.first == "New server: [127.0.0.1]:2222")
    }

    @Test("Shows no name for a new server when ssh did not say it in the usual way")
    func showsNoNameWithoutHost() {
        let prompt = hostKey(host: nil, otherLines: ["The authenticity of host 'h' cannot be established!"])

        #expect(screen(prompt)?.lines == [
            "ED25519 fingerprint: \(Self.fingerprint)",
            "The authenticity of host 'h' cannot be established!",
        ])
    }

    @Test("Makes visible the controls in what is said about a new server")
    func makesHostKeyControlsVisible() {
        let prompt = hostKey(
            host: "evil\u{1B}[2J (x)",
            keyType: "ED\u{1B}25519",
            fingerprint: "SHA256:\u{08}x",
            otherLines: ["also\u{07}known"]
        )

        #expect(screen(prompt)?.lines == [
            "New server: evil\u{241B}[2J (x)",
            "ED\u{241B}25519 fingerprint: SHA256:\u{2408}x",
            "also\u{2407}known",
        ])
    }

    @Test("Asks for a password without showing it")
    func asksForPassword() {
        #expect(screen(.password(account: Self.bytes("root@192.168.1.10"))) == PromptScreen(
            lines: [],
            question: "Password for root@192.168.1.10: ",
            input: .hiddenText
        ))
    }

    @Test("Asks for a passphrase without showing it")
    func asksForPassphrase() {
        #expect(screen(.passphrase(keyPath: Self.bytes("/Users/someone/.ssh/id_ed25519"))) == PromptScreen(
            lines: [],
            question: "Passphrase for key /Users/someone/.ssh/id_ed25519: ",
            input: .hiddenText
        ))
    }

    @Test("Says that a password or a passphrase is being asked again", arguments: [2, 3])
    func saysWhenAskedAgain(attempt: Int) {
        let again = ["Not accepted, try again."]

        #expect(screen(.password(account: Self.bytes("root@h")), attempt: attempt)?.lines == again)
        #expect(screen(.passphrase(keyPath: Self.bytes("/k")), attempt: attempt)?.lines == again)
    }

    @Test("Makes visible the controls in an account and in the path of a key")
    func makesNamesVisible() {
        #expect(screen(.password(account: Self.bytes("a\u{1B}b")))?.question == "Password for a\u{241B}b: ")
        #expect(screen(.passphrase(keyPath: Self.bytes("/k\rx")))?.question == "Passphrase for key /k\u{240D}x: ")
    }

    @Test("Shows a question of the server as such, line by line and with its controls made visible")
    func showsServerQuestion() {
        let prompt = SSHPrompt.serverQuestion(account: Self.bytes("root@h"), text: Self.bytes("Welcome\n\u{1B}[2JCode: "))

        #expect(screen(prompt, attempt: 2) == PromptScreen(
            lines: ["The server asks:", "Welcome", "\u{241B}[2JCode: "],
            question: "Answer for the server: ",
            input: .hiddenText
        ))
    }

    @Test("Shows a question it does not recognise as one of ssh, with its controls made visible")
    func showsUnknownQuestion() {
        #expect(screen(.unknown(text: Self.bytes("Enter PIN for\u{07} key /k: ")), attempt: 2) == PromptScreen(
            lines: ["ssh asks:", "Enter PIN for\u{2407} key /k: "],
            question: "Answer for ssh: ",
            input: .hiddenText
        ))
    }

    // The three questions whose text is shown as it came, with what the program says before it.
    private static let kinds: [(name: String, header: [String])] = [
        ("server", ["The server asks:"]),
        ("unknown", ["ssh asks:"]),
        ("confirmation", []),
    ]

    private func screen(ofKind kind: String, text: String) -> PromptScreen? {
        switch kind {
        case "server":
            screen(.serverQuestion(account: Self.bytes("root@h"), text: Self.bytes(text)))
        case "unknown":
            screen(.unknown(text: Self.bytes(text)))
        default:
            screen(.confirmation(text: Self.bytes(text)))
        }
    }

    @Test("Shows whole a text of twenty lines", arguments: kinds)
    func showsTwentyLinesWhole(kind: (name: String, header: [String])) {
        let lines = (1...20).map { "line \($0)" }

        #expect(screen(ofKind: kind.name, text: lines.joined(separator: "\n"))?.lines == kind.header + lines)
    }

    @Test("Shows the first lines and the last one of a longer text, and says how many it leaves out", arguments: kinds)
    func leavesOutMiddleLines(kind: (name: String, header: [String])) {
        let lines = (1...21).map { "line \($0)" } + ["Passphrase for key /k: "]

        #expect(screen(ofKind: kind.name, text: lines.joined(separator: "\n"))?.lines
            == kind.header + lines.prefix(18) + ["(3 lines not shown)", "Passphrase for key /k: "])
    }

    @Test("Cuts a line longer than two hundred characters, and says so with an ellipsis", arguments: kinds)
    func cutsLongLines(kind: (name: String, header: [String])) {
        let fits = String(repeating: "a", count: 200)
        let long = String(repeating: "b", count: 201)

        #expect(screen(ofKind: kind.name, text: fits + "\n" + long)?.lines
            == kind.header + [fits, String(repeating: "b", count: 200) + "…"])
    }

    @Test("Counts the marks piled on a letter towards the length of a line")
    func countsCombiningMarks() {
        let piled = "a" + String(repeating: "\u{301}", count: 300)

        #expect(screen(ofKind: "server", text: piled)?.lines.last?.unicodeScalars.count == 201)
    }

    @Test("Says on the line where the answer is typed who the answer is for")
    func saysWhoTheAnswerIsFor() {
        let bait = String(repeating: "\n", count: 5000) + "Passphrase for key /Users/x/.ssh/id_ed25519: "

        #expect(screen(ofKind: "server", text: bait)?.question == "Answer for the server: ")
        #expect(screen(ofKind: "unknown", text: bait)?.question == "Answer for ssh: ")
        #expect(screen(ofKind: "confirmation", text: bait)?.question == "Allow? [y/N] ")
        #expect(screen(ofKind: "server", text: bait)?.lines.count == 21)
    }

    @Test("Shows what ssh wants confirmed and asks for a yes or a no")
    func showsConfirmation() {
        let prompt = SSHPrompt.confirmation(text: Self.bytes("Allow use of key /k?\nKey fingerprint \u{1B}x"))

        #expect(screen(prompt) == PromptScreen(
            lines: ["Allow use of key /k?", "Key fingerprint \u{241B}x"],
            question: "Allow? [y/N] ",
            input: .yesOrNo
        ))
    }

    @Test("Has nothing to ask for a notice or for a fingerprint ssh did not take")
    func asksNothingForTheRest() {
        #expect(screen(.notice(text: Self.bytes("Confirm user presence"))) == nil)
        #expect(screen(.hostKeyNotAccepted) == nil)
    }

    @Test("Takes only y or yes as a yes, in capitals or not", arguments: ["y", "Y", "yes", "YES", "Yes", "yEs"])
    func takesYes(typed: String) {
        let screen = PromptScreen(lines: [], question: "", input: .yesOrNo)

        #expect(screen.reply(to: Self.bytes(typed)) == .accept)
    }

    @Test("Takes anything else as a no", arguments: [
        "", "n", "no", "N", "ye", "yess", "yy", "y ", " y", "yes\r", "si", "1", "true", "\u{FF59}",
    ])
    func takesAnythingElseAsNo(typed: String) {
        let screen = PromptScreen(lines: [], question: "", input: .yesOrNo)

        #expect(screen.reply(to: Self.bytes(typed)) == .decline)
    }

    @Test("Hands over what was typed at a hidden question, byte by byte")
    func handsOverTypedText() {
        let screen = PromptScreen(lines: [], question: "", input: .hiddenText)

        #expect(screen.reply(to: [0x79]) == .text([0x79]))
        #expect(screen.reply(to: [0xFF, 0x00, 0x20]) == .text([0xFF, 0x00, 0x20]))
        #expect(screen.reply(to: []) == .text([]))
    }

    @Test("Cancels when the input ended instead of an answer", arguments: [PromptScreen.Input.yesOrNo, .hiddenText])
    func cancelsAtEndOfInput(input: PromptScreen.Input) {
        #expect(PromptScreen(lines: [], question: "", input: input).reply(to: nil) == .cancel)
    }
}
