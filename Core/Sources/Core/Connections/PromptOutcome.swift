// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// What a person replied to a question of `ssh`.
///
/// It shows only which reply it is when printed or dumped, never what was typed.
public enum PromptReply: Equatable, Sendable, CustomReflectable {
    /// Yes: trust the key, or allow what is asked.
    case accept

    /// No: do not trust the key, or do not allow what is asked.
    case decline

    /// What was typed: a password, a passphrase or the answer to another question.
    case text([UInt8])

    /// What was typed, to be kept in the keychain once the connection is established; if the question did not
    /// offer it (`PromptRequest.offersRemember`), it is only typed text.
    case remember([UInt8])

    /// The secret saved for the account; if the question did not offer it (`PromptRequest.offersSaved`), the
    /// connection is given up.
    case useSaved

    /// Give up the connection.
    case cancel

    /// Shows which reply it is, without what was typed.
    public var customMirror: Mirror {
        // Not as an enum without children: Swift Testing crashes building the cases of a test that takes replies (seen).
        Mirror(self, children: ["reply": name])
    }

    private var name: String {
        switch self {
        case .accept: "accept"
        case .decline: "decline"
        case .text: "text"
        case .remember: "remember"
        case .useSaved: "useSaved"
        case .cancel: "cancel"
        }
    }
}

/// Why a question ended the connection instead of getting an answer.
enum PromptEnd: Equatable, Sendable {
    /// The person did not trust the key of the server.
    case hostKeyRejected

    /// The person gave up, or the reply was not of the kind the question takes.
    case cancelled

    /// `ssh` did not take the fingerprint it was answered with.
    case hostKeyNotAccepted

    /// The answer could not reach `ssh` whole.
    case unsendableAnswer

    /// Whoever sent a message is not the helper of this app, or the app changed on disk while it was connecting.
    case helperNotTrusted
}

/// What is done with the reply to a question of `ssh`.
enum PromptOutcome: Equatable {
    /// Hand these bytes to `ssh` as the answer.
    case answer([UInt8])

    /// Tell `ssh` not to trust the key of the server.
    case rejectHostKey

    /// Tell `ssh` that the answer is no.
    case refuse

    /// Answer nothing and end the connection.
    case end(PromptEnd)

    /// The longest answer `ssh` reads from the helper, in bytes.
    static let maxAnswerLength = 1023

    /// Decides what is done with a reply, which depends on the question it replies to.
    init(prompt: SSHPrompt, reply: PromptReply) {
        switch prompt {
        case .newHostKey(let hostKey):
            switch reply {
            case .accept:
                // The fingerprint and not "yes": ssh goes on only if the key of this
                // connection is the very one that was shown.
                self = .answer(hostKey.fingerprint)
            case .decline:
                self = .rejectHostKey
            case .text, .remember, .useSaved, .cancel:
                self = .end(.cancelled)
            }
        case .hostKeyNotAccepted:
            // ssh would take a "yes" here and trust a key that is not the one shown.
            self = .end(.hostKeyNotAccepted)
        case .password, .passphrase, .serverQuestion, .unknown:
            switch reply {
            case .text(let typed), .remember(let typed):
                self = Self.reachesWhole(typed) ? .answer(typed) : .end(.unsendableAnswer)
            case .accept, .decline, .useSaved, .cancel:
                // The saved secret is answered with by the askpass server, only where it was offered.
                self = .end(.cancelled)
            }
        case .confirmation:
            switch reply {
            case .accept:
                self = .answer([])
            case .decline:
                self = .refuse
            case .text, .remember, .useSaved, .cancel:
                self = .end(.cancelled)
            }
        case .notice:
            self = .answer([])
        }
    }

    // ssh reads up to 1023 bytes and stops at the first end of line or NUL. Anything
    // else would reach it cut short, and it would send a password that is not the one typed.
    private static func reachesWhole(_ answer: [UInt8]) -> Bool {
        answer.count <= maxAnswerLength
            && !answer.contains { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") || $0 == 0 }
    }
}
