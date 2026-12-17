// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// A question `ssh` asks through the askpass helper, sorted by what it is about.
///
/// The texts are bytes as `ssh` wrote them, and part of them comes from the server:
/// they go through `String(displaying:)` before a person sees them.
public enum SSHPrompt: Equatable, Sendable {
    /// `ssh` does not know the key of the server and asks whether to trust it.
    case newHostKey(HostKeyPrompt)

    /// `ssh` did not take the answer to the question about a new host key, and asks again.
    case hostKeyNotAccepted

    /// `ssh` asks for the password of this account on the server.
    case password(account: [UInt8])

    /// `ssh` asks for the passphrase that unlocks the private key in this file.
    case passphrase(keyPath: [UInt8])

    /// The server asks a question of its own, which `ssh` marks with the account in parentheses.
    case serverQuestion(account: [UInt8], text: [UInt8])

    /// `ssh` asks for a yes or a no.
    case confirmation(text: [UInt8])

    /// `ssh` shows a message and expects no answer.
    case notice(text: [UInt8])

    /// A question that is none of the others.
    case unknown(text: [UInt8])

    /// The hint `ssh` gives with a message that expects no answer.
    static let noticeHint = Array("none".utf8)

    /// The hint `ssh` gives with a question that takes a yes or a no.
    static let confirmationHint = Array("confirm".utf8)

    private static let retryPrefix = Array("Please type 'yes'".utf8)
    private static let passphrasePrefix = Array("Enter passphrase for key '".utf8)
    private static let passphraseSuffix = Array("': ".utf8)
    private static let passwordSuffix = Array("'s password: ".utf8)
    private static let accountEnd = Array(") ".utf8)

    /// Sorts a question by its text and by the hint `ssh` puts in `SSH_ASKPASS_PROMPT`.
    public init(text: [UInt8], hint: [UInt8]) {
        if !hint.isEmpty {
            // The hint is set by ssh itself, not by the server, so it counts for more than the text.
            if hint == Self.noticeHint {
                self = .notice(text: text)
            } else if hint == Self.confirmationHint {
                self = .confirmation(text: text)
            } else {
                self = .unknown(text: text)
            }
        } else if text.first == UInt8(ascii: "(") {
            // ssh puts the account in parentheses in front of whatever the server asks, and in
            // front of nothing else. Looking at it first is what keeps a server from passing
            // its text for a question of ssh's own.
            if let end = text.firstRange(of: Self.accountEnd) {
                self = .serverQuestion(account: Array(text[1..<end.lowerBound]), text: Array(text[end.upperBound...]))
            } else {
                self = .unknown(text: text)
            }
        } else if text.starts(with: Self.retryPrefix) {
            self = .hostKeyNotAccepted
        } else if let hostKey = HostKeyPrompt(text: text) {
            self = .newHostKey(hostKey)
        } else if let keyPath = Self.name(in: text, after: Self.passphrasePrefix, before: Self.passphraseSuffix) {
            self = .passphrase(keyPath: keyPath)
        } else if let account = Self.name(in: text, after: [], before: Self.passwordSuffix) {
            self = .password(account: account)
        } else {
            self = .unknown(text: text)
        }
    }

    // Returns what a one-line text has between a fixed start and a fixed end, if it is not empty.
    private static func name(in text: [UInt8], after prefix: [UInt8], before suffix: [UInt8]) -> [UInt8]? {
        guard text.count > prefix.count + suffix.count,
              text.starts(with: prefix),
              text.suffix(suffix.count).elementsEqual(suffix),
              !text.contains(UInt8(ascii: "\n"))
        else {
            return nil
        }
        return Array(text[prefix.count..<(text.count - suffix.count)])
    }
}

/// A question of `ssh` together with how many times it has been asked in this connection, and by which `ssh`.
public struct PromptRequest: Equatable, Sendable {
    /// Which of the two `ssh` of a connection asks: the one that goes to the destination, or the one of the jump.
    public enum Origin: Equatable, Hashable, Sendable {
        case destination, jump
    }

    /// What a question says about the secret saved for its account.
    public enum Notice: Equatable, Sendable {
        /// The server presents another key than the one the password was saved with, or the app does not know which.
        case otherHostKey

        /// The saved secret was sent in this connection and the question came back: it was not accepted.
        case savedNotAccepted

        /// The saved secret was sent in an earlier connection that never got established.
        case savedFailedLastTime
    }

    /// The question.
    public let prompt: SSHPrompt

    /// 1 the first time this `ssh` asks the question; more when the earlier answer was not good.
    public let attempt: Int

    /// The `ssh` that asks, known by the parent of the helper that brought the question, never by its text.
    public let origin: Origin

    /// What the question says about the saved secret, or `nil` if it says nothing.
    public let notice: Notice?

    /// Whether the saved secret may be the answer (`PromptReply.useSaved`).
    public let offersSaved: Bool

    /// Whether what is typed may be kept in the keychain once the connection is established (`PromptReply.remember`).
    public let offersRemember: Bool

    /// Whether keeping it starts chosen: as the person last left it in this connection, or because something was saved.
    public let remembersByDefault: Bool

    /// Creates a request of the `ssh` given, the one that goes to the destination if none is, offering nothing saved.
    init(
        prompt: SSHPrompt,
        attempt: Int,
        origin: Origin = .destination,
        notice: Notice? = nil,
        offersSaved: Bool = false,
        offersRemember: Bool = false,
        remembersByDefault: Bool = false
    ) {
        self.prompt = prompt
        self.attempt = attempt
        self.origin = origin
        self.notice = notice
        self.offersSaved = offersSaved
        self.offersRemember = offersRemember
        self.remembersByDefault = remembersByDefault
    }
}
