// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Edit record and server identity")
struct EditRecordTests {
    enum StateCase: String, CaseIterable, Sendable {
        case downloading, open, uploading
    }

    enum ServerCase: String, CaseIterable, Sendable {
        case jumpAndKey, noJump, noKey, neither
    }

    enum Break: String, CaseIterable, Sendable {
        case notAnObject, notJSON, newerVersion, versionZero, versionAsText
        case nameWithSlash, nameDotDot, nameEmpty, emptyPath, relativePath, pathWithZero, pathTooLong
        case badBase64Name, badBase64Path, negativeSize, sizePastLargest, unknownState, uploadingWithoutAfter
        case badUser, badFingerprint, uploadsOnSaveAsText

        var expected: EditRecordError {
            switch self {
            case .newerVersion:
                .newerVersion
            case .nameWithSlash, .nameDotDot, .nameEmpty:
                .invalidName
            case .emptyPath:
                .emptyPath
            default:
                .malformed
            }
        }
    }

    static let fields = ["version", "server", "remotePath", "name", "state", "remote", "uploadsOnSave", "opened"]

    static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    static let otherFingerprint = "SHA256:NuVYGFUv/vD+XeTuc7QadktiYL/rn9jB7dSQucnO1ns"

    static func key(_ fingerprint: String = fingerprint) throws -> PresentedHostKey {
        try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array(fingerprint.utf8))
    }

    static func identity(
        _ text: String = "web@intranet:22", jump: String? = "eloy@bastion:2222", key: PresentedHostKey?
    ) throws -> ServerIdentity {
        ServerIdentity(
            account: try #require(ServerAccount(text: text)),
            jump: try jump.map { try #require(ServerAccount(text: $0)) },
            hostKey: key
        )
    }

    static let full = FileAttributes(
        size: .max, owner: .init(userID: .max, groupID: 0), permissions: 0o100644,
        times: .init(accessed: 1, modified: .max)
    )

    static func record(_ state: StateCase = .open, _ server: ServerCase = .jumpAndKey) throws -> EditRecord {
        let identity = switch server {
        case .jumpAndKey: try identity(key: key())
        case .noJump: try identity(jump: nil, key: key())
        case .noKey: try identity(key: nil)
        case .neither: try identity(jump: nil, key: nil)
        }
        let recordState: EditRecord.State = switch state {
        case .downloading: .downloading
        case .open: .open
        case .uploading: .uploading(before: FileAttributes(size: 0), after: full)
        }
        return EditRecord(
            server: identity,
            remotePath: Array("/var/www/".utf8) + [0xFF, 0x2E, 0x63],
            name: try #require(FileName([0x6E, 0xFF, 0x2E, 0x63])),
            state: recordState,
            remote: state == .downloading ? FileAttributes() : full,
            uploadsOnSave: state != .uploading,
            opened: Date(timeIntervalSinceReferenceDate: 818_965_552.778979),
            uploaded: state == .downloading ? nil : Date(timeIntervalSinceReferenceDate: 818_965_600.123456)
        )
    }

    static func object(_ record: EditRecord) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(record.encoded())) as? [String: Any])
    }

    static func bytes(_ object: Any) throws -> [UInt8] {
        Array(try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }

    static func base64(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    static func broken(_ kind: Break) throws -> [UInt8] {
        var object = try object(try record(.uploading))
        var server = try #require(object["server"] as? [String: Any])
        var remote = try #require(object["remote"] as? [String: Any])
        var state = try #require(object["state"] as? [String: Any])
        switch kind {
        case .notAnObject:
            return Array("[1, 2]".utf8)
        case .notJSON:
            return Array("hola".utf8)
        case .newerVersion:
            object["version"] = 2
        case .versionZero:
            object["version"] = 0
        case .versionAsText:
            object["version"] = "1"
        case .nameWithSlash:
            object["name"] = base64("a/b")
        case .nameDotDot:
            object["name"] = base64("..")
        case .nameEmpty:
            object["name"] = ""
        case .emptyPath:
            object["remotePath"] = ""
        case .relativePath:
            object["remotePath"] = base64("var/www/index.html")
        case .pathWithZero:
            object["remotePath"] = Data(Array("/var/www/".utf8) + [0, 0x61]).base64EncodedString()
        case .pathTooLong:
            object["remotePath"] = Data([0x2F] + [UInt8](repeating: 0x61, count: SFTPSession.maxPathLength)).base64EncodedString()
        case .badBase64Name:
            object["name"] = "!!!"
        case .badBase64Path:
            object["remotePath"] = "not base64!"
        case .negativeSize:
            remote["size"] = -1
        case .sizePastLargest:
            remote["size"] = 123_456_789_012_345
            let text = String(decoding: try bytes(object.merging(["remote": remote]) { $1 }), as: UTF8.self)
            return Array(text.replacingOccurrences(of: "123456789012345", with: "18446744073709551616").utf8)
        case .unknownState:
            state["kind"] = "sending"
        case .uploadingWithoutAfter:
            state["after"] = nil
        case .badUser:
            var account = try #require(server["account"] as? [String: Any])
            account["user"] = "-oProxyCommand=x"
            server["account"] = account
        case .badFingerprint:
            var hostKey = try #require(server["hostKey"] as? [String: Any])
            hostKey["fingerprint"] = "SHA256:short"
            server["hostKey"] = hostKey
        case .uploadsOnSaveAsText:
            object["uploadsOnSave"] = "yes"
        }
        object["server"] = server
        object["remote"] = remote
        object["state"] = state
        return try bytes(object)
    }

    @Test("Reads back a record in each state, with or without a jump and a key, sizes up to the largest", arguments: StateCase.allCases, ServerCase.allCases)
    func readsBack(state: StateCase, server: ServerCase) throws {
        let record = try Self.record(state, server)

        let read = try EditRecord(decoding: record.encoded())

        #expect(read == record)
    }

    @Test("Writes the keys of the format, with the path and the name in base64")
    func writesKeys() throws {
        let record = try Self.record()

        let object = try Self.object(record)

        #expect(Set(object.keys) == Set(Self.fields + ["uploaded"]))
        #expect(object["version"] as? Int == EditRecord.version)
        #expect(object["remotePath"] as? String == Data(record.remotePath).base64EncodedString())
        #expect(object["name"] as? String == Data(record.name.bytes).base64EncodedString())
    }

    @Test("Refuses a broken record with its reason", arguments: Break.allCases)
    func refusesBroken(kind: Break) throws {
        let bytes = try Self.broken(kind)

        #expect(throws: kind.expected) {
            try EditRecord(decoding: bytes)
        }
    }

    @Test("Refuses a record that leaves out a field it needs", arguments: fields)
    func refusesMissingField(field: String) throws {
        var object = try Self.object(try Self.record())
        object[field] = nil

        let bytes = try Self.bytes(object)

        #expect(throws: EditRecordError.malformed) {
            try EditRecord(decoding: bytes)
        }
    }

    @Test("Ignores fields it does not know")
    func ignoresUnknownFields() throws {
        let record = try Self.record(.uploading)
        var object = try Self.object(record)
        object["colour"] = "red"
        var server = try #require(object["server"] as? [String: Any])
        server["port"] = 22
        object["server"] = server

        let read = try EditRecord(decoding: try Self.bytes(object))

        #expect(read == record)
    }

    @Test("Reads a record of exactly the most bytes, and refuses one byte more before reading it")
    func refusesTooLarge() throws {
        let encoded = try Self.record().encoded()
        let padding = EditRecord.maxBytes - encoded.count

        let read = try EditRecord(decoding: encoded + [UInt8](repeating: 0x20, count: padding))

        #expect(read == (try Self.record()))
        #expect(throws: EditRecordError.tooLarge) {
            try EditRecord(decoding: encoded + [UInt8](repeating: 0x20, count: padding + 1))
        }
    }

    @Test("Tells the same server only when both keys are known and equal")
    func tellsSameServer() throws {
        let known = try Self.identity(key: Self.key())

        #expect(known.sameServer(as: try Self.identity(key: Self.key())))
        #expect(!known.sameServer(as: try Self.identity(key: nil)))
        #expect(!(try Self.identity(key: nil)).sameServer(as: known))
        #expect(!(try Self.identity(key: nil)).sameServer(as: try Self.identity(key: nil)))
        #expect(!known.sameServer(as: try Self.identity(key: Self.key(Self.otherFingerprint))))
        #expect(!known.sameServer(as: try Self.identity(jump: nil, key: Self.key())))
        #expect(!known.sameServer(as: try Self.identity("web@intranet:2222", key: Self.key())))
    }

    @Test("Tells the same account by the account and the jump, whatever the key")
    func tellsSameAccount() throws {
        let known = try Self.identity(key: Self.key())

        #expect(known.sameAccount(as: try Self.identity(key: nil)))
        #expect(known.sameAccount(as: try Self.identity(key: Self.key(Self.otherFingerprint))))
        #expect((try Self.identity(key: nil)).sameAccount(as: try Self.identity(key: nil)))
        #expect(!known.sameAccount(as: try Self.identity(jump: nil, key: Self.key())))
        #expect(!known.sameAccount(as: try Self.identity(jump: "eloy@bastion:22", key: Self.key())))
        #expect(!known.sameAccount(as: try Self.identity("www@intranet:22", key: Self.key())))
    }
}
