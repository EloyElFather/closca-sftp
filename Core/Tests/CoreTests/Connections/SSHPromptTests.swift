// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("ssh prompt")
struct SSHPromptTests {
    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    private static let authenticity = "The authenticity of host '192.168.1.10 (192.168.1.10)' can't be established."
    private static let fingerprintLine = "ED25519 key fingerprint is: \(fingerprint)"
    private static let noOtherNames = "This key is not known by any other names."
    private static let question = "Are you sure you want to continue connecting (yes/no/[fingerprint])? "

    // The question as OpenSSH 10.3 asked it of this Mac on 2 December 2026.
    private static let captured = question(lines: [authenticity, fingerprintLine, noOtherNames])

    private static func question(lines: [String], last: String = question) -> String {
        (lines + [last]).joined(separator: "\n")
    }

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func prompt(_ text: String, hint: String = "") -> SSHPrompt {
        SSHPrompt(text: bytes(text), hint: bytes(hint))
    }

    private static func hostKey(
        host: String? = "192.168.1.10 (192.168.1.10)",
        keyType: String = "ED25519",
        otherLines: [String] = [noOtherNames]
    ) -> SSHPrompt {
        .newHostKey(HostKeyPrompt(
            host: host.map(bytes),
            keyType: bytes(keyType),
            fingerprint: bytes(fingerprint),
            otherLines: otherLines.map(bytes)
        ))
    }

    @Test("Names once a server that ssh names twice, as it does a server it was given by its address", arguments: [
        ("192.168.1.10 (192.168.1.10)", "192.168.1.10"),
        ("[127.0.0.1]:2222 ([127.0.0.1]:2222)", "[127.0.0.1]:2222"),
        ("pi.local (192.168.1.10)", "pi.local (192.168.1.10)"),
        ("a (a) (a)", "a (a) (a)"),
        ("(x) (x)", "(x) (x)"),
        (" ()", " ()"),
        ("ab", "ab"),
        ("h", "h"),
        ("", ""),
        ("[127.0.0.1]:2222 (<no hostip for proxy command>)", "[127.0.0.1]:2222"),
        ("pi.local (<no hostip for proxy command>)", "pi.local"),
        ("[::1]:22 (<no hostip for proxy command>)", "[::1]:22"),
        (" (<no hostip for proxy command>)", " (<no hostip for proxy command>)"),
        ("pi.local(<no hostip for proxy command>)", "pi.local(<no hostip for proxy command>)"),
        ("pi.local (<no hostip for proxy command>) ", "pi.local (<no hostip for proxy command>) "),
        ("<no hostip for proxy command>", "<no hostip for proxy command>"),
    ])
    func namesHostOnce(host: String, named: String) {
        let prompt = HostKeyPrompt(host: Array(host.utf8), keyType: [], fingerprint: [], otherLines: [])

        #expect(prompt.hostNamedOnce == Array(named.utf8))
    }

    @Test("Names the destination of a jump without the address ssh says it has not, and keeps every line of the question")
    func namesDestinationOfJump() {
        let host = "[127.0.0.1]:2222 (<no hostip for proxy command>)"
        let text = Self.question(lines: ["The authenticity of host '\(host)' can't be established.", Self.fingerprintLine, Self.noOtherNames])

        guard case .newHostKey(let hostKey) = Self.prompt(text) else {
            Issue.record("not a question about a new host key")
            return
        }
        #expect(hostKey.host == Self.bytes(host))
        #expect(hostKey.hostNamedOnce == Self.bytes("[127.0.0.1]:2222"))
        #expect(hostKey.otherLines == [Self.bytes(Self.noOtherNames)])
    }

    @Test("Names no server when ssh did not say it in the usual way")
    func namesNoHost() {
        #expect(HostKeyPrompt(host: nil, keyType: [], fingerprint: [], otherLines: []).hostNamedOnce == nil)
    }

    @Test("Recognises the question about a new host key as ssh asks it")
    func recognisesNewHostKey() {
        #expect(Self.prompt(Self.captured) == Self.hostKey())
    }

    @Test("Reads the fingerprint whatever punctuation the line has around it", arguments: [
        "ED25519 key fingerprint is: \(fingerprint)",
        "ED25519 key fingerprint is \(fingerprint).",
        "ED25519 key fingerprint is \(fingerprint)",
        "ED25519 key fingerprint is: \(fingerprint).",
    ])
    func readsFingerprintInBothForms(line: String) {
        let text = Self.question(lines: [Self.authenticity, line, Self.noOtherNames])

        #expect(Self.prompt(text) == Self.hostKey())
    }

    @Test("Reads the type of the key", arguments: ["RSA", "ECDSA", "ED25519-SK", "Ed25519"])
    func readsKeyType(keyType: String) {
        let text = Self.question(lines: [
            Self.authenticity, "\(keyType) key fingerprint is: \(Self.fingerprint)", Self.noOtherNames,
        ])

        #expect(Self.prompt(text) == Self.hostKey(keyType: keyType))
    }

    @Test("Keeps every other line as it is, indentation included")
    func keepsOtherLines() {
        let knownNames = "This host key is known by the following other names/addresses:"
        let name = "    ~/.ssh/known_hosts:3: pi.local"
        let text = Self.question(lines: [Self.authenticity, Self.fingerprintLine, knownNames, name, ""])

        #expect(Self.prompt(text) == Self.hostKey(otherLines: [knownNames, name, ""]))
    }

    @Test("Reads a host that ssh writes with brackets and a port")
    func readsHostWithPort() {
        let first = "The authenticity of host '[127.0.0.1]:2222 ([127.0.0.1]:2222)' can't be established."
        let text = Self.question(lines: [first, Self.fingerprintLine, Self.noOtherNames])

        #expect(Self.prompt(text) == Self.hostKey(host: "[127.0.0.1]:2222 ([127.0.0.1]:2222)"))
    }

    @Test("Reads the host from a first line that has no final period")
    func readsHostWithoutPeriod() {
        let first = "The authenticity of host 'pi (192.168.1.10)' can't be established"
        let second = "but keys of different type are already known for this host."
        let text = Self.question(lines: [first, second, Self.fingerprintLine])

        #expect(Self.prompt(text) == Self.hostKey(host: "pi (192.168.1.10)", otherLines: [second]))
    }

    @Test("Shows the first line whole when it is not the usual one", arguments: [
        "Something new about 'x'.",
        "The authenticity of host 'x' can't be established. And more.",
        "The authenticity of host '' can't be established.",
        "the authenticity of host 'x' can't be established.",
    ])
    func keepsUnusualFirstLine(first: String) {
        let text = Self.question(lines: [first, Self.fingerprintLine, Self.noOtherNames])

        #expect(Self.prompt(text) == Self.hostKey(host: nil, otherLines: [first, Self.noOtherNames]))
    }

    @Test("Shows the last line too when it is not the usual question")
    func keepsUnusualLastLine() {
        let last = "Trust it anyway (yes/no/[fingerprint])? "
        let text = Self.question(lines: [Self.authenticity, Self.fingerprintLine, Self.noOtherNames], last: last)

        #expect(Self.prompt(text) == Self.hostKey(otherLines: [Self.noOtherNames, last]))
    }

    @Test("Takes the host only from the first line, and drops the question only from the last")
    func keepsRepeatedLines() {
        let secondHost = "The authenticity of host 'other (10.0.0.1)' can't be established."
        let text = Self.question(lines: [Self.authenticity, secondHost, Self.question, Self.fingerprintLine])

        #expect(Self.prompt(text) == Self.hostKey(otherLines: [secondHost, Self.question]))
    }

    @Test("Recognises the question when the fingerprint is on its first line")
    func recognisesFingerprintOnFirstLine() {
        let text = Self.question(lines: [Self.fingerprintLine])

        #expect(Self.prompt(text) == Self.hostKey(host: nil, otherLines: []))
    }

    @Test("Takes a question with two fingerprints for an unknown one")
    func twoFingerprintsAreUnknown() {
        let other = "RSA key fingerprint is: SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        let text = Self.question(lines: [Self.authenticity, Self.fingerprintLine, other])

        #expect(Self.prompt(text) == .unknown(text: Self.bytes(text)))
    }

    @Test("Takes a question whose fingerprint line is not the expected one for an unknown one", arguments: [
        "ED25519 key fingerprint is: SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlR",
        "ED25519 key fingerprint is: SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRcA",
        "ED25519 key fingerprint is: SHA256:tVa9q0uTYBKZ!Mauxhplv8hRNZyAmqReLHZLms3ZlRc",
        "ED25519 key fingerprint is: SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlR=",
        "ED25519 key fingerprint is: MD5:16:27:ac:a5:76:28:2d:36:63:1b:56:4d:eb:df:a6:48",
        "ED25519 key fingerprint is: sha256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc",
        "ED25519 key fingerprint is:\(fingerprint)",
        "ED25519 key fingerprint is:  \(fingerprint)",
        "ED25519 key fingerprint is: \(fingerprint)..",
        "ED25519 key fingerprint is: \(fingerprint) ",
        "ED25519 key fingerprint is: \(fingerprint) and more",
        "ED25519 key fingerprint was: \(fingerprint)",
        "ED25519 KEY FINGERPRINT IS: \(fingerprint)",
        "ED25519  key fingerprint is: \(fingerprint)",
        " key fingerprint is: \(fingerprint)",
        "ED 25519 key fingerprint is: \(fingerprint)",
        "ED_25519 key fingerprint is: \(fingerprint)",
        "The ED25519 key fingerprint is: \(fingerprint)",
        "",
    ])
    func badFingerprintLineIsUnknown(line: String) {
        let text = Self.question(lines: [Self.authenticity, line, Self.noOtherNames])

        #expect(Self.prompt(text) == .unknown(text: Self.bytes(text)))
    }

    @Test("Takes a question that does not offer to answer with the fingerprint for an unknown one", arguments: [
        "Are you sure you want to continue connecting (yes/no)? ",
        "Are you sure you want to continue connecting (yes/no/[fingerprint])?",
        "Are you sure you want to continue connecting (yes/no/[fingerprint])? \n",
        "",
    ])
    func questionWithoutFingerprintChoiceIsUnknown(last: String) {
        let text = Self.question(lines: [Self.authenticity, Self.fingerprintLine, Self.noOtherNames], last: last)

        #expect(Self.prompt(text) == .unknown(text: Self.bytes(text)))
    }

    @Test("Recognises that ssh did not take the answer about the host key", arguments: [
        "Please type 'yes', 'no' or the fingerprint: ",
        "Please type 'yes' or 'no': ",
        "Please type 'yes', 'no' or the fingerprint (exact): ",
    ])
    func recognisesAnswerNotAccepted(text: String) {
        #expect(Self.prompt(text) == .hostKeyNotAccepted)
    }

    @Test("Recognises the question for a password")
    func recognisesPassword() {
        #expect(Self.prompt("root@192.168.1.10's password: ") == .password(account: Self.bytes("root@192.168.1.10")))
    }

    @Test("Recognises the question for the passphrase of a key")
    func recognisesPassphrase() {
        let text = "Enter passphrase for key '/Users/someone/.ssh/id_ed25519': "

        #expect(Self.prompt(text) == .passphrase(keyPath: Self.bytes("/Users/someone/.ssh/id_ed25519")))
    }

    @Test("Recognises a question of the server by the account in parentheses", arguments: [
        ("(root@192.168.1.10) Password: ", "root@192.168.1.10", "Password: "),
        ("(root@h) ", "root@h", ""),
        ("(root@h) Verification code (6 digits) : ", "root@h", "Verification code (6 digits) : "),
        ("(root@h) first line\nsecond: ", "root@h", "first line\nsecond: "),
        ("() x", "", "x"),
    ])
    func recognisesServerQuestion(text: String, account: String, rest: String) {
        #expect(Self.prompt(text) == .serverQuestion(account: Self.bytes(account), text: Self.bytes(rest)))
    }

    @Test("Does not let the server pass its question for one of ssh's", arguments: [
        "root@h's password: ",
        "Enter passphrase for key '/Users/someone/.ssh/id_ed25519': ",
        captured,
        "Please type 'yes' or 'no': ",
    ])
    func serverCannotImitate(imitation: String) {
        let prompt = Self.prompt("(root@h) " + imitation)

        #expect(prompt == .serverQuestion(account: Self.bytes("root@h"), text: Self.bytes(imitation)))
    }

    @Test("Takes any other question for an unknown one", arguments: [
        "(no closing",
        "(closing without a space)",
        "Enter PIN for ED25519-SK key /Users/someone/.ssh/id_sk: ",
        "Enter root@h's old password: ",
        "'s password: ",
        "a\nb's password: ",
        "root@h's password:",
        "root@h's password: \n",
        "Enter passphrase for key '': ",
        "Enter passphrase for key 'a\nb': ",
        "Enter passphrase for key '/Users/someone/.ssh/id_ed25519':",
        "enter passphrase for key '/Users/someone/.ssh/id_ed25519': ",
        "Enter passphrase for key ': ",
        " Please type 'yes' or 'no': ",
        "",
    ])
    func otherQuestionsAreUnknown(text: String) {
        #expect(Self.prompt(text) == .unknown(text: Self.bytes(text)))
    }

    @Test("Takes a question with the hint to confirm for a confirmation, whatever it says", arguments: [
        captured,
        "(root@h) Password: ",
        "Allow use of key /Users/someone/.ssh/id_ed25519?",
    ])
    func hintConfirmWins(text: String) {
        #expect(Self.prompt(text, hint: "confirm") == .confirmation(text: Self.bytes(text)))
    }

    @Test("Takes a question with the hint that there is nothing to answer for a notice")
    func hintNoneIsNotice() {
        #expect(Self.prompt("Confirm user presence for key", hint: "none") == .notice(text: Self.bytes("Confirm user presence for key")))
    }

    @Test("Takes a question with any other hint for an unknown one", arguments: ["weird", "Confirm", "none ", "confirmx"])
    func otherHintsAreUnknown(hint: String) {
        #expect(Self.prompt("root@h's password: ", hint: hint) == .unknown(text: Self.bytes("root@h's password: ")))
    }
}
