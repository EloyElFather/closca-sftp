// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// What is told about saved secrets, for the log. None carries a secret.
public enum SecretNote: Equatable, Hashable, Sendable {
    /// The saved secret of the account was sent, marked as not yet seen to work.
    case usedSaved(SecretAccount)

    /// The same question came back after the saved secret of the account was sent: it was not accepted.
    case notAccepted(SecretAccount)

    /// The server presents another key than the one the password of the account was saved with, or the app does not know which.
    case otherHostKey(SecretAccount)

    /// What was typed for the account was kept, or the saved password was bound to the key the server presents now.
    case saved(SecretAccount)

    /// What was saved for the account was removed: the person typed another one and did not keep it.
    case removed(SecretAccount)

    /// The store failed for the account; nothing saved was sent because of it.
    case storeFailed(SecretAccount, SecretStoreError)
}

/// The saved secrets of one connection: which account each `ssh` is expected to ask for, what was read, sent and
/// refused, the fingerprints the person accepted, and what to keep once the connection is established.
///
/// Reading, deciding and marking go under one lock for every connection of the program, so that one never sends a
/// secret another has just marked. The askpass server uses it on its thread; it shows nothing of itself when dumped.
final class ConnectionSecrets: Sendable, CustomReflectable {
    /// What a question of `ssh` gets.
    enum Step {
        /// The saved secret, already marked: it is the answer, and nobody is asked.
        case send([UInt8])

        /// The person is asked, with what this offers.
        case ask(Offer)
    }

    /// What a question offers about the saved secret, and what it was decided with. It holds no secret.
    struct Offer: Equatable, Sendable {
        /// The account the question asks for, or `nil` if it names none expected.
        let account: SecretAccount?

        /// The key the server presented to the `ssh` that asks, as the policy saw it.
        let presented: PresentedHostKey?

        /// What the question says about the saved secret.
        let notice: PromptRequest.Notice?

        /// Whether the saved secret may be the answer.
        let offersSaved: Bool

        /// Whether what is typed may be kept.
        let offersRemember: Bool

        /// Whether keeping it starts chosen: as the person last left it in this connection, or because something was saved.
        let remembersByDefault: Bool

        /// Nothing offered, for a question that names no account.
        static let nothing = Offer(
            account: nil, presented: nil, notice: nil, offersSaved: false, offersRemember: false, remembersByDefault: false
        )

        /// Returns the same offer without the saved secret.
        func withoutSaved() -> Offer {
            Offer(
                account: account, presented: presented, notice: notice,
                offersSaved: false, offersRemember: offersRemember, remembersByDefault: remembersByDefault
            )
        }
    }

    // Common to every connection of the program, and to forgetting: reading, deciding and marking are never let go of in between.
    fileprivate static let storeLock = NSLock()

    private struct Sent: Hashable {
        let origin: PromptRequest.Origin
        let account: SecretAccount
    }

    // What the account was answered with last.
    private enum Answer {
        // The saved secret, as it was read, and the key the server presented then.
        case sentSaved(SavedSecret, presented: PresentedHostKey?)

        // Typed: the secret to keep and the key presented then, or nothing to keep.
        case typed(kept: [UInt8]?, presented: PresentedHostKey?)
    }

    private struct State {
        // What each account had saved, as this connection first read it: `nil` for nothing or unreadable, and from
        // when the store was seen changed by somebody else.
        var known: [SecretAccount: SavedSecret?] = [:]
        // What the store held for each account the last time this connection read it or wrote to it, mark and all.
        var seen: [SecretAccount: SavedSecret?] = [:]
        // The pairs of ssh and account whose saved secret was sent. No limit: it is never forgotten.
        var sent: Set<Sent> = []
        // The accounts whose saved secret came back refused in this connection.
        var failed: Set<SecretAccount> = []
        // The fingerprint the person accepted for a key of each ssh.
        var accepted: [PromptRequest.Origin: String] = [:]
        var answers: [SecretAccount: Answer] = [:]
        var toldOtherKey: Set<SecretAccount> = []
    }

    private let store: any SecretStore
    private let accounts: [PromptRequest.Origin: ServerAccount]
    private let canSendUnasked: Bool
    private let asksPasswordAgain: Set<PromptRequest.Origin>
    private let onNote: @Sendable (SecretNote) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Creates the secrets of a connection.
    ///
    /// - Parameters:
    ///   - store: Where the secrets are.
    ///   - accounts: The account each `ssh` was given, as the app resolved it: the destination, and the bastion if there is a jump.
    ///   - canSendUnasked: Whether a saved secret may be sent without asking.
    ///   - asksPasswordAgain: The `ssh` that ask again for a password they were refused, so that a saved one that
    ///     fails is seen: only to these may a saved password be sent without asking. Passphrases go to any.
    ///   - onNote: Is told, on the thread that decides and once the lock of every connection is let go, what was
    ///     done with saved secrets.
    init(
        store: any SecretStore,
        accounts: [PromptRequest.Origin: ServerAccount],
        canSendUnasked: Bool,
        asksPasswordAgain: Set<PromptRequest.Origin>,
        onNote: @escaping @Sendable (SecretNote) -> Void
    ) {
        self.store = store
        self.accounts = accounts
        self.canSendUnasked = canSendUnasked
        self.asksPasswordAgain = asksPasswordAgain
        self.onNote = onNote
    }

    /// Returns the account a question asks the secret of: for a password, the account that `ssh` was given, named
    /// whole as `user@host`; for a passphrase, the path of its key. `nil` for any other question or account.
    func account(of prompt: SSHPrompt, from origin: PromptRequest.Origin) -> SecretAccount? {
        switch prompt {
        case .password(let named):
            // ssh names the account it was given, without the port and without brackets (measured).
            guard let expected = accounts[origin], named == Array("\(expected.user)@\(expected.host)".utf8) else {
                return nil
            }
            return .password(expected)
        case .passphrase(let keyPath):
            return SecretAccount(keyPath: keyPath)
        default:
            return nil
        }
    }

    /// Decides what a question gets; the saved secret it sends has been marked before this returns.
    func decide(_ prompt: SSHPrompt, from origin: PromptRequest.Origin, presented: PresentedHostKey?) -> Step {
        guard let account = account(of: prompt, from: origin) else {
            return .ask(.nothing)
        }
        return underStoreLock { notes in
            var (saved, isFirstRead) = known(account, notes: &notes)
            let pair = Sent(origin: origin, account: account)
            let (alreadySent, refusedNow, accepted) = state.withLock { state in
                let refusedNow = state.sent.contains(pair) && state.failed.insert(account).inserted
                return (state.sent.contains(pair) || state.failed.contains(account), refusedNow, state.accepted[origin])
            }
            if refusedNow {
                notes.append(.notAccepted(account))
            }
            // A password goes unasked only to an ssh that would ask again if it failed; a wrong passphrase reaches no server.
            let canSend = canSendUnasked && (!Self.isPassword(account) || asksPasswordAgain.contains(origin))
            func decision(with saved: SavedSecret?) -> SavedSecretPolicy.Decision {
                SavedSecretPolicy.decide(SavedSecretPolicy.Situation(
                    prompt: prompt, account: account, saved: saved, presented: presented,
                    acceptedFingerprint: accepted, alreadySent: alreadySent, canSendUnasked: canSend
                ))
            }
            var decided = decision(with: saved)
            // Read again before sending what was read before: the person may have forgotten it since, or another
            // connection changed it. Then nothing is sent, and it is taken as nothing saved.
            if decided == .send, !isFirstRead, !stillHeld(account, notes: &notes) {
                saved = nil
                decided = decision(with: nil)
            }
            switch decided {
            case .send:
                // The policy sends only what is saved.
                if let saved, mark(saved, for: account, from: origin, presented: presented, notes: &notes) {
                    return .send(saved.secret)
                }
                return .ask(Offer(
                    account: account, presented: presented, notice: nil,
                    offersSaved: false, offersRemember: true, remembersByDefault: true
                ))
            case .ask(let notice, let offersSaved, let offersRemember):
                if notice == .otherHostKey, state.withLock({ $0.toldOtherKey.insert(account).inserted }) {
                    notes.append(.otherHostKey(account))
                }
                // Keeping starts as the person left it the last time they typed for the account in this
                // connection; before that, chosen if something was saved.
                let lastChoice: Bool? = state.withLock { state in
                    if case .typed(let kept, _) = state.answers[account] {
                        return kept != nil
                    }
                    return nil
                }
                return .ask(Offer(
                    account: account, presented: presented, notice: notice, offersSaved: offersSaved,
                    offersRemember: offersRemember, remembersByDefault: offersRemember && (lastChoice ?? (saved != nil))
                ))
            }
        }
    }

    /// Answers with the saved secret, as it was read when the question was decided, if the question offered it and
    /// the store still holds just that, or that with the mark this connection put: marked first, or not at all.
    /// Otherwise (another connection marked it, or it was changed, removed or cannot be read) the question is asked
    /// again without offering it.
    func useSaved(_ offer: Offer, from origin: PromptRequest.Origin) -> Step {
        guard offer.offersSaved, let account = offer.account else {
            return .ask(offer.withoutSaved())
        }
        return underStoreLock { notes in
            // Read again: the person may have taken minutes, and the lock was let go meanwhile.
            guard let saved = state.withLock({ $0.known[account] ?? nil }), let current = reread(account, notes: &notes) else {
                return .ask(offer.withoutSaved())
            }
            let markedHere = state.withLock { state in state.sent.contains { $0.account == account } }
            guard current == saved || (markedHere && current == saved.marked(true)),
                  mark(saved, for: account, from: origin, presented: offer.presented, notes: &notes)
            else {
                return .ask(offer.withoutSaved())
            }
            return .send(saved.secret)
        }
    }

    /// Notes what a question was answered with, once it is known what reaches `ssh`: the fingerprint of a key the
    /// person accepted, or what was typed for an account, kept only where keeping it was offered.
    func noteAnswer(
        _ reply: PromptReply,
        outcome: PromptOutcome,
        to prompt: SSHPrompt,
        offer: Offer,
        from origin: PromptRequest.Origin
    ) {
        guard case .answer = outcome else {
            return
        }
        if case .newHostKey(let hostKey) = prompt, reply == .accept {
            state.withLock { $0.accepted[origin] = String(decoding: hostKey.fingerprint, as: UTF8.self) }
        }
        // Typed where nothing could be kept changes nothing saved; nor does an empty answer, which for a
        // passphrase means "leave this key aside", and is no secret.
        guard let account = offer.account, offer.offersRemember else {
            return
        }
        switch reply {
        case .text(let typed) where !typed.isEmpty:
            state.withLock { $0.answers[account] = .typed(kept: nil, presented: offer.presented) }
        case .remember(let typed) where !typed.isEmpty:
            state.withLock { $0.answers[account] = .typed(kept: typed, presented: offer.presented) }
        default:
            break
        }
    }

    /// Does, once the connection is established, what the last answer of each account says: the saved secret sent
    /// loses its mark and is bound to the key presented; what was typed to be kept is saved; and what was saved and
    /// typed over without keeping it is removed. Each only if the store still holds what this connection read or
    /// marked: what was forgotten or changed meanwhile is left as it is, and nothing is told of it. A failure of the
    /// store is told and breaks nothing.
    func connectionEstablished() {
        underStoreLock { notes in
            let (answers, known) = state.withLock { ($0.answers, $0.known) }
            for (account, answer) in answers {
                switch answer {
                case .sentSaved(let saved, let presented):
                    // A saved secret that came back refused never passes for good, whatever ssh did after it.
                    guard !state.withLock({ $0.failed.contains(account) }) else {
                        continue
                    }
                    // Only over the mark this connection put: what was forgotten or changed since is not written back.
                    guard reread(account, notes: &notes) == saved.marked(true) else {
                        continue
                    }
                    let hostKey = Self.isPassword(account) ? presented : saved.hostKey
                    if let bound = try? SavedSecret(secret: saved.secret, hostKey: hostKey, isPending: false),
                       write(bound, for: account, notes: &notes), hostKey != saved.hostKey {
                        notes.append(.saved(account))
                    }
                case .typed(let kept?, let presented):
                    guard stillHeld(account, notes: &notes) else {
                        continue
                    }
                    if let typed = try? SavedSecret(secret: kept, hostKey: Self.isPassword(account) ? presented : nil, isPending: false),
                       write(typed, for: account, notes: &notes) {
                        notes.append(.saved(account))
                    }
                case .typed(nil, _):
                    guard case .some(.some) = known[account], stillHeld(account, notes: &notes) else {
                        continue
                    }
                    do throws(SecretStoreError) {
                        try store.remove(account)
                        notes.append(.removed(account))
                    } catch {
                        notes.append(.storeFailed(account, error))
                    }
                }
            }
        }
    }

    /// Shows no field: it may hold secrets.
    var customMirror: Mirror {
        Mirror(self, children: [:])
    }

    // Runs with the lock of every connection held, and tells what it noted once the lock is let go.
    private func underStoreLock<Result>(_ body: (inout [SecretNote]) -> Result) -> Result {
        var notes: [SecretNote] = []
        let result = Self.storeLock.withLock { body(&notes) }
        notes.forEach(onNote)
        return result
    }

    // What the account had saved as this connection first read it, and whether it was read just now, with the store
    // lock held, because it had not been.
    private func known(_ account: SecretAccount, notes: inout [SecretNote]) -> (saved: SavedSecret?, isFirstRead: Bool) {
        if let known = state.withLock({ $0.known[account] }) {
            return (known, false)
        }
        let saved: SavedSecret?
        do throws(SecretStoreError) {
            saved = try store.read(account)
        } catch {
            notes.append(.storeFailed(account, error))
            saved = nil
        }
        state.withLock { state in
            state.known[account] = .some(saved)
            state.seen[account] = .some(saved)
        }
        return (saved, true)
    }

    // Reads the store again and tells whether it holds just what this connection last read or wrote for the account.
    // If not, the account is taken as having nothing saved from now on, and what the store holds is what was seen last.
    private func stillHeld(_ account: SecretAccount, notes: inout [SecretNote]) -> Bool {
        let current = reread(account, notes: &notes)
        return state.withLock { state in
            guard state.seen[account] == .some(current) else {
                state.known[account] = .some(nil)
                state.seen[account] = .some(current)
                return false
            }
            return true
        }
    }

    // What the store holds for the account now, or `nil` if nothing, or if it cannot be read.
    private func reread(_ account: SecretAccount, notes: inout [SecretNote]) -> SavedSecret? {
        do throws(SecretStoreError) {
            return try store.read(account)
        } catch {
            notes.append(.storeFailed(account, error))
            return nil
        }
    }

    // Marks the saved secret as sent and not yet seen to work, and only if that worked notes it as sent.
    private func mark(
        _ saved: SavedSecret,
        for account: SecretAccount,
        from origin: PromptRequest.Origin,
        presented: PresentedHostKey?,
        notes: inout [SecretNote]
    ) -> Bool {
        guard write(saved.marked(true), for: account, notes: &notes) else {
            return false
        }
        state.withLock { state in
            state.seen[account] = .some(saved.marked(true))
            state.sent.insert(Sent(origin: origin, account: account))
            state.answers[account] = .sentSaved(saved, presented: presented)
        }
        notes.append(.usedSaved(account))
        return true
    }

    private func write(_ saved: SavedSecret, for account: SecretAccount, notes: inout [SecretNote]) -> Bool {
        do throws(SecretStoreError) {
            try store.save(saved, for: account)
            return true
        } catch {
            notes.append(.storeFailed(account, error))
            return false
        }
    }

    private static func isPassword(_ account: SecretAccount) -> Bool {
        if case .password = account {
            return true
        }
        return false
    }
}

extension SecretStore {
    /// Removes what is saved for each account, and tells whether all of them went.
    ///
    /// It takes the lock every connection reads, marks and writes saved secrets with, so that no connection writes
    /// back what was just forgotten: one that is writing finishes first, and one that comes after sees it gone.
    public func forget(_ accounts: [SecretAccount]) -> Bool {
        ConnectionSecrets.storeLock.withLock {
            accounts.map { account in (try? remove(account)) != nil }.allSatisfy { $0 }
        }
    }
}
