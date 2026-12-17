// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Test("Decodes VERSION without extensions")
func decodesVersionWithoutExtensions() throws {
    let response = try Response(decoding: [0x02, 0x00, 0x00, 0x00, 0x03])
    #expect(response == .version(3, extensions: []))
}

@Test("Decodes VERSION with its extension pairs, in order")
func decodesVersionWithExtensions() throws {
    let packet: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x03]
        + [0x00, 0x00, 0x00, 0x12] + Array("limits@openssh.com".utf8)
        + [0x00, 0x00, 0x00, 0x01, 0x31]
        + [0x00, 0x00, 0x00, 0x09] + Array("copy-data".utf8)
        + [0x00, 0x00, 0x00, 0x00]

    let response = try Response(decoding: packet)

    #expect(response == .version(3, extensions: [
        ExtensionPair(name: Array("limits@openssh.com".utf8), data: [0x31]),
        ExtensionPair(name: Array("copy-data".utf8), data: []),
    ]))
}

@Test("Rejects VERSION with an extension name but no data")
func versionWithHalfAnExtensionThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [0x02, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x61])
    }
}

@Test("Rejects VERSION cut inside the version number")
func versionCutShortThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [0x02, 0x00, 0x00])
    }
}

@Test("Decodes the end-of-file STATUS sent by OpenSSH")
func decodesEndOfFileStatus() throws {
    let packet: [UInt8] = [0x65, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x01]
        + [0x00, 0x00, 0x00, 0x0B] + Array("End of file".utf8)
        + [0x00, 0x00, 0x00, 0x00]

    let response = try Response(decoding: packet)

    #expect(response == .status(
        id: 4,
        code: .endOfFile,
        message: Array("End of file".utf8),
        languageTag: []
    ))
}

@Test("Decodes a STATUS with a language tag")
func decodesStatusWithLanguageTag() throws {
    let packet: [UInt8] = [0x65, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00]
        + [0x00, 0x00, 0x00, 0x02, 0x4F, 0x4B]
        + [0x00, 0x00, 0x00, 0x02, 0x65, 0x6E]

    let response = try Response(decoding: packet)

    #expect(response == .status(id: 5, code: .ok, message: [0x4F, 0x4B], languageTag: [0x65, 0x6E]))
}

@Test("Names each SFTP v3 status code", arguments: [
    (0, StatusCode.ok),
    (1, StatusCode.endOfFile),
    (2, StatusCode.noSuchFile),
    (3, StatusCode.permissionDenied),
    (4, StatusCode.failure),
    (5, StatusCode.badMessage),
    (6, StatusCode.noConnection),
    (7, StatusCode.connectionLost),
    (8, StatusCode.operationUnsupported),
] as [(UInt8, StatusCode)])
func namesStatusCodes(byte: UInt8, expected: StatusCode) throws {
    let packet: [UInt8] = [0x65, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, byte]
        + [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]

    let response = try Response(decoding: packet)

    #expect(response == .status(id: 1, code: expected, message: [], languageTag: []))
}

@Test("Keeps a status code it does not know")
func keepsUnknownStatusCode() throws {
    let packet: [UInt8] = [0x65, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x01, 0x00]
        + [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]

    let response = try Response(decoding: packet)

    #expect(response == .status(id: 1, code: StatusCode(rawValue: 256), message: [], languageTag: []))
}

@Test("Rejects a STATUS cut inside its message")
func statusCutInsideMessageThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [0x65, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x05, 0x6E, 0x6F])
    }
}

@Test("Rejects a STATUS cut inside its code")
func statusCutInsideCodeThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [0x65, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00])
    }
}

@Test("Decodes the HANDLE sent by OpenSSH")
func decodesHandle() throws {
    let response = try Response(decoding: [0x66, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00])
    #expect(response == .handle(id: 2, handle: [0x00, 0x00, 0x00, 0x00]))
}

@Test("Rejects a HANDLE that claims more bytes than the packet has")
func handleLongerThanPacketThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [0x66, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00])
    }
}

@Test("Decodes DATA as raw bytes")
func decodesData() throws {
    let response = try Response(decoding: [0x67, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x03, 0xDE, 0x00, 0xFF])
    #expect(response == .data(id: 7, data: [0xDE, 0x00, 0xFF]))
}

@Test("Ignores bytes after the last field")
func ignoresTrailingBytes() throws {
    let response = try Response(decoding: [0x66, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0xAA, 0xFF, 0xFF])
    #expect(response == .handle(id: 2, handle: [0xAA]))
}

@Test("Rejects a message type it does not know")
func unknownTypeThrows() {
    #expect(throws: DecodeError.unknownMessageType(200)) {
        try Response(decoding: [0xC8, 0x00, 0x00, 0x00, 0x01])
    }
}

@Test("Rejects a request type coming from the server", arguments: [1, 4, 11, 12, 16, 17] as [UInt8])
func requestTypeFromServerThrows(type: UInt8) {
    #expect(throws: DecodeError.unknownMessageType(type)) {
        try Response(decoding: [type, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
    }
}

@Test("Rejects an empty packet")
func emptyResponseThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [])
    }
}

@Test("Rejects a packet that ends after its type")
func responseWithoutIdThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [0x66])
    }
}

@Test("Decodes a STATUS without a language tag, as some servers send it")
func decodesStatusWithoutLanguageTag() throws {
    let response = try Response(decoding: [0x65, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x02, 0x6E, 0x6F])
    #expect(response == .status(id: 1, code: .failure, message: [0x6E, 0x6F], languageTag: []))
}

@Test("Decodes a STATUS that ends after its code")
func decodesStatusWithOnlyCode() throws {
    let response = try Response(decoding: [0x65, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x04])
    #expect(response == .status(id: 1, code: .failure, message: [], languageTag: []))
}

@Test("Rejects a STATUS cut inside its language tag")
func statusCutInsideLanguageTagThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [0x65, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x65])
    }
}

@Test("Accepts a HANDLE of 256 bytes, the longest the protocol allows")
func longestHandleIsAccepted() throws {
    let handle = [UInt8](repeating: 0x41, count: 256)
    let response = try Response(decoding: [0x66, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x01, 0x00] + handle)
    #expect(response == .handle(id: 2, handle: handle))
}

@Test("Rejects a HANDLE of 257 bytes")
func oversizedHandleThrows() {
    let handle = [UInt8](repeating: 0x41, count: 257)
    #expect(throws: DecodeError.handleTooLong) {
        try Response(decoding: [0x66, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x01, 0x01] + handle)
    }
}

@Test("Decodes the NAME that answers REALPATH")
func decodesRealPathName() throws {
    let packet: [UInt8] = [0x68, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01]
        + [0x00, 0x00, 0x00, 0x0C] + Array("/private/tmp".utf8)
        + [0x00, 0x00, 0x00, 0x0C] + Array("/private/tmp".utf8)
        + [0x00, 0x00, 0x00, 0x00]

    let response = try Response(decoding: packet)

    #expect(response == .name(id: 1, entries: [
        NameEntry(
            filename: Array("/private/tmp".utf8),
            longname: Array("/private/tmp".utf8),
            attributes: FileAttributes()
        ),
    ]))
}

@Test("Decodes every entry of a NAME, each with its own attributes")
func decodesNameWithSeveralEntries() throws {
    let packet: [UInt8] = [0x68, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x02]
        + [0x00, 0x00, 0x00, 0x09] + Array("notes.txt".utf8)
        + [0x00, 0x00, 0x00, 0x02, 0x2D, 0x72]
        + [0x00, 0x00, 0x00, 0x0F]
        + [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05]
        + [0x00, 0x00, 0x01, 0xF6, 0x00, 0x00, 0x00, 0x00]
        + [0x00, 0x00, 0x81, 0xA0]
        + [0x6B, 0x10, 0x6E, 0x6E, 0x6B, 0x10, 0x6F, 0x2D]
        + [0x00, 0x00, 0x00, 0x04] + Array("docs".utf8)
        + [0x00, 0x00, 0x00, 0x00]
        + [0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x41, 0xED]

    let response = try Response(decoding: packet)

    #expect(response == .name(id: 3, entries: [
        NameEntry(
            filename: Array("notes.txt".utf8),
            longname: [0x2D, 0x72],
            attributes: FileAttributes(
                size: 5,
                owner: .init(userID: 502, groupID: 0),
                permissions: 0o100640,
                times: .init(accessed: 1_796_238_958, modified: 1_796_239_149)
            )
        ),
        NameEntry(
            filename: Array("docs".utf8),
            longname: [],
            attributes: FileAttributes(permissions: 0o040755)
        ),
    ]))
}

@Test("Decodes a NAME without entries")
func decodesEmptyName() throws {
    let response = try Response(decoding: [0x68, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00])
    #expect(response == .name(id: 3, entries: []))
}

@Test("Keeps a file name that is not valid UTF-8 byte for byte")
func keepsNonUTF8FileName() throws {
    let packet: [UInt8] = [0x68, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01]
        + [0x00, 0x00, 0x00, 0x03, 0xFF, 0xFE, 0x41]
        + [0x00, 0x00, 0x00, 0x00]
        + [0x00, 0x00, 0x00, 0x00]

    let response = try Response(decoding: packet)

    #expect(response == .name(id: 3, entries: [
        NameEntry(filename: [0xFF, 0xFE, 0x41], longname: [], attributes: FileAttributes()),
    ]))
}

@Test("Rejects a NAME that promises more entries than there are")
func nameWithMissingEntryThrows() {
    let packet: [UInt8] = [0x68, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x02]
        + [0x00, 0x00, 0x00, 0x01, 0x61]
        + [0x00, 0x00, 0x00, 0x00]
        + [0x00, 0x00, 0x00, 0x00]
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: packet)
    }
}

@Test("Rejects a count of four billion entries with nothing behind it")
func hugeNameCountThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [0x68, 0x00, 0x00, 0x00, 0x03, 0xFF, 0xFF, 0xFF, 0xFF])
    }
}

@Test("Rejects a NAME cut inside the attributes of an entry")
func nameCutInsideAttributesThrows() {
    let packet: [UInt8] = [0x68, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01]
        + [0x00, 0x00, 0x00, 0x01, 0x61]
        + [0x00, 0x00, 0x00, 0x00]
        + [0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: packet)
    }
}

@Test("Rejects a NAME cut before the long name of an entry")
func nameWithoutLongNameThrows() {
    let packet: [UInt8] = [0x68, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01]
        + [0x00, 0x00, 0x00, 0x01, 0x61]
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: packet)
    }
}

@Test("Rejects a NAME whose entry has attribute flags it does not know")
func nameWithUnknownAttributeFlagsThrows() {
    let packet: [UInt8] = [0x68, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01]
        + [0x00, 0x00, 0x00, 0x01, 0x61]
        + [0x00, 0x00, 0x00, 0x00]
        + [0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00, 0x00]
    #expect(throws: DecodeError.unknownAttributeFlags(0x20)) {
        try Response(decoding: packet)
    }
}

@Test("Decodes ATTRS")
func decodesAttributesResponse() throws {
    let response = try Response(decoding: [0x69, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x81, 0xA4])
    #expect(response == .attributes(id: 9, attributes: FileAttributes(permissions: 0o100644)))
}

@Test("Rejects ATTRS cut inside its fields")
func attributesResponseCutShortThrows() {
    #expect(throws: DecodeError.truncated) {
        try Response(decoding: [0x69, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00])
    }
}

@Test("Has the id of the request it answers", arguments: [
    ([0x65, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x01], 4),
    ([0x66, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0xAA], 2),
    ([0x67, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x00], 7),
    ([0x68, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00], 3),
    ([0x69, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x00], 9),
] as [([UInt8], UInt32)])
func responseHasRequestID(packet: [UInt8], id: UInt32) throws {
    #expect(try Response(decoding: packet).id == id)
}

@Test("Has no id when it is VERSION")
func versionHasNoID() throws {
    #expect(try Response(decoding: [0x02, 0x00, 0x00, 0x00, 0x03]).id == nil)
}

@Test("Decodes or refuses, but never dies, for every cut and every one-byte change of a valid packet")
func survivesEveryCutAndByteChange() throws {
    let version: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x03]
        + [0x00, 0x00, 0x00, 0x01, 0x61, 0x00, 0x00, 0x00, 0x01, 0x31]
    let status: [UInt8] = [0x65, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x01]
        + [0x00, 0x00, 0x00, 0x02, 0x6F, 0x6B, 0x00, 0x00, 0x00, 0x02, 0x65, 0x6E]
    let handle: [UInt8] = [0x66, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00]
    let data: [UInt8] = [0x67, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x03, 0xDE, 0x00, 0xFF]
    let name: [UInt8] = [0x68, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x02]
        + [0x00, 0x00, 0x00, 0x01, 0x61, 0x00, 0x00, 0x00, 0x01, 0x62]
        + [0x80, 0x00, 0x00, 0x0F]
        + [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05]
        + [0x00, 0x00, 0x01, 0xF6, 0x00, 0x00, 0x00, 0x14]
        + [0x00, 0x00, 0x81, 0xA4]
        + [0x6B, 0x10, 0x6E, 0x6E, 0x6B, 0x10, 0x6F, 0x2D]
        + [0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x6B, 0x00, 0x00, 0x00, 0x01, 0x76]
        + [0x00, 0x00, 0x00, 0x01, 0x63, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    let attributes: [UInt8] = [0x69, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x81, 0xA4]

    var decoded = 0
    var refused = 0
    func attempt(_ packet: [UInt8]) {
        do {
            _ = try Response(decoding: packet)
            decoded += 1
        } catch is DecodeError {
            refused += 1
        } catch {
            Issue.record("Unexpected kind of error: \(error)")
        }
    }

    for seed in [version, status, handle, data, name, attributes] {
        _ = try Response(decoding: seed)

        for length in 0...seed.count {
            attempt(Array(seed[..<length]))
        }
        for position in seed.indices {
            for value in UInt8.min...UInt8.max {
                var packet = seed
                packet[position] = value
                attempt(packet)
            }
        }
    }

    #expect(decoded + refused == 39_070)
    #expect(decoded > 1_000)
    #expect(refused > 1_000)
}

@Test("Decodes EXTENDED_REPLY as its id and the rest of the packet")
func decodesExtendedReply() throws {
    #expect(try Response(decoding: [0xC9, 0x00, 0x00, 0x00, 0x07, 0x01, 0x02, 0x03]) == .extendedReply(id: 7, data: [1, 2, 3]))
    #expect(try Response(decoding: [0xC9, 0x00, 0x00, 0x00, 0x07]).id == 7)
}

@Test("Rejects EXTENDED_REPLY cut inside its id")
func extendedReplyCutShortThrows() {
    #expect(throws: DecodeError.truncated) { try Response(decoding: [0xC9, 0x00, 0x00, 0x07]) }
}
