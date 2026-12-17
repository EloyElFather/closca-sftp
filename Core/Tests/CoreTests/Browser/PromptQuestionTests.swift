// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser
@testable import Core

@Suite("Prompt question")
struct PromptQuestionTests {
    private static let fingerprint = "SHA256:" + String(repeating: "A", count: 43)

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func question(_ prompt: SSHPrompt, attempt: Int = 1, afterEmptyPassphrase: Bool = false) -> PromptQuestion? {
        PromptQuestion(id: 7, request: PromptRequest(prompt: prompt, attempt: attempt), afterEmptyPassphrase: afterEmptyPassphrase)
    }

    @Test("Shows a new server by its name said once, its key and everything else ssh said, all safe to show")
    func showsNewHostKey() {
        let prompt = SSHPrompt.newHostKey(HostKeyPrompt(
            host: Self.bytes("10.0.0.1\u{1B} (10.0.0.1\u{1B})"),
            keyType: Self.bytes("ED25519\u{1B}"),
            fingerprint: Self.bytes(Self.fingerprint + "\u{7}"),
            otherLines: [Self.bytes("Warning: \u{1B}[31mred")]
        ))

        let shown = Self.question(prompt, attempt: 2)

        #expect(shown == PromptQuestion(id: 7, kind: .newHostKey(
            host: "10.0.0.1\u{241B}",
            keyType: "ED25519\u{241B}",
            fingerprint: Self.fingerprint + "\u{2407}",
            otherLines: ["Warning: \u{241B}[31mred"]
        ), attempt: 2))
    }

    @Test("Shows no name for a new server that ssh did not name in the usual way")
    func showsNewHostKeyWithoutName() {
        let prompt = SSHPrompt.newHostKey(HostKeyPrompt(host: nil, keyType: Self.bytes("RSA"), fingerprint: [], otherLines: []))

        #expect(Self.question(prompt)?.kind == .newHostKey(host: nil, keyType: "RSA", fingerprint: "", otherLines: []))
    }

    @Test("Asks for a password, saying whether the key was set aside after an empty passphrase", arguments: [false, true])
    func asksForPassword(afterEmptyPassphrase: Bool) {
        let shown = Self.question(.password(account: Self.bytes("root@h\u{7}")), afterEmptyPassphrase: afterEmptyPassphrase)

        #expect(shown?.kind == .password(account: "root@h\u{2407}", keySetAside: afterEmptyPassphrase))
    }

    @Test("Says which ssh asks the question", arguments: [PromptRequest.Origin.destination, .jump])
    func carriesOrigin(origin: PromptRequest.Origin) {
        let request = PromptRequest(prompt: .passphrase(keyPath: Self.bytes("/k")), attempt: 1, origin: origin)

        #expect(PromptQuestion(id: 7, request: request, afterEmptyPassphrase: false)?.origin == origin)
    }

    @Test("Carries what the question says and offers about the saved secret, as the connection decided it")
    func carriesOffers() {
        let request = PromptRequest(
            prompt: .password(account: Self.bytes("root@h")), attempt: 2, notice: .savedNotAccepted,
            offersSaved: true, offersRemember: true, remembersByDefault: true
        )

        let shown = PromptQuestion(id: 7, request: request, afterEmptyPassphrase: false)

        #expect(shown?.notice == .savedNotAccepted)
        #expect(shown?.offersSaved == true)
        #expect(shown?.offersRemember == true)
        #expect(shown?.remembersByDefault == true)
    }

    @Test("Offers nothing saved and says nothing of it for a question that offers nothing")
    func offersNothing() {
        let shown = Self.question(.passphrase(keyPath: Self.bytes("/k")))

        #expect(shown?.notice == nil)
        #expect(shown?.offersSaved == false)
        #expect(shown?.offersRemember == false)
        #expect(shown?.remembersByDefault == false)
    }

    @Test("Asks for the passphrase of a key")
    func asksForPassphrase() {
        #expect(Self.question(.passphrase(keyPath: Self.bytes("/k\u{1B}")))?.kind == .passphrase(keyPath: "/k\u{241B}"))
    }

    @Test("Shows a question of the server line by line, as much of it as fits in sight, with its controls made visible")
    func showsServerQuestion() {
        let text = (1...30).map { "line \($0)\u{1B}" }.joined(separator: "\n")

        let shown = Self.question(.serverQuestion(account: Self.bytes("root@h"), text: Self.bytes(text)))

        #expect(shown?.kind == .server(ClippedLines(displaying: Self.bytes(text))))
        guard case .server(let clipped) = shown?.kind else {
            return
        }
        #expect(clipped.lines.count == 19)
        #expect(clipped.leftOut == 11)
        #expect(clipped.lines.first == "line 1\u{241B}")
    }

    @Test("Shows a question it does not recognise, and one that asks for a yes or a no, as they came")
    func showsOtherQuestions() {
        let text = Self.bytes("Enter PIN for key:\u{1B}")

        #expect(Self.question(.unknown(text: text))?.kind == .unknown(ClippedLines(displaying: text)))
        #expect(Self.question(.confirmation(text: text))?.kind == .confirmation(ClippedLines(displaying: text)))
    }

    @Test("Asks nothing for a notice, nor for a fingerprint ssh did not take")
    func asksNothing() {
        #expect(Self.question(.notice(text: Self.bytes("hello"))) == nil)
        #expect(Self.question(.hostKeyNotAccepted) == nil)
    }
}
