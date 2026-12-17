// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Why a directory could not be shown, in terms a pane can explain.
public enum BrowseFailure: Error, Equatable, Sendable {
    case notFound
    case accessDenied

    /// macOS did not let the app into the folder: the person said no, or it needs Full Disk Access.
    case privacyDenied

    case notADirectory

    /// The server refused, with its message as text that is safe to show and no longer than fits in sight.
    case refused(message: String)

    /// The server listed a name that is not safe to use.
    case invalidName

    /// The path is not one: typed relative on this Mac, with a NUL byte, or resolved badly by the server.
    case invalidPath

    /// The conversation with the server broke, and the connection with it.
    case connectionLost

    /// Anything else, as text that is safe to show.
    case other(String)

    /// What a download ends with when the server sends its file a few bytes at a time, again and again.
    public static let serverStalls = BrowseFailure.other(TransferRun.stallText)

    /// Creates the failure that explains an error of a directory source.
    public init(_ error: any Error) {
        switch error {
        case let failure as BrowseFailure:
            self = failure
        case SFTPError.status(let code, let message):
            switch code {
            case .noSuchFile:
                self = .notFound
            case .permissionDenied:
                self = .accessDenied
            default:
                // Also the codes that say "connection lost": sent by the server they are one more
                // refusal, since the session and its ssh are still there.
                self = .refused(message: Self.clipped(message))
            }
        case SFTPError.invalidFileName:
            self = .invalidName
        case SFTPError.invalidPath:
            self = .invalidPath
        case is SFTPError, is TransportError, is DecodeError:
            // Whatever else breaks the conversation also ends the connection: the session closes it.
            self = .connectionLost
        case WorkerError.shutDown:
            // A worker is shut down with the connection whose source it runs.
            self = .connectionLost
        case let error as POSIXError:
            switch error.code {
            case .ENOENT:
                self = .notFound
            case .EACCES:
                self = .accessDenied
            case .EPERM:
                self = .privacyDenied
            case .ENOTDIR:
                self = .notADirectory
            default:
                self = .other(String(cString: strerror(error.code.rawValue)))
            }
        default:
            self = .other(Self.clipped(Array(String(describing: error).utf8)))
        }
    }

    // As much of a text as fits in sight, on one line: the server chooses how long its messages are.
    private static func clipped(_ bytes: [UInt8]) -> String {
        ClippedLines(displaying: bytes).lines.joined(separator: " ")
    }
}
