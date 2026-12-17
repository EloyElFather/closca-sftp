// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Secrets of a connection", .timeLimit(.minutes(1)), .onOwnThreads)
struct ConnectionSecretsTests {
    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    private static let otherFingerprint = "SHA256:NuVYGFUv/vD+XeTuc7QadktiYL/rn9jB7dSQucnO1ns"
    private static let keyPath = "/Users/u/.ssh/id"

    private final class Notes: Sendable {
        private let seen = OSAllocatedUnfairLock<[SecretNote]>(initialState: [])

        func add(_ note: SecretNote) {
            seen.withLock { $0.append(note) }
        }

        var all: [SecretNote] {
            seen.withLock { $0 }
        }
    }

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func key(_ fingerprint: String = fingerprint) throws -> PresentedHostKey {
        try PresentedHostKey(type: bytes("ssh-ed25519"), fingerprint: bytes(fingerprint))
    }

    private static func destination() throws -> ServerAccount {
        try ServerAccount(user: "root", host: "h", port: 22)
    }

    private static func bastion() throws -> ServerAccount {
        try ServerAccount(user: "eloy", host: "::1", port: 2222)
    }

    private static func password() throws -> SecretAccount {
        .password(try destination())
    }

    private static let passphrase = SecretAccount.passphrase(keyPath: keyPath)
    private static let passwordPrompt = SSHPrompt.password(account: bytes("root@h"))
    private static let passphrasePrompt = SSHPrompt.passphrase(keyPath: bytes(keyPath))

    private static func hostKeyPrompt(_ fingerprint: String) -> SSHPrompt {
        .newHostKey(HostKeyPrompt(host: bytes("h (h)"), keyType: bytes("ED25519"), fingerprint: bytes(fingerprint), otherLines: []))
    }

    private static func secrets(
        _ store: MemorySecretStore,
        canSendUnasked: Bool = true,
        asksPasswordAgain: Set<PromptRequest.Origin> = [.destination, .jump],
        notes: Notes = Notes()
    ) throws -> ConnectionSecrets {
        ConnectionSecrets(
            store: store,
            accounts: [.destination: try destination(), .jump: try bastion()],
            canSendUnasked: canSendUnasked,
            asksPasswordAgain: asksPasswordAgain,
            onNote: { notes.add($0) }
        )
    }

    private static func offer(of step: ConnectionSecrets.Step) -> ConnectionSecrets.Offer? {
        if case .ask(let offer) = step {
            return offer
        }
        return nil
    }

    private static func sent(_ step: ConnectionSecrets.Step) -> String? {
        if case .send(let secret) = step {
            return String(decoding: secret, as: UTF8.self)
        }
        return nil
    }

    @Test("Marks the saved password for the key the server presents, and only then gives it to be sent, without asking")
    func sendsMarked() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, notes: notes)

        let step = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())

        #expect(Self.sent(step) == "hunter2")
        #expect(store.saved(try Self.password())?.isPending == true)
        #expect(store.secret(try Self.password()) == "hunter2")
        #expect(store.saved(try Self.password())?.hostKey == (try Self.key()))
        #expect(notes.all == [.usedSaved(try Self.password())])
    }

    @Test("Sends nothing when it cannot mark the saved one, and asks without offering it")
    func asksWhenMarkingFails() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        store.failsSaving = true
        let secrets = try Self.secrets(store, notes: notes)

        let step = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())

        let offer = try #require(Self.offer(of: step))
        #expect(offer.notice == nil)
        #expect(!offer.offersSaved)
        #expect(offer.offersRemember)
        #expect(offer.remembersByDefault)
        #expect(store.saved(try Self.password())?.isPending == false)
        #expect(notes.all == [.storeFailed(try Self.password(), MemorySecretStore.failure)])
    }

    @Test("Asks, saying it was not accepted, when the same ssh asks again after the saved one was sent, and never sends it twice")
    func neverSendsTwice() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, notes: notes)

        let first = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        let second = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        let third = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())

        #expect(Self.sent(first) == "hunter2")
        for step in [second, third] {
            let offer = try #require(Self.offer(of: step))
            #expect(offer.notice == .savedNotAccepted)
            #expect(!offer.offersSaved)
            #expect(offer.offersRemember)
            #expect(offer.remembersByDefault)
        }
        #expect(notes.all == [.usedSaved(try Self.password()), .notAccepted(try Self.password())])
    }

    @Test("Offers the saved password instead of sending it unasked to an ssh that does not ask again for one refused, and sends the others")
    func offersToSSHThatAsksOnce() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        try store.put("bastion", key: try Self.key(), for: .password(try Self.bastion()))
        try store.put("pass", key: nil, for: Self.passphrase)
        let secrets = try Self.secrets(store, asksPasswordAgain: [.jump], notes: notes)

        let destination = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        let jump = secrets.decide(.password(account: Self.bytes("eloy@::1")), from: .jump, presented: try Self.key())
        let passphrase = secrets.decide(Self.passphrasePrompt, from: .destination, presented: try Self.key())

        let offer = try #require(Self.offer(of: destination))
        #expect(offer.notice == nil)
        #expect(offer.offersSaved)
        #expect(offer.offersRemember)
        #expect(offer.remembersByDefault)
        #expect(store.saved(try Self.password())?.isPending == false)
        #expect(Self.sent(jump) == "bastion")
        #expect(Self.sent(passphrase) == "pass")
        #expect(notes.all == [.usedSaved(.password(try Self.bastion())), .usedSaved(Self.passphrase)])
    }

    @Test("Sends the saved password at the person's request to an ssh that does not ask again for one refused")
    func usesSavedAtSSHThatAsksOnce() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, asksPasswordAgain: [])

        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        let step = secrets.useSaved(offer, from: .destination)

        #expect(Self.sent(step) == "hunter2")
        #expect(store.saved(try Self.password())?.isPending == true)
    }

    @Test("Sends the saved passphrase of one key once to each of the two ssh of a jump, reading it again before the second")
    func sendsPassphraseToEachSSH() throws {
        let store = MemorySecretStore()
        try store.put("pass", key: nil, for: Self.passphrase)
        let secrets = try Self.secrets(store)

        let jump = secrets.decide(Self.passphrasePrompt, from: .jump, presented: try Self.key())
        let destination = secrets.decide(Self.passphrasePrompt, from: .destination, presented: try Self.key(Self.otherFingerprint))

        #expect(Self.sent(jump) == "pass")
        #expect(Self.sent(destination) == "pass")
        #expect(store.reads == 2)
        #expect(store.saved(Self.passphrase)?.isPending == true)
    }

    @Test("Sends to neither ssh a saved passphrase that one of them refused")
    func refusedOnceIsRefusedForBoth() throws {
        let store = MemorySecretStore()
        try store.put("pass", key: nil, for: Self.passphrase)
        let secrets = try Self.secrets(store)

        _ = secrets.decide(Self.passphrasePrompt, from: .jump, presented: nil)
        let again = secrets.decide(Self.passphrasePrompt, from: .jump, presented: nil)
        let destination = secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)

        #expect(Self.offer(of: again)?.notice == .savedNotAccepted)
        #expect(Self.offer(of: destination)?.notice == .savedNotAccepted)
        #expect(Self.offer(of: destination)?.offersSaved == false)
    }

    @Test("Takes a password question for the account expected of the ssh that asks, compared whole, byte by byte", arguments: [
        ("root@h", PromptRequest.Origin.destination, true),
        ("root@h", .jump, false),
        ("eloy@::1", .jump, true),
        ("eloy@::1", .destination, false),
        ("eloy@[::1]", .jump, false),
        ("root@h:22", .destination, false),
        ("Root@h", .destination, false),
        ("root@H", .destination, false),
        ("root@h ", .destination, false),
        ("root@hh", .destination, false),
        ("oot@h", .destination, false),
        ("h", .destination, false),
    ])
    func takesExpectedAccount(named: String, origin: PromptRequest.Origin, isExpected: Bool) throws {
        let secrets = try Self.secrets(MemorySecretStore())

        let account = secrets.account(of: .password(account: Self.bytes(named)), from: origin)

        let expected: SecretAccount? = isExpected ? .password(origin == .destination ? try Self.destination() : try Self.bastion()) : nil
        #expect(account == expected)
    }

    @Test("Takes a passphrase question for the path of its key from either ssh, and no other question")
    func takesPassphraseAccount() throws {
        let secrets = try Self.secrets(MemorySecretStore())

        #expect(secrets.account(of: Self.passphrasePrompt, from: .destination) == Self.passphrase)
        #expect(secrets.account(of: Self.passphrasePrompt, from: .jump) == Self.passphrase)
        #expect(secrets.account(of: .passphrase(keyPath: Self.bytes("/" + String(repeating: "k", count: 99))), from: .destination) == nil)
        #expect(secrets.account(of: .serverQuestion(account: Self.bytes("root@h"), text: Self.bytes("Password: ")), from: .destination) == nil)
        #expect(secrets.account(of: .unknown(text: Self.bytes("root@h's password: ")), from: .destination) == nil)
    }

    @Test("Takes a password question of a connection without a jump for no account when the jump asks")
    func takesNoAccountOfMissingJump() throws {
        let secrets = ConnectionSecrets(
            store: MemorySecretStore(), accounts: [.destination: try Self.destination()], canSendUnasked: true,
            asksPasswordAgain: [.destination], onNote: { _ in }
        )

        #expect(secrets.account(of: Self.passwordPrompt, from: .jump) == nil)
    }

    @Test("Offers nothing, and reads nothing, for a question that names no account expected")
    func offersNothingWithoutAccount() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store)

        let step = secrets.decide(.password(account: Self.bytes("admin@h")), from: .destination, presented: try Self.key())

        let offer = try #require(Self.offer(of: step))
        #expect(offer.account == nil)
        #expect(offer.notice == nil)
        #expect(!offer.offersSaved)
        #expect(!offer.offersRemember)
        #expect(!offer.remembersByDefault)
        #expect(store.reads == 0)
    }

    @Test("Starts with remembering chosen only when something was saved for the account")
    func remembersByDefaultWhenSaved() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), isPending: true, for: try Self.password())
        let secrets = try Self.secrets(store)

        let saved = Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key()))
        let unsaved = Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: try Self.key()))

        #expect(saved?.notice == .savedFailedLastTime)
        #expect(saved?.offersRemember == true)
        #expect(saved?.remembersByDefault == true)
        #expect(unsaved?.offersRemember == true)
        #expect(unsaved?.remembersByDefault == false)
    }

    @Test("Asks again with remembering chosen after the person chose it, at every ssh, and not for an empty answer")
    func keepsRememberingChosen() throws {
        let secrets = try Self.secrets(MemorySecretStore())
        let first = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)))

        secrets.noteAnswer(.remember([]), outcome: .answer([]), to: Self.passphrasePrompt, offer: first, from: .destination)
        let afterEmpty = Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil))
        secrets.noteAnswer(.remember(Self.bytes("wrong")), outcome: .answer(Self.bytes("wrong")), to: Self.passphrasePrompt, offer: first, from: .destination)
        let again = Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil))
        let atJump = Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .jump, presented: nil))
        let otherAccount = Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key()))

        #expect(!first.remembersByDefault)
        #expect(afterEmpty?.remembersByDefault == false)
        #expect(again?.remembersByDefault == true)
        #expect(atJump?.remembersByDefault == true)
        #expect(otherAccount?.offersRemember == true)
        #expect(otherAccount?.remembersByDefault == false)
    }

    @Test("Asks again without remembering chosen after the person typed without it, though something was saved")
    func keepsRememberingNotChosen() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), isPending: true, for: try Self.password())
        let secrets = try Self.secrets(store)
        let first = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))

        secrets.noteAnswer(.text(Self.bytes("typed")), outcome: .answer(Self.bytes("typed")), to: Self.passwordPrompt, offer: first, from: .destination)
        let again = Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key()))

        #expect(first.remembersByDefault)
        #expect(again?.offersRemember == true)
        #expect(again?.remembersByDefault == false)
    }

    @Test("Never starts with remembering chosen where it is not offered, whatever the person chose before")
    func neverChosenWhereNotOffered() throws {
        let secrets = try Self.secrets(MemorySecretStore())
        let withKey = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))

        secrets.noteAnswer(.remember(Self.bytes("typed")), outcome: .answer(Self.bytes("typed")), to: Self.passwordPrompt, offer: withKey, from: .destination)
        let withoutKey = Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: nil))

        #expect(withKey.offersRemember)
        #expect(withoutKey?.offersRemember == false)
        #expect(withoutKey?.remembersByDefault == false)
    }

    @Test("Offers the saved password for another key once the person accepted its fingerprint, at the ssh that asked about it only")
    func offersAfterAcceptance() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        try store.put("bastion", key: try Self.key(), for: .password(try Self.bastion()))
        let secrets = try Self.secrets(store, notes: notes)
        let other = try Self.key(Self.otherFingerprint)

        let before = Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: other))
        let question = Self.hostKeyPrompt(Self.otherFingerprint)
        secrets.noteAnswer(.accept, outcome: PromptOutcome(prompt: question, reply: .accept), to: question, offer: .nothing, from: .destination)
        let after = Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: other))
        let atJump = Self.offer(of: secrets.decide(.password(account: Self.bytes("eloy@::1")), from: .jump, presented: other))

        #expect(before?.notice == .otherHostKey)
        #expect(before?.offersSaved == false)
        #expect(after?.notice == .otherHostKey)
        #expect(after?.offersSaved == true)
        #expect(atJump?.offersSaved == false)
        #expect(notes.all == [.otherHostKey(try Self.password()), .otherHostKey(.password(try Self.bastion()))])
    }

    @Test("Takes no fingerprint for accepted when the person declined the key or the answer did not reach ssh")
    func acceptsOnlyAccepted() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store)
        let question = Self.hostKeyPrompt(Self.otherFingerprint)

        secrets.noteAnswer(.decline, outcome: PromptOutcome(prompt: question, reply: .decline), to: question, offer: .nothing, from: .destination)
        secrets.noteAnswer(.accept, outcome: .end(.cancelled), to: question, offer: .nothing, from: .destination)
        let offer = Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key(Self.otherFingerprint)))

        #expect(offer?.offersSaved == false)
    }

    @Test("Marks the saved one and gives the secret it read when the person asks for it where it was offered")
    func usesSavedWhenOffered() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, canSendUnasked: false, notes: notes)

        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        let step = secrets.useSaved(offer, from: .destination)
        let again = Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key()))

        #expect(offer.offersSaved)
        #expect(Self.sent(step) == "hunter2")
        #expect(store.saved(try Self.password())?.isPending == true)
        #expect(notes.all.first == .usedSaved(try Self.password()))
        #expect(again?.notice == .savedNotAccepted)
    }

    @Test("Gives nothing for the saved one where it was not offered")
    func usesNothingNotOffered() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(Self.otherFingerprint), for: try Self.password())
        let secrets = try Self.secrets(store)

        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        let step = secrets.useSaved(offer, from: .destination)

        #expect(!offer.offersSaved)
        #expect(Self.sent(step) == nil)
        #expect(Self.offer(of: step)?.offersSaved == false)
        #expect(store.saved(try Self.password())?.isPending == false)
    }

    @Test("Asks again without offering the saved one when it cannot mark it at the person's request")
    func asksAgainWhenButtonCannotMark() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, canSendUnasked: false)

        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        store.failsSaving = true
        let step = secrets.useSaved(offer, from: .destination)

        let again = try #require(Self.offer(of: step))
        #expect(!again.offersSaved)
        #expect(again.offersRemember)
        #expect(store.saved(try Self.password())?.isPending == false)
    }

    @Test("Once established, takes the mark away from what it sent, for the same key")
    func clearsMarkWhenEstablished() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, notes: notes)
        _ = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())

        secrets.connectionEstablished()

        #expect(store.saved(try Self.password())?.isPending == false)
        #expect(store.saved(try Self.password())?.hostKey == (try Self.key()))
        #expect(store.secret(try Self.password()) == "hunter2")
        #expect(notes.all == [.usedSaved(try Self.password())])
    }

    @Test("Once established, binds the saved password the person chose for another key to the key presented")
    func bindsToNewKeyWhenEstablished() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, notes: notes)
        let other = try Self.key(Self.otherFingerprint)
        let question = Self.hostKeyPrompt(Self.otherFingerprint)
        secrets.noteAnswer(.accept, outcome: PromptOutcome(prompt: question, reply: .accept), to: question, offer: .nothing, from: .destination)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: other)))
        _ = secrets.useSaved(offer, from: .destination)

        secrets.connectionEstablished()

        #expect(store.saved(try Self.password())?.hostKey == other)
        #expect(store.saved(try Self.password())?.isPending == false)
        #expect(store.secret(try Self.password()) == "hunter2")
        #expect(notes.all.last == .saved(try Self.password()))
    }

    @Test("Once established, keeps what was typed to be remembered, a password with the key presented and a passphrase with none")
    func keepsRememberedWhenEstablished() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        let secrets = try Self.secrets(store, notes: notes)
        let password = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        let passphrase = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: try Self.key())))
        secrets.noteAnswer(.remember(Self.bytes("typed")), outcome: .answer(Self.bytes("typed")), to: Self.passwordPrompt, offer: password, from: .destination)
        secrets.noteAnswer(.remember(Self.bytes("phrase")), outcome: .answer(Self.bytes("phrase")), to: Self.passphrasePrompt, offer: passphrase, from: .destination)

        #expect(store.saves == 0)
        secrets.connectionEstablished()

        #expect(store.secret(try Self.password()) == "typed")
        #expect(store.saved(try Self.password())?.hostKey == (try Self.key()))
        #expect(store.saved(try Self.password())?.isPending == false)
        #expect(store.secret(Self.passphrase) == "phrase")
        #expect(store.saved(Self.passphrase)?.hostKey == nil)
        #expect(Set(notes.all) == [.saved(try Self.password()), .saved(Self.passphrase)])
    }

    @Test("Keeps nothing typed to be remembered where remembering was not offered, nor when the answer did not reach ssh")
    func keepsNothingNotOffered() throws {
        let store = MemorySecretStore()
        let secrets = try Self.secrets(store)
        let unknownKey = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: nil)))
        let passphrase = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)))
        secrets.noteAnswer(.remember(Self.bytes("typed")), outcome: .answer(Self.bytes("typed")), to: Self.passwordPrompt, offer: unknownKey, from: .destination)
        secrets.noteAnswer(.remember(Self.bytes("a\nb")), outcome: .end(.unsendableAnswer), to: Self.passphrasePrompt, offer: passphrase, from: .destination)

        secrets.connectionEstablished()

        #expect(!unknownKey.offersRemember)
        #expect(store.allBytes.isEmpty)
    }

    @Test("Once established, removes what was saved when the person typed another without keeping it")
    func removesWhenTypedWithoutRemembering() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("old", key: try Self.key(), isPending: true, for: try Self.password())
        let secrets = try Self.secrets(store, notes: notes)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        secrets.noteAnswer(.text(Self.bytes("new")), outcome: .answer(Self.bytes("new")), to: Self.passwordPrompt, offer: offer, from: .destination)

        secrets.connectionEstablished()

        #expect(store.bytes(try Self.password()) == nil)
        #expect(notes.all == [.removed(try Self.password())])
    }

    @Test("Once established, removes nothing saved for typed text where keeping it was not offered")
    func removesNothingWithoutOffer() throws {
        let store = MemorySecretStore()
        try store.put("old", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: nil)))
        secrets.noteAnswer(.text(Self.bytes("new")), outcome: .answer(Self.bytes("new")), to: Self.passwordPrompt, offer: offer, from: .destination)
        secrets.noteAnswer(.remember(Self.bytes("new")), outcome: .answer(Self.bytes("new")), to: Self.passwordPrompt, offer: offer, from: .destination)

        secrets.connectionEstablished()

        #expect(!offer.offersRemember)
        #expect(store.secret(try Self.password()) == "old")
    }

    @Test("Once established, changes nothing for an empty answer, typed or to be kept, nor lets it replace the answer before", arguments: [
        PromptReply.text([]), .remember([]),
    ])
    func emptyAnswerChangesNothing(empty: PromptReply) throws {
        let store = MemorySecretStore()
        try store.put("old", key: nil, isPending: true, for: Self.passphrase)
        try store.put("saved", key: try Self.key(), isPending: true, for: try Self.password())
        let secrets = try Self.secrets(store)
        let passphrase = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)))
        let password = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        secrets.noteAnswer(empty, outcome: .answer([]), to: Self.passphrasePrompt, offer: passphrase, from: .destination)
        secrets.noteAnswer(.remember(Self.bytes("typed")), outcome: .answer(Self.bytes("typed")), to: Self.passwordPrompt, offer: password, from: .destination)
        secrets.noteAnswer(empty, outcome: .answer([]), to: Self.passwordPrompt, offer: password, from: .destination)

        secrets.connectionEstablished()

        #expect(passphrase.offersRemember)
        #expect(store.secret(Self.passphrase) == "old")
        #expect(store.saved(Self.passphrase)?.isPending == true)
        #expect(store.secret(try Self.password()) == "typed")
    }

    @Test("Once established, leaves the mark of a saved secret sent that came back refused")
    func keepsMarkOfRefused() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store)
        _ = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        _ = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())

        secrets.connectionEstablished()

        #expect(store.saved(try Self.password())?.isPending == true)
    }

    @Test("Answers with the saved one at the person's request only if the store still holds what this connection read, or that with its own mark")
    func usesSavedOnlyIfUnchanged() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let one = try Self.secrets(store, canSendUnasked: false)
        let two = try Self.secrets(store, canSendUnasked: false)

        let first = try #require(Self.offer(of: one.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        let second = try #require(Self.offer(of: two.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        let sentByOne = one.useSaved(first, from: .destination)
        let sentByTwo = two.useSaved(second, from: .destination)

        #expect(first.offersSaved && second.offersSaved)
        #expect(Self.sent(sentByOne) == "hunter2")
        #expect(Self.sent(sentByTwo) == nil)
        #expect(Self.offer(of: sentByTwo)?.offersSaved == false)
        #expect(Self.offer(of: sentByTwo)?.offersRemember == true)
    }

    @Test("Answers with the saved passphrase at the person's request for both ssh of a jump, though the first one marked it")
    func usesSavedPassphraseTwice() throws {
        let store = MemorySecretStore()
        try store.put("pass", key: nil, for: Self.passphrase)
        let secrets = try Self.secrets(store, canSendUnasked: false)

        let jump = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .jump, presented: nil)))
        let atJump = secrets.useSaved(jump, from: .jump)
        let destination = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)))
        let atDestination = secrets.useSaved(destination, from: .destination)

        #expect(Self.sent(atJump) == "pass")
        #expect(destination.offersSaved)
        #expect(Self.sent(atDestination) == "pass")
    }

    @Test("Sends nothing at the person's request when what is saved was changed, removed or cannot be read since it was read", arguments: 0..<3)
    func usesNothingChanged(change: Int) throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, canSendUnasked: false, notes: notes)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        switch change {
        case 0:
            try store.put("changed", key: try Self.key(), for: try Self.password())
        case 1:
            try store.remove(try Self.password())
        default:
            store.failsReading = true
        }

        let step = secrets.useSaved(offer, from: .destination)

        #expect(Self.sent(step) == nil)
        #expect(Self.offer(of: step)?.offersSaved == false)
        #expect(store.saved(try Self.password())?.isPending != true)
        #expect(!notes.all.contains(.usedSaved(try Self.password())))
        #expect(notes.all.contains(.storeFailed(try Self.password(), MemorySecretStore.failure)) == (change == 2))
    }

    @Test("Once established, removes nothing for typed text when nothing was saved for the account")
    func removesNothingUnsaved() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        let secrets = try Self.secrets(store, notes: notes)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        try store.put("other window", key: try Self.key(), for: try Self.password())
        secrets.noteAnswer(.text(Self.bytes("new")), outcome: .answer(Self.bytes("new")), to: Self.passwordPrompt, offer: offer, from: .destination)

        secrets.connectionEstablished()

        #expect(store.secret(try Self.password()) == "other window")
        #expect(notes.all.isEmpty)
    }

    @Test("Once established, does what the last answer for an account says")
    func lastAnswerWins() throws {
        let store = MemorySecretStore()
        try store.put("old", key: try Self.key(), isPending: true, for: try Self.password())
        let secrets = try Self.secrets(store)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        secrets.noteAnswer(.remember(Self.bytes("first")), outcome: .answer(Self.bytes("first")), to: Self.passwordPrompt, offer: offer, from: .destination)
        secrets.noteAnswer(.remember(Self.bytes("second")), outcome: .answer(Self.bytes("second")), to: Self.passwordPrompt, offer: offer, from: .destination)

        secrets.connectionEstablished()

        #expect(store.secret(try Self.password()) == "second")
    }

    @Test("Changes nothing saved when the connection is not established")
    func changesNothingUnestablished() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)))
        _ = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        secrets.noteAnswer(.remember(Self.bytes("phrase")), outcome: .answer(Self.bytes("phrase")), to: Self.passphrasePrompt, offer: offer, from: .destination)

        #expect(store.saved(try Self.password())?.isPending == true)
        #expect(store.bytes(Self.passphrase) == nil)
    }

    @Test("Tells a failure of the store once established, and goes on with the other accounts")
    func goesOnAfterStoreFailure() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("old", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, notes: notes)
        let password = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key(Self.otherFingerprint))))
        let passphrase = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)))
        secrets.noteAnswer(.text(Self.bytes("new")), outcome: .answer(Self.bytes("new")), to: Self.passwordPrompt, offer: password, from: .destination)
        secrets.noteAnswer(.remember(Self.bytes("phrase")), outcome: .answer(Self.bytes("phrase")), to: Self.passphrasePrompt, offer: passphrase, from: .destination)
        store.failsRemoving = true

        secrets.connectionEstablished()

        #expect(store.secret(try Self.password()) == "old")
        #expect(store.secret(Self.passphrase) == "phrase")
        #expect(notes.all.contains(.storeFailed(try Self.password(), MemorySecretStore.failure)))
        #expect(notes.all.contains(.saved(Self.passphrase)))
    }

    @Test("Asks with nothing saved, once, when what is saved cannot be read, and leaves it as it is")
    func asksWhenUnreadable() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        store.plant([9, 9, 9], for: try Self.password())
        let secrets = try Self.secrets(store, notes: notes)

        let first = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        let second = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        secrets.noteAnswer(.text(Self.bytes("typed")), outcome: .answer(Self.bytes("typed")), to: Self.passwordPrompt, offer: second, from: .destination)
        secrets.connectionEstablished()

        for offer in [first, second] {
            #expect(offer.notice == nil)
            #expect(!offer.offersSaved)
            #expect(offer.offersRemember)
            #expect(!offer.remembersByDefault)
        }
        #expect(store.reads == 1)
        #expect(store.bytes(try Self.password()) == [9, 9, 9])
        #expect(notes.all == [.storeFailed(try Self.password(), .malformed)])
    }

    private static func prompt(of account: SecretAccount) -> SSHPrompt {
        account == passphrase ? passphrasePrompt : passwordPrompt
    }

    private static func savedAccounts() throws -> [SecretAccount] {
        [try password(), passphrase]
    }

    @Test("Once established, writes back nothing the person forgot after it was sent, and says nothing of it", arguments: [0, 1])
    func writesNothingForgottenAfterSending(which: Int) throws {
        let account = try Self.savedAccounts()[which]
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: account)
        let secrets = try Self.secrets(store, notes: notes)
        let sent = secrets.decide(Self.prompt(of: account), from: .destination, presented: try Self.key())
        try store.remove(account)

        secrets.connectionEstablished()

        #expect(Self.sent(sent) == "hunter2")
        #expect(store.bytes(account) == nil)
        #expect(notes.all == [.usedSaved(account)])
    }

    @Test("Once established, binds to the new key no saved password the person forgot after choosing it, and says nothing of it")
    func bindsNothingForgotten() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, notes: notes)
        let question = Self.hostKeyPrompt(Self.otherFingerprint)
        secrets.noteAnswer(.accept, outcome: PromptOutcome(prompt: question, reply: .accept), to: question, offer: .nothing, from: .destination)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key(Self.otherFingerprint))))
        let sent = secrets.useSaved(offer, from: .destination)
        try store.remove(try Self.password())

        secrets.connectionEstablished()

        #expect(Self.sent(sent) == "hunter2")
        #expect(store.bytes(try Self.password()) == nil)
        #expect(!notes.all.contains(.saved(try Self.password())))
    }

    @Test("Sends to the second ssh of a jump no saved passphrase the person forgot after the first got it, and writes or removes nothing for it")
    func sendsNothingForgottenToSecondSSH() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("pass", key: nil, for: Self.passphrase)
        let secrets = try Self.secrets(store, notes: notes)

        let jump = secrets.decide(Self.passphrasePrompt, from: .jump, presented: nil)
        try store.remove(Self.passphrase)
        let destination = secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)
        let offer = try #require(Self.offer(of: destination))
        secrets.noteAnswer(.text(Self.bytes("typed")), outcome: .answer(Self.bytes("typed")), to: Self.passphrasePrompt, offer: offer, from: .destination)
        secrets.connectionEstablished()

        #expect(Self.sent(jump) == "pass")
        #expect(offer.notice == nil)
        #expect(!offer.offersSaved)
        #expect(offer.offersRemember)
        #expect(store.bytes(Self.passphrase) == nil)
        #expect(notes.all == [.usedSaved(Self.passphrase)])
    }

    @Test("Sends at a second question no saved password the person forgot after the first one, and writes it back nowhere")
    func sendsNothingForgottenAtSecondQuestion() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store)
        store.failsSaving = true
        let first = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        store.failsSaving = false
        try store.remove(try Self.password())

        let second = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        secrets.connectionEstablished()

        #expect(Self.offer(of: first)?.offersSaved == false)
        #expect(Self.sent(second) == nil)
        #expect(Self.offer(of: second)?.offersSaved == false)
        #expect(store.bytes(try Self.password()) == nil)
    }

    @Test("Sends at a second question what this connection read and nobody changed, reading it again first")
    func sendsUnchangedAtSecondQuestion() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store)
        store.failsSaving = true
        _ = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        store.failsSaving = false

        let second = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())

        #expect(Self.sent(second) == "hunter2")
        #expect(store.reads == 2)
        #expect(store.saved(try Self.password())?.isPending == true)
    }

    @Test("Once established, keeps nothing typed to be remembered, nor removes anything, when what was saved changed or was forgotten since it was read", arguments: [0, 1])
    func keepsNothingWhenChanged(change: Int) throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("old", key: try Self.key(), isPending: true, for: try Self.password())
        try store.put("old phrase", key: nil, isPending: true, for: Self.passphrase)
        let secrets = try Self.secrets(store, notes: notes)
        let password = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        let passphrase = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)))
        secrets.noteAnswer(.remember(Self.bytes("typed")), outcome: .answer(Self.bytes("typed")), to: Self.passwordPrompt, offer: password, from: .destination)
        secrets.noteAnswer(.text(Self.bytes("other phrase")), outcome: .answer(Self.bytes("other phrase")), to: Self.passphrasePrompt, offer: passphrase, from: .destination)
        if change == 0 {
            try store.remove(try Self.password())
            try store.put("another window", key: nil, for: Self.passphrase)
        } else {
            try store.put("another window", key: try Self.key(), for: try Self.password())
            try store.remove(Self.passphrase)
        }

        secrets.connectionEstablished()

        #expect(store.secret(try Self.password()) == (change == 0 ? nil : "another window"))
        #expect(store.secret(Self.passphrase) == (change == 0 ? "another window" : nil))
        let unwanted: [SecretNote] = [.saved(try Self.password()), .removed(Self.passphrase)]
        #expect(!notes.all.contains(where: unwanted.contains))
    }

    @Test("Once established, writes nothing over what another connection saved after this one sent its saved one")
    func writesNothingOverAnotherConnection() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store, notes: notes)
        _ = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key(Self.otherFingerprint))
        let question = Self.hostKeyPrompt(Self.otherFingerprint)
        secrets.noteAnswer(.accept, outcome: PromptOutcome(prompt: question, reply: .accept), to: question, offer: .nothing, from: .destination)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key(Self.otherFingerprint))))
        let sent = secrets.useSaved(offer, from: .destination)
        try store.put("another window", key: try Self.key(), for: try Self.password())

        secrets.connectionEstablished()

        #expect(Self.sent(sent) == "hunter2")
        #expect(store.secret(try Self.password()) == "another window")
        #expect(store.saved(try Self.password())?.hostKey == (try Self.key()))
        #expect(!notes.all.contains(.saved(try Self.password())))
    }

    @Test("Once established, removes nothing, and says nothing, for typed text when nothing was saved before nor since")
    func removesNothingNeverSaved() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        let secrets = try Self.secrets(store, notes: notes)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())))
        secrets.noteAnswer(.text(Self.bytes("new")), outcome: .answer(Self.bytes("new")), to: Self.passwordPrompt, offer: offer, from: .destination)

        secrets.connectionEstablished()

        #expect(offer.offersRemember)
        #expect(store.allBytes.isEmpty)
        #expect(notes.all.isEmpty)
    }

    @Test("Once established, keeps what was typed to be remembered after a question that saw the saved one forgotten")
    func keepsTypedAfterForgotten() throws {
        let store = MemorySecretStore()
        let notes = Notes()
        try store.put("pass", key: nil, for: Self.passphrase)
        let secrets = try Self.secrets(store, notes: notes)
        _ = secrets.decide(Self.passphrasePrompt, from: .jump, presented: nil)
        try store.remove(Self.passphrase)
        let offer = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)))
        secrets.noteAnswer(.remember(Self.bytes("new phrase")), outcome: .answer(Self.bytes("new phrase")), to: Self.passphrasePrompt, offer: offer, from: .destination)

        secrets.connectionEstablished()

        #expect(store.secret(Self.passphrase) == "new phrase")
        #expect(notes.all.last == .saved(Self.passphrase))
    }

    @Test("Forgets every account given, and tells whether all of them went")
    func forgets() throws {
        let store = MemorySecretStore()
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        try store.put("pass", key: nil, for: Self.passphrase)

        let forgotten = store.forget([try Self.password(), Self.passphrase])
        try store.put("again", key: nil, for: Self.passphrase)
        store.failsRemoving = true
        let failed = store.forget([Self.passphrase])

        #expect(forgotten)
        #expect(store.bytes(try Self.password()) == nil)
        #expect(!failed)
        #expect(store.secret(Self.passphrase) == "again")
    }

    @Test("Forgets under the lock every connection writes with: what a connection is writing back when it is forgotten does not come back")
    func forgetsUnderCommonLock() throws {
        let entered = Latch<Bool>()
        let release = Latch<Bool>()
        let saves = OSAllocatedUnfairLock(initialState: 0)
        let store = MemorySecretStore(onSave: { _ in
            if saves.withLock({ $0 += 1; return $0 }) == 2 {
                entered.set(true)
                _ = release.wait(until: Date().addingTimeInterval(30))
            }
        })
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store)
        _ = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        let established = Latch<Bool>()
        let forgotten = Latch<Bool>()

        Thread.detachNewThread {
            secrets.connectionEstablished()
            established.set(true)
        }
        try #require(entered.wait(until: Date().addingTimeInterval(30)) == true)
        let account = try Self.password()
        Thread.detachNewThread {
            forgotten.set(store.forget([account]))
        }
        let forgottenWhileHeld = forgotten.wait(until: Date().addingTimeInterval(1))
        release.set(true)

        #expect(forgottenWhileHeld == nil)
        #expect(established.wait(until: Date().addingTimeInterval(30)) == true)
        #expect(forgotten.wait(until: Date().addingTimeInterval(30)) == true)
        #expect(store.bytes(try Self.password()) == nil)
    }

    @Test("Reads, decides and marks under one lock for every connection: one that comes while another marks sees the mark and asks")
    func lockSpansConnections() throws {
        let entered = Latch<Bool>()
        let release = Latch<Bool>()
        let first = OSAllocatedUnfairLock(initialState: true)
        let store = MemorySecretStore { _ in
            let isFirst = first.withLock { isFirst in
                defer { isFirst = false }
                return isFirst
            }
            if isFirst {
                entered.set(true)
                _ = release.wait(until: Date().addingTimeInterval(30))
            }
        }
        try store.put("hunter2", key: try Self.key(), for: try Self.password())
        let one = try Self.secrets(store)
        let two = try Self.secrets(store)
        let steps = OSAllocatedUnfairLock<[String: ConnectionSecrets.Step]>(initialState: [:])
        let done = Latch<Bool>()
        let presented = try Self.key()

        Thread.detachNewThread {
            let step = one.decide(Self.passwordPrompt, from: .destination, presented: presented)
            steps.withLock { $0["one"] = step }
        }
        try #require(entered.wait(until: Date().addingTimeInterval(30)) == true)
        Thread.detachNewThread {
            let step = two.decide(Self.passwordPrompt, from: .destination, presented: presented)
            steps.withLock { $0["two"] = step }
            done.set(true)
        }
        Thread.sleep(forTimeInterval: 0.2)
        release.set(true)
        try #require(done.wait(until: Date().addingTimeInterval(30)) == true)

        let taken = steps.withLock { $0 }
        #expect(Self.sent(try #require(taken["one"])) == "hunter2")
        #expect(Self.offer(of: try #require(taken["two"]))?.notice == .savedFailedLastTime)
    }

    @Test("Shows nothing of a secret it read or was given when it is described, reflected or dumped")
    func showsNothing() throws {
        let store = MemorySecretStore()
        try store.put("hunter2-saved", key: try Self.key(), for: try Self.password())
        let secrets = try Self.secrets(store)
        _ = secrets.decide(Self.passwordPrompt, from: .destination, presented: try Self.key())
        let offer = try #require(Self.offer(of: secrets.decide(Self.passphrasePrompt, from: .destination, presented: nil)))
        secrets.noteAnswer(.remember(Self.bytes("hunter2-typed")), outcome: .answer(Self.bytes("hunter2-typed")), to: Self.passphrasePrompt, offer: offer, from: .destination)
        var dumped = ""
        dump(secrets, to: &dumped)

        let shown = [String(describing: secrets), String(reflecting: secrets), dumped]
        let hidden = shown.allSatisfy { !$0.contains("hunter2") && !$0.contains("104") }
        #expect(hidden, "\(shown)")
        #expect(dumped == "- Core.ConnectionSecrets #0\n")
    }
}
