// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// A question `ssh` asks the person while it connects, ready to show.
///
/// Every text in it has gone through `String(displaying:)`, and whatever the server can
/// write at length is cut down to what fits in sight.
public struct PromptQuestion: Equatable, Sendable, Identifiable {
    /// What is asked.
    public enum Kind: Equatable, Sendable {
        /// Whether to trust the key of a server this Mac does not know.
        case newHostKey(host: String?, keyType: String, fingerprint: String, otherLines: [String])

        /// The password of an account; `keySetAside` says that `ssh` set a key aside because its passphrase was left empty.
        case password(account: String, keySetAside: Bool)

        /// The passphrase of a key.
        case passphrase(keyPath: String)

        /// A question the server asks, in its own words.
        case server(ClippedLines)

        /// A question of `ssh` that this program does not recognise, as `ssh` wrote it.
        case unknown(ClippedLines)

        /// A question of `ssh` that is answered with a yes or a no.
        case confirmation(ClippedLines)
    }

    /// What a question says about the secret saved for its account, by a name the views can use without importing `Core`.
    public typealias Notice = PromptRequest.Notice

    /// Tells this question apart from the others of the same connection.
    public let id: Int

    /// What is asked.
    public let kind: Kind

    /// 1 the first time the question is asked; more when the earlier answer was not good.
    public let attempt: Int

    /// Which `ssh` asks: the one that goes to the destination, or the one of the jump on the way.
    public let origin: PromptRequest.Origin

    /// What the question says about the saved secret, or `nil` if it says nothing.
    public let notice: Notice?

    /// Whether the saved secret may be the answer (`ConnectionModel.Reply.useSaved`).
    public let offersSaved: Bool

    /// Whether what is typed may be kept in the keychain (`ConnectionModel.Reply.textToRemember`).
    public let offersRemember: Bool

    /// Whether keeping it starts chosen: as the person last left it in this connection, or because something was saved.
    public let remembersByDefault: Bool

    init(
        id: Int,
        kind: Kind,
        attempt: Int,
        origin: PromptRequest.Origin = .destination,
        notice: Notice? = nil,
        offersSaved: Bool = false,
        offersRemember: Bool = false,
        remembersByDefault: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.attempt = attempt
        self.origin = origin
        self.notice = notice
        self.offersSaved = offersSaved
        self.offersRemember = offersRemember
        self.remembersByDefault = remembersByDefault
    }

    /// Makes the question to show for what `ssh` asked, or `nil` if there is nothing to ask the person.
    init?(id: Int, request: PromptRequest, afterEmptyPassphrase: Bool) {
        let kind: Kind
        switch request.prompt {
        case .newHostKey(let hostKey):
            kind = .newHostKey(
                host: hostKey.hostNamedOnce.map { String(displaying: $0) },
                keyType: String(displaying: hostKey.keyType),
                fingerprint: String(displaying: hostKey.fingerprint),
                otherLines: hostKey.otherLines.map { String(displaying: $0) }
            )
        case .password(let account):
            kind = .password(account: String(displaying: account), keySetAside: afterEmptyPassphrase)
        case .passphrase(let keyPath):
            kind = .passphrase(keyPath: String(displaying: keyPath))
        case .serverQuestion(_, let text):
            kind = .server(ClippedLines(displaying: text))
        case .unknown(let text):
            kind = .unknown(ClippedLines(displaying: text))
        case .confirmation(let text):
            kind = .confirmation(ClippedLines(displaying: text))
        case .notice, .hostKeyNotAccepted:
            // A notice waits for no answer, and ssh ends the connection at a fingerprint it did not take.
            return nil
        }
        self.init(
            id: id,
            kind: kind,
            attempt: request.attempt,
            origin: request.origin,
            notice: request.notice,
            offersSaved: request.offersSaved,
            offersRemember: request.offersRemember,
            remembersByDefault: request.remembersByDefault
        )
    }
}
