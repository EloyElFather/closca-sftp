// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Decides, for a question of `ssh`, whether a saved secret is sent without asking, and what the question offers.
enum SavedSecretPolicy {
    typealias Notice = PromptRequest.Notice

    /// What is known when a question comes.
    struct Situation {
        /// The question.
        var prompt: SSHPrompt

        /// The account the question asks the secret of, or `nil` if it does not name the one expected.
        var account: SecretAccount?

        /// What is saved for that account, as this connection first read it, or `nil` if nothing is.
        var saved: SavedSecret?

        /// The key the server presented to the `ssh` that asks, or `nil` if it is not known.
        var presented: PresentedHostKey?

        /// The fingerprint the person accepted in this connection for a key of that `ssh`, if they accepted one.
        var acceptedFingerprint: String?

        /// Whether the saved secret was already sent in this connection and came back refused.
        var alreadySent: Bool

        /// Whether a saved secret may be sent without asking: only with the helper required, this app protected and sealed.
        var canSendUnasked: Bool
    }

    /// What is done with the question.
    enum Decision: Equatable {
        /// Mark the saved secret and send it, without asking.
        case send

        /// Ask, with this notice, offering the saved secret or not, and offering to remember what is typed or not.
        case ask(Notice?, offersSaved: Bool, offersRemember: Bool)
    }

    /// Decides what is done with the question: nothing is ever sent unless every condition holds.
    static func decide(_ situation: Situation) -> Decision {
        let isPassphrase: Bool
        switch (situation.prompt, situation.account) {
        case (.password, .password?):
            isPassphrase = false
        case (.passphrase, .passphrase?):
            isPassphrase = true
        default:
            // A question of the server, an unknown one, or one that names another account.
            return .ask(nil, offersSaved: false, offersRemember: false)
        }
        // A password is kept only with the key it goes with; a passphrase opens a key of this Mac.
        let canRemember = isPassphrase || situation.presented != nil
        guard let saved = situation.saved else {
            return .ask(nil, offersSaved: false, offersRemember: canRemember)
        }
        if situation.alreadySent {
            return .ask(.savedNotAccepted, offersSaved: false, offersRemember: canRemember)
        }
        if saved.isPending {
            return .ask(.savedFailedLastTime, offersSaved: false, offersRemember: canRemember)
        }
        if !isPassphrase {
            guard let presented = situation.presented else {
                return .ask(.otherHostKey, offersSaved: false, offersRemember: false)
            }
            if saved.hostKey != presented {
                // The fingerprint the person accepted is the one that reached the app, as ssh showed it.
                return .ask(.otherHostKey, offersSaved: situation.acceptedFingerprint == presented.fingerprint, offersRemember: true)
            }
        }
        return situation.canSendUnasked ? .send : .ask(nil, offersSaved: true, offersRemember: true)
    }
}
