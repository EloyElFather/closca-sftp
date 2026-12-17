// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// What `record.json` holds about one copy.
///
/// The file is JSON with English keys. Sizes and times go as whole numbers, exact up to `UInt64.max`; the path and the
/// name as base64 of their bytes; dates as seconds since 2001, as `Date` keeps them. Of the attributes of the server, the
/// size, the owner, the permissions and the times are kept; the vendor ones are not. Reading takes it as input that may
/// be broken: a size limit first, then each field by its rules, and anything it does not know is left aside.
public struct EditRecord: Equatable, Sendable {
    /// The version of the files this app writes and reads.
    public static let version = 1

    /// The most bytes a record is read with.
    public static let maxBytes = 64 * 1_024

    /// Where a copy is in its life.
    public enum State: Equatable, Sendable {
        /// Its file is being downloaded: nobody has opened it yet.
        case downloading
        /// Its file is open for editing.
        case open
        /// An upload began: how the file of the server was before, and how it will be once it ends.
        case uploading(before: FileAttributes, after: FileAttributes)
    }

    /// The server the file is on.
    public var server: ServerIdentity

    /// The real path of the file on the server, as REALPATH gave it.
    public var remotePath: [UInt8]

    /// The name of the row, which the file of the copy has: `file/<name>`.
    public var name: FileName

    public var state: State

    /// How the file of the server was, by the FSTAT of the file opened at the last download or upload.
    public var remote: FileAttributes

    /// Whether each save is uploaded without asking.
    public var uploadsOnSave: Bool

    /// When the file was opened.
    public var opened: Date

    /// When it was last uploaded, if ever.
    public var uploaded: Date?

    /// Creates a record from its parts.
    public init(
        server: ServerIdentity, remotePath: [UInt8], name: FileName, state: State, remote: FileAttributes,
        uploadsOnSave: Bool, opened: Date, uploaded: Date? = nil
    ) {
        self.server = server
        self.remotePath = remotePath
        self.name = name
        self.state = state
        self.remote = remote
        self.uploadsOnSave = uploadsOnSave
        self.opened = opened
        self.uploaded = uploaded
    }

    /// Returns the bytes of `record.json` for this record.
    public func encoded() -> [UInt8] {
        let file = File(
            version: Self.version,
            server: .init(
                account: .init(server.account),
                jump: server.jump.map(File.Account.init),
                hostKey: server.hostKey.map { .init(type: $0.type, fingerprint: $0.fingerprint) }
            ),
            remotePath: Data(remotePath),
            name: Data(name.bytes),
            state: .init(state),
            remote: .init(remote),
            uploadsOnSave: uploadsOnSave,
            opened: opened,
            uploaded: uploaded
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Only a date that is not a number could fail, and no clock gives one.
        return (try? encoder.encode(file)).map { Array($0) } ?? []
    }

    /// Reads the bytes of `record.json`.
    ///
    /// - Throws: `EditRecordError` for anything that is not a record of this version within its limits.
    public init(decoding bytes: [UInt8]) throws {
        guard bytes.count <= Self.maxBytes else {
            throw EditRecordError.tooLarge
        }
        let data = Data(bytes)
        let decoder = JSONDecoder()
        guard let found = try? decoder.decode(Header.self, from: data).version, found >= 1 else {
            throw EditRecordError.malformed
        }
        guard found == Self.version else {
            throw EditRecordError.newerVersion
        }
        guard let file = try? decoder.decode(File.self, from: data) else {
            throw EditRecordError.malformed
        }
        guard let name = FileName(Array(file.name)) else {
            throw EditRecordError.invalidName
        }
        let path = Array(file.remotePath)
        guard !path.isEmpty else {
            throw EditRecordError.emptyPath
        }
        // What REALPATH gives: absolute, without a NUL and within the length a session takes.
        guard path.first == 0x2F, !path.contains(0), path.count <= SFTPSession.maxPathLength else {
            throw EditRecordError.malformed
        }
        self.init(
            server: ServerIdentity(
                account: try file.server.account.account(),
                jump: try file.server.jump?.account(),
                hostKey: try file.server.hostKey?.key()
            ),
            remotePath: path,
            name: name,
            state: try file.state.state(),
            remote: file.remote.attributes,
            uploadsOnSave: file.uploadsOnSave,
            opened: file.opened,
            uploaded: file.uploaded
        )
    }
}

/// Why a `record.json` was not read.
public enum EditRecordError: Error, Equatable, Sendable {
    /// It has more than `EditRecord.maxBytes` bytes.
    case tooLarge
    /// It is not JSON, or a field is missing or does not pass its rules.
    case malformed
    /// It was written by a newer app.
    case newerVersion
    /// The name is not a safe file name.
    case invalidName
    /// The path is empty.
    case emptyPath
}

// MARK: - The file

private struct Header: Decodable {
    let version: Int
}

private struct File: Codable {
    struct Account: Codable {
        let user: String
        let host: String
        let port: UInt16

        init(_ account: ServerAccount) {
            user = account.user
            host = account.host
            port = account.port
        }

        func account() throws -> ServerAccount {
            do {
                return try ServerAccount(user: user, host: host, port: port)
            } catch {
                throw EditRecordError.malformed
            }
        }
    }

    struct HostKey: Codable {
        let type: String
        let fingerprint: String

        func key() throws -> PresentedHostKey {
            do {
                return try PresentedHostKey(type: Array(type.utf8), fingerprint: Array(fingerprint.utf8))
            } catch {
                throw EditRecordError.malformed
            }
        }
    }

    struct Server: Codable {
        let account: Account
        let jump: Account?
        let hostKey: HostKey?
    }

    struct Owner: Codable {
        let user: UInt32
        let group: UInt32
    }

    struct Times: Codable {
        let accessed: UInt32
        let modified: UInt32
    }

    struct Attributes: Codable {
        let size: UInt64?
        let owner: Owner?
        let permissions: UInt32?
        let times: Times?

        init(_ attributes: FileAttributes) {
            size = attributes.size
            owner = attributes.owner.map { Owner(user: $0.userID, group: $0.groupID) }
            permissions = attributes.permissions
            times = attributes.times.map { Times(accessed: $0.accessed, modified: $0.modified) }
        }

        var attributes: FileAttributes {
            FileAttributes(
                size: size,
                owner: owner.map { .init(userID: $0.user, groupID: $0.group) },
                permissions: permissions,
                times: times.map { .init(accessed: $0.accessed, modified: $0.modified) }
            )
        }
    }

    struct State: Codable {
        let kind: String
        let before: Attributes?
        let after: Attributes?

        init(_ state: EditRecord.State) {
            switch state {
            case .downloading:
                kind = "downloading"
                before = nil
                after = nil
            case .open:
                kind = "open"
                before = nil
                after = nil
            case .uploading(let old, let new):
                kind = "uploading"
                before = Attributes(old)
                after = Attributes(new)
            }
        }

        func state() throws -> EditRecord.State {
            switch kind {
            case "downloading":
                return .downloading
            case "open":
                return .open
            case "uploading":
                guard let before, let after else {
                    throw EditRecordError.malformed
                }
                return .uploading(before: before.attributes, after: after.attributes)
            default:
                throw EditRecordError.malformed
            }
        }
    }

    let version: Int
    let server: Server
    let remotePath: Data
    let name: Data
    let state: State
    let remote: Attributes
    let uploadsOnSave: Bool
    let opened: Date
    let uploaded: Date?
}
