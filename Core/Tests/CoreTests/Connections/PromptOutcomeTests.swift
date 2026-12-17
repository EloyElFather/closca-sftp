// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Prompt outcome")
struct PromptOutcomeTests {
    private static let fingerprint = Array("SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc".utf8)

    private static let newHostKey = SSHPrompt.newHostKey(HostKeyPrompt(
        host: Array("pi (192.168.1.10)".utf8),
        keyType: Array("ED25519".utf8),
        fingerprint: fingerprint,
        otherLines: []
    ))

    // The questions that are answered with what the person types.
    private static let typedPrompts: [SSHPrompt] = [
        .password(account: Array("root@h".utf8)),
        .passphrase(keyPath: Array("/Users/someone/.ssh/id_ed25519".utf8)),
        .serverQuestion(account: Array("root@h".utf8), text: Array("Verification code: ".utf8)),
        .unknown(text: Array("Enter PIN: ".utf8)),
    ]

    private static let everyReply: [PromptReply] = [
        .accept, .decline, .text(Array("yes".utf8)), .text([]), .remember(Array("yes".utf8)), .useSaved, .cancel,
    ]

    @Test("Answers the question about a new host key with its fingerprint")
    func acceptedHostKeyAnswersFingerprint() {
        #expect(PromptOutcome(prompt: Self.newHostKey, reply: .accept) == .answer(Self.fingerprint))
    }

    @Test("Rejects the host key when the person declines it")
    func declinedHostKeyIsRejected() {
        #expect(PromptOutcome(prompt: Self.newHostKey, reply: .decline) == .rejectHostKey)
    }

    @Test("Ends the connection when the question about a new host key gets typed text, the saved secret, or is cancelled", arguments: [
        .text(Array("yes".utf8)), .text(fingerprint), .text([]), .remember(fingerprint), .useSaved, .cancel,
    ] as [PromptReply])
    func hostKeyTakesNoTypedAnswer(reply: PromptReply) {
        #expect(PromptOutcome(prompt: Self.newHostKey, reply: reply) == .end(.cancelled))
    }

    @Test("Ends the connection when ssh did not take the answer about the host key", arguments: everyReply)
    func answerNotAcceptedEndsConnection(reply: PromptReply) {
        #expect(PromptOutcome(prompt: .hostKeyNotAccepted, reply: reply) == .end(.hostKeyNotAccepted))
    }

    @Test("Hands over what the person typed", arguments: typedPrompts, [
        [],
        Array("correct horse".utf8),
        [0xC3, 0xB1, 0x09, 0x20, 0xFF],
        [UInt8](repeating: 0x61, count: 1023),
    ] as [[UInt8]])
    func typedAnswerIsHandedOver(prompt: SSHPrompt, typed: [UInt8]) {
        #expect(PromptOutcome(prompt: prompt, reply: .text(typed)) == .answer(typed))
        #expect(PromptOutcome(prompt: prompt, reply: .remember(typed)) == .answer(typed))
    }

    @Test("Ends the connection rather than hand over an answer ssh would cut short", arguments: typedPrompts, [
        [UInt8](repeating: 0x61, count: 1024),
        Array("abc\n".utf8),
        Array("a\rb".utf8),
        Array("a\0b".utf8),
        [0x0A],
    ] as [[UInt8]])
    func unsendableAnswerEndsConnection(prompt: SSHPrompt, typed: [UInt8]) {
        #expect(PromptOutcome(prompt: prompt, reply: .text(typed)) == .end(.unsendableAnswer))
        #expect(PromptOutcome(prompt: prompt, reply: .remember(typed)) == .end(.unsendableAnswer))
    }

    @Test(
        "Ends the connection when a question that needs typed text gets none, or the saved secret where nobody offered it",
        arguments: typedPrompts, [.cancel, .accept, .decline, .useSaved] as [PromptReply]
    )
    func missingTypedAnswerEndsConnection(prompt: SSHPrompt, reply: PromptReply) {
        #expect(PromptOutcome(prompt: prompt, reply: reply) == .end(.cancelled))
    }

    @Test("Answers a confirmation that is accepted with nothing, which ssh reads as a yes")
    func acceptedConfirmationAnswersEmpty() {
        #expect(PromptOutcome(prompt: .confirmation(text: Array("Allow?".utf8)), reply: .accept) == .answer([]))
    }

    @Test("Refuses a confirmation that is declined")
    func declinedConfirmationIsRefused() {
        #expect(PromptOutcome(prompt: .confirmation(text: Array("Allow?".utf8)), reply: .decline) == .refuse)
    }

    @Test("Ends the connection when a confirmation gets typed text, the saved secret, or is cancelled", arguments: [
        .text(Array("yes".utf8)), .text([]), .remember(Array("yes".utf8)), .useSaved, .cancel,
    ] as [PromptReply])
    func confirmationTakesNoTypedAnswer(reply: PromptReply) {
        #expect(PromptOutcome(prompt: .confirmation(text: Array("Allow?".utf8)), reply: reply) == .end(.cancelled))
    }

    @Test("Answers a notice with nothing, whatever the reply", arguments: everyReply)
    func noticeAnswersEmpty(reply: PromptReply) {
        #expect(PromptOutcome(prompt: .notice(text: Array("Touch the key".utf8)), reply: reply) == .answer([]))
    }

    @Test("Shows nothing of what was typed when a reply is described, reflected or dumped", arguments: [
        PromptReply.text(Array("hunter2".utf8)), .remember(Array("hunter2".utf8)),
    ])
    func replyShowsNothingTyped(reply: PromptReply) {
        var dumped = ""
        dump(reply, to: &dumped)

        let shown = [String(describing: reply), String(reflecting: reply), dumped, "\([reply])"]
        let hidden = shown.allSatisfy { !$0.contains("hunter2") && !$0.contains(where: \.isNumber) }
        #expect(hidden, "\(shown)")
    }

    @Test("Allows answers as long as ssh reads from the helper")
    func longestAnswer() {
        #expect(PromptOutcome.maxAnswerLength == 1023)
    }
}
