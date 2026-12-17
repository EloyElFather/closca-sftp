// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The error thrown when a connection through `ssh` could not be established.
public struct ConnectionError: Error, Equatable, Sendable {
    /// Why the connection could not be established.
    public enum Reason: Equatable, Sendable {
        /// The askpass helper is not where it was said to be, so `ssh` could not ask anything.
        case helperMissing

        /// The person did not trust the key of the server.
        case hostKeyRejected

        /// The person gave up at a question.
        case cancelled

        /// `ssh` did not take the fingerprint the person accepted: the key is not the one shown.
        case hostKeyNotAccepted

        /// An answer could not reach `ssh` whole, so it was not sent.
        case unsendableAnswer

        /// The program that asked is not the helper of this app, the app changed on disk while it was connecting, or
        /// the code hash of the helper could not be read, so nothing was launched.
        case helperNotTrusted

        /// The server presented a key the known hosts do not hold for it, while they hold another: `ssh` refused it.
        ///
        /// Known by comparing the key `ssh` was shown with the known hosts, never from what `ssh` wrote.
        case hostKeyChanged

        /// The server refused the login.
        case permissionDenied

        /// The server does not offer SFTP.
        case noSFTPSubsystem

        /// The server could not be reached over the network.
        case unreachable

        /// What came through the connection is not SFTP.
        case notSFTP

        /// The server dropped the connection as it began. It is what a server does for a while
        /// to an address with many failed attempts, though it can have other causes.
        case connectionReset

        /// `ssh` failed for a reason this program does not tell apart.
        case sshFailed

        /// The configuration of `ssh` gives nothing to connect with, so the connection was not tried.
        case configurationRejected(ResolveError)

        /// Turns the reason a question ended the connection into the reason the connection failed.
        init(_ end: PromptEnd) {
            switch end {
            case .hostKeyRejected:
                self = .hostKeyRejected
            case .cancelled:
                self = .cancelled
            case .hostKeyNotAccepted:
                self = .hostKeyNotAccepted
            case .unsendableAnswer:
                self = .unsendableAnswer
            case .helperNotTrusted:
                self = .helperNotTrusted
            }
        }
    }

    /// Why the connection could not be established.
    public let reason: Reason

    /// How `ssh` ended, or `nil` if it was never launched or had not ended two seconds later.
    public let exit: ProcessExit?

    /// The last lines `ssh` wrote to its error output, as bytes. Part of them may come
    /// from the server: they go through `String(displaying:)` before a person sees them.
    public let lines: [[UInt8]]

    /// Which of the two servers of a connection the reason is about: the destination, or the jump on the way.
    public let origin: PromptRequest.Origin

    /// The key the server presented, when the reason is that it is not the one the known hosts hold; `nil` otherwise.
    public let presentedKey: PresentedHostKey?

    /// Creates the error of a connection, about the destination unless it says otherwise.
    init(
        reason: Reason,
        exit: ProcessExit?,
        lines: [[UInt8]],
        origin: PromptRequest.Origin = .destination,
        presentedKey: PresentedHostKey? = nil
    ) {
        self.reason = reason
        self.exit = exit
        self.lines = lines
        self.origin = origin
        self.presentedKey = presentedKey
    }

    /// Tells why `ssh` failed, by how it ended and the last thing it wrote.
    ///
    /// It only serves to explain a failure that has already happened. All of the text
    /// may come from the server, so nothing is ever allowed or refused because of it, and
    /// no reason that would have the person do something is read from it.
    static func reason(exit: ProcessExit?, lines: [[UInt8]]) -> Reason {
        // The last line is usually written by the ssh on this Mac as it ends, but not always.
        // Any server can fake these reasons before anyone has logged in: ssh writes the list
        // of algorithms a server offers as it came, line ends and all, and the text of its
        // disconnect message (measured with OpenSSH 10.5p1). A server that lets the person in
        // can also write any line last and have ssh end with 255 in silence. That the key of
        // the server changed is therefore never read from here.
        guard let last = lines.last(where: { !$0.isEmpty }) else {
            return .sshFailed
        }
        let failed = exit == .exited(failureStatus)
        if failed, last.firstRange(of: denied) != nil {
            return .permissionDenied
        }
        if last.firstRange(of: subsystemFailed) != nil {
            return .noSFTPSubsystem
        }
        if failed, last.starts(with: cannotConnect) || last.starts(with: cannotResolve) {
            return .unreachable
        }
        if failed, last.starts(with: connectionReset) {
            return .connectionReset
        }
        return .sshFailed
    }

    /// Tells why `ssh` failed and at which of the two servers, by how it ended and the last thing it wrote.
    ///
    /// Through a jump, the main `ssh` says last that the stream of the jump closed, whatever made the jump fail
    /// (measured): the reason is in what the `ssh` of the jump wrote before. Only a reason found there is put on the
    /// jump. Like `reason(exit:lines:)`, it only explains.
    static func explained(exit: ProcessExit?, lines: [[UInt8]], throughJump: Bool) -> (reason: Reason, origin: PromptRequest.Origin) {
        if throughJump, let last = lines.lastIndex(where: { !$0.isEmpty }), lines[last] == jumpClosed {
            let reason = Self.reason(exit: exit, lines: Array(lines[..<last]))
            if reason != .sshFailed {
                return (reason, .jump)
            }
        }
        return (Self.reason(exit: exit, lines: lines), .destination)
    }

    /// Tells whether the error says only that the connection closed before the SFTP greeting: what `ssh` failing does.
    static func isClosed(_ error: any Error) -> Bool {
        (error as? SFTPError) == .connectionClosed || (error as? TransportError) == .closed
    }

    /// Returns the error to report when the SFTP greeting fails: the given one, or what explains it.
    ///
    /// - Parameters:
    ///   - end: Why a question ended the connection, if one did.
    ///   - endOrigin: Which `ssh` asked that question.
    ///   - exit: How `ssh` ended.
    ///   - lines: The last lines `ssh` wrote to its error output.
    ///   - throughJump: Whether the connection goes through a jump.
    ///   - changedKey: Which `ssh` was presented a key the known hosts do not hold for its server, while they hold
    ///     another, and that key: it explains a connection that closed, unless it was ended on purpose.
    static func explaining(
        _ error: any Error,
        end: PromptEnd?,
        endOrigin: PromptRequest.Origin = .destination,
        exit: ProcessExit?,
        lines: [[UInt8]],
        throughJump: Bool = false,
        changedKey: (origin: PromptRequest.Origin, key: PresentedHostKey)? = nil
    ) -> any Error {
        let reason: Reason
        var origin = PromptRequest.Origin.destination
        var presentedKey: PresentedHostKey?
        if let end {
            // What was decided at a question is known for sure. The rest is read from text, but a changed key.
            reason = Reason(end)
            origin = endOrigin
        } else {
            switch error {
            case is DecodeError, SFTPError.unexpectedResponse, TransportError.endedMidPacket:
                reason = .notSFTP
            case SFTPError.connectionClosed, TransportError.closed:
                if let changedKey {
                    // Known by comparing keys: what ssh wrote about the key may come from any server.
                    (reason, origin, presentedKey) = (.hostKeyChanged, changedKey.origin, changedKey.key)
                } else {
                    (reason, origin) = Self.explained(exit: exit, lines: lines, throughJump: throughJump)
                }
            default:
                return error
            }
        }
        return ConnectionError(reason: reason, exit: exit, lines: lines, origin: origin, presentedKey: presentedKey)
    }

    // The status ssh ends with when the failure is its own and not of a command on the server.
    private static let failureStatus: Int32 = 255
    private static let denied = Array("Permission denied".utf8)
    private static let subsystemFailed = Array("subsystem request failed".utf8)
    private static let cannotConnect = Array("ssh: connect to host ".utf8)
    private static let cannotResolve = Array("ssh: Could not resolve hostname ".utf8)
    // What OpenSSH 10.5p1 writes last when sshd drops the connection of an address it is
    // penalising, measured on 4 Dec 2026 (11 times in 12; the 12th said "Connection closed by").
    private static let connectionReset = Array("Connection reset by ".utf8)
    // What the main ssh writes last when the stream of its jump closes, measured with OpenSSH 10.5p1 on 10 Dec 2026:
    // with a jump it has no address of the destination to name.
    private static let jumpClosed = Array("Connection closed by UNKNOWN port 65535".utf8)
}
