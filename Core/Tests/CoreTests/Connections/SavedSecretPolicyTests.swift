// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("When a saved secret is used")
struct SavedSecretPolicyTests {
    private typealias Situation = SavedSecretPolicy.Situation

    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    private static let otherFingerprint = "SHA256:NuVYGFUv/vD+XeTuc7QadktiYL/rn9jB7dSQucnO1ns"

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func key(_ fingerprint: String = fingerprint) -> PresentedHostKey {
        try! PresentedHostKey(type: bytes("ssh-ed25519"), fingerprint: bytes(fingerprint))
    }

    private static func saved(key: PresentedHostKey? = key(), isPending: Bool = false) -> SavedSecret {
        try! SavedSecret(secret: bytes("hunter2"), hostKey: key, isPending: isPending)
    }

    private static let account = SecretAccount.password(try! ServerAccount(user: "root", host: "h", port: 22))
    private static let keyAccount = SecretAccount.passphrase(keyPath: "/Users/u/.ssh/id")
    private static let passwordPrompt = SSHPrompt.password(account: bytes("root@h"))
    private static let passphrasePrompt = SSHPrompt.passphrase(keyPath: bytes("/Users/u/.ssh/id"))

    // A password question of the account expected, with one saved for the key presented, as yet unsent.
    private static func password(
        saved: SavedSecret? = saved(),
        presented: PresentedHostKey? = key(),
        accepted: String? = nil,
        alreadySent: Bool = false,
        canSendUnasked: Bool = true
    ) -> Situation {
        Situation(
            prompt: passwordPrompt, account: account, saved: saved, presented: presented,
            acceptedFingerprint: accepted, alreadySent: alreadySent, canSendUnasked: canSendUnasked
        )
    }

    // A passphrase question of the key, with one saved, as yet unsent.
    private static func passphrase(
        saved: SavedSecret? = saved(key: nil),
        presented: PresentedHostKey? = nil,
        alreadySent: Bool = false,
        canSendUnasked: Bool = true
    ) -> Situation {
        Situation(
            prompt: passphrasePrompt, account: keyAccount, saved: saved, presented: presented,
            acceptedFingerprint: nil, alreadySent: alreadySent, canSendUnasked: canSendUnasked
        )
    }

    @Test("Sends unasked the password saved for the key the server presents, unmarked and not yet sent")
    func sendsMatchingPassword() {
        #expect(SavedSecretPolicy.decide(Self.password()) == .send)
    }

    @Test("Offers the saved password instead of sending it, when nothing saved may be sent unasked")
    func offersWhenNothingGoesUnasked() {
        #expect(SavedSecretPolicy.decide(Self.password(canSendUnasked: false)) == .ask(nil, offersSaved: true, offersRemember: true))
        #expect(SavedSecretPolicy.decide(Self.passphrase(canSendUnasked: false)) == .ask(nil, offersSaved: true, offersRemember: true))
    }

    @Test("Asks, saying the key is not the one of the saved password, when the server presents another")
    func asksForOtherKey() {
        let decision = SavedSecretPolicy.decide(Self.password(presented: Self.key(Self.otherFingerprint)))

        #expect(decision == .ask(.otherHostKey, offersSaved: false, offersRemember: true))
    }

    @Test("Offers the saved password for another key only if the person accepted the fingerprint of that key")
    func offersForAcceptedKey() {
        let other = Self.key(Self.otherFingerprint)

        #expect(SavedSecretPolicy.decide(Self.password(presented: other, accepted: Self.otherFingerprint))
            == .ask(.otherHostKey, offersSaved: true, offersRemember: true))
        #expect(SavedSecretPolicy.decide(Self.password(presented: other, accepted: Self.fingerprint))
            == .ask(.otherHostKey, offersSaved: false, offersRemember: true))
    }

    @Test("Asks for a password saved with no key of the server as for one saved with another key")
    func asksForUnkeyedPassword() {
        #expect(SavedSecretPolicy.decide(Self.password(saved: Self.saved(key: nil)))
            == .ask(.otherHostKey, offersSaved: false, offersRemember: true))
        #expect(SavedSecretPolicy.decide(Self.password(saved: Self.saved(key: nil), accepted: Self.fingerprint))
            == .ask(.otherHostKey, offersSaved: true, offersRemember: true))
    }

    @Test("Neither sends nor offers to remember a password when it does not know the key the server presented")
    func asksWithoutPresentedKey() {
        #expect(SavedSecretPolicy.decide(Self.password(presented: nil)) == .ask(.otherHostKey, offersSaved: false, offersRemember: false))
        #expect(SavedSecretPolicy.decide(Self.password(presented: nil, accepted: Self.fingerprint))
            == .ask(.otherHostKey, offersSaved: false, offersRemember: false))
    }

    @Test("Sends the saved passphrase unasked, whatever key the server presents")
    func sendsPassphrase() {
        #expect(SavedSecretPolicy.decide(Self.passphrase()) == .send)
        #expect(SavedSecretPolicy.decide(Self.passphrase(presented: Self.key())) == .send)
        #expect(SavedSecretPolicy.decide(Self.passphrase(saved: Self.saved(key: Self.key()), presented: Self.key(Self.otherFingerprint))) == .send)
    }

    @Test("Asks, saying the saved one was not accepted, when the question comes back after it was sent")
    func asksAfterSent() {
        #expect(SavedSecretPolicy.decide(Self.password(alreadySent: true)) == .ask(.savedNotAccepted, offersSaved: false, offersRemember: true))
        #expect(SavedSecretPolicy.decide(Self.passphrase(alreadySent: true)) == .ask(.savedNotAccepted, offersSaved: false, offersRemember: true))
    }

    @Test("Asks, saying the saved one did not work last time, when it is marked")
    func asksWhenMarked() {
        #expect(SavedSecretPolicy.decide(Self.password(saved: Self.saved(isPending: true)))
            == .ask(.savedFailedLastTime, offersSaved: false, offersRemember: true))
        #expect(SavedSecretPolicy.decide(Self.passphrase(saved: Self.saved(key: nil, isPending: true)))
            == .ask(.savedFailedLastTime, offersSaved: false, offersRemember: true))
    }

    @Test("Says first that the saved one was not accepted, then that it is marked, then that the key is another")
    func ordersNotices() {
        let marked = Self.saved(isPending: true)
        let other = Self.key(Self.otherFingerprint)

        #expect(SavedSecretPolicy.decide(Self.password(saved: marked, alreadySent: true))
            == .ask(.savedNotAccepted, offersSaved: false, offersRemember: true))
        #expect(SavedSecretPolicy.decide(Self.password(presented: nil, alreadySent: true))
            == .ask(.savedNotAccepted, offersSaved: false, offersRemember: false))
        #expect(SavedSecretPolicy.decide(Self.password(saved: marked, presented: other, accepted: Self.otherFingerprint))
            == .ask(.savedFailedLastTime, offersSaved: false, offersRemember: true))
        #expect(SavedSecretPolicy.decide(Self.password(saved: marked, presented: nil))
            == .ask(.savedFailedLastTime, offersSaved: false, offersRemember: false))
    }

    @Test("Offers to remember what is typed when nothing is saved, for a password only if it knows the key presented")
    func offersToRememberWhenNothingSaved() {
        #expect(SavedSecretPolicy.decide(Self.password(saved: nil)) == .ask(nil, offersSaved: false, offersRemember: true))
        #expect(SavedSecretPolicy.decide(Self.password(saved: nil, presented: nil)) == .ask(nil, offersSaved: false, offersRemember: false))
        #expect(SavedSecretPolicy.decide(Self.passphrase(saved: nil)) == .ask(nil, offersSaved: false, offersRemember: true))
    }

    @Test("Never answers with a secret nor offers to keep one for a question that is not a password or a passphrase of ssh", arguments: [
        SSHPrompt.serverQuestion(account: bytes("root@h"), text: bytes("Password: ")),
        .unknown(text: bytes("Enter PIN for key: ")),
        .confirmation(text: bytes("Allow use of key?")),
        .notice(text: bytes("Confirm user presence")),
        .hostKeyNotAccepted,
    ])
    func neverForOtherQuestions(prompt: SSHPrompt) {
        for account in [Self.account, Self.keyAccount] {
            let situation = Situation(
                prompt: prompt, account: account, saved: Self.saved(), presented: Self.key(),
                acceptedFingerprint: Self.fingerprint, alreadySent: false, canSendUnasked: true
            )
            #expect(SavedSecretPolicy.decide(situation) == .ask(nil, offersSaved: false, offersRemember: false))
        }
    }

    @Test("Neither answers nor offers anything when the question does not name the account expected")
    func neverWithoutAccount() {
        var password = Self.password()
        password.account = nil
        var passphrase = Self.passphrase()
        passphrase.account = nil

        #expect(SavedSecretPolicy.decide(password) == .ask(nil, offersSaved: false, offersRemember: false))
        #expect(SavedSecretPolicy.decide(passphrase) == .ask(nil, offersSaved: false, offersRemember: false))
    }

    @Test("Neither answers nor offers anything when the account is of the other kind of the question")
    func neverForOtherKindOfAccount() {
        var password = Self.password()
        password.account = Self.keyAccount
        var passphrase = Self.passphrase()
        passphrase.account = Self.account

        #expect(SavedSecretPolicy.decide(password) == .ask(nil, offersSaved: false, offersRemember: false))
        #expect(SavedSecretPolicy.decide(passphrase) == .ask(nil, offersSaved: false, offersRemember: false))
    }

    @Test("Sends unasked only an unmarked saved secret, not yet sent, of the account asked, when it may, and for a password with the key presented")
    func sendsOnlyWhenEverythingHolds() {
        let prompts = [Self.passwordPrompt, Self.passphrasePrompt, .serverQuestion(account: Self.bytes("root@h"), text: Self.bytes("Password: "))]
        let accounts: [SecretAccount?] = [Self.account, Self.keyAccount, nil]
        let saves: [SavedSecret?] = [nil, Self.saved(), Self.saved(isPending: true), Self.saved(key: nil), Self.saved(key: Self.key(Self.otherFingerprint))]
        let keys: [PresentedHostKey?] = [nil, Self.key(), Self.key(Self.otherFingerprint)]
        let accepted: [String?] = [nil, Self.fingerprint, Self.otherFingerprint]
        var tried = 0
        var wrong: [String] = []

        for prompt in prompts {
            for account in accounts {
                for saved in saves {
                    for presented in keys {
                        for fingerprint in accepted {
                            for alreadySent in [false, true] {
                                for canSendUnasked in [false, true] {
                                    let situation = Situation(
                                        prompt: prompt, account: account, saved: saved, presented: presented,
                                        acceptedFingerprint: fingerprint, alreadySent: alreadySent, canSendUnasked: canSendUnasked
                                    )
                                    let isPassword = prompt == Self.passwordPrompt && account == Self.account
                                    let isPassphrase = prompt == Self.passphrasePrompt && account == Self.keyAccount
                                    let keyHolds = isPassphrase || (presented != nil && saved?.hostKey == presented)
                                    let shouldSend = (isPassword || isPassphrase) && saved != nil && saved?.isPending == false
                                        && !alreadySent && canSendUnasked && keyHolds
                                    tried += 1
                                    if (SavedSecretPolicy.decide(situation) == .send) != shouldSend {
                                        wrong.append("\(prompt) \(String(describing: account)) pending \(String(describing: saved?.isPending)) key \(String(describing: saved?.hostKey?.fingerprint)) presented \(String(describing: presented?.fingerprint)) sent \(alreadySent) unasked \(canSendUnasked)")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        #expect(tried == 3 * 3 * 5 * 3 * 3 * 2 * 2)
        #expect(wrong.isEmpty, "\(wrong.prefix(5))")
    }
}
