// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Test("Decodes attributes without flags as empty")
func decodesEmptyAttributes() throws {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x00])
    let attributes = try FileAttributes(reading: &reader)
    #expect(attributes == FileAttributes())
    #expect(reader.remaining == 0)
}

@Test("Decodes the attributes OpenSSH sends for a file")
func decodesOpenSSHAttributes() throws {
    var reader = ByteReader([
        0x00, 0x00, 0x00, 0x0F,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05,
        0x00, 0x00, 0x01, 0xF6,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x81, 0xA0,
        0x6B, 0x10, 0x6F, 0x2D,
        0x6B, 0x10, 0x6F, 0x2D,
    ])

    let attributes = try FileAttributes(reading: &reader)

    #expect(attributes == FileAttributes(
        size: 5,
        owner: .init(userID: 502, groupID: 0),
        permissions: 0o100640,
        times: .init(accessed: 1_796_239_149, modified: 1_796_239_149)
    ))
    #expect(reader.remaining == 0)
}

@Test("Reads each attribute from its own bytes")
func readsEachAttributeFromItsOwnBytes() throws {
    var reader = ByteReader([
        0x00, 0x00, 0x00, 0x0F,
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
        0x00, 0x00, 0x00, 0x11,
        0x00, 0x00, 0x00, 0x22,
        0x00, 0x00, 0x00, 0x33,
        0x00, 0x00, 0x00, 0x44,
        0x00, 0x00, 0x00, 0x55,
    ])

    let attributes = try FileAttributes(reading: &reader)

    #expect(attributes.size == 0x0102_0304_0506_0708)
    #expect(attributes.owner?.userID == 0x11)
    #expect(attributes.owner?.groupID == 0x22)
    #expect(attributes.permissions == 0x33)
    #expect(attributes.times?.accessed == 0x44)
    #expect(attributes.times?.modified == 0x55)
}

@Test("Reads only the size when only its flag is set")
func decodesOnlySize() throws {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x09])
    let attributes = try FileAttributes(reading: &reader)
    #expect(attributes == FileAttributes(size: 9))
    #expect(reader.remaining == 0)
}

@Test("Reads only the owner when only its flag is set")
func decodesOnlyOwner() throws {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x08])
    let attributes = try FileAttributes(reading: &reader)
    #expect(attributes == FileAttributes(owner: .init(userID: 7, groupID: 8)))
    #expect(reader.remaining == 0)
}

@Test("Reads only the permissions when only their flag is set")
func decodesOnlyPermissions() throws {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x41, 0xED])
    let attributes = try FileAttributes(reading: &reader)
    #expect(attributes == FileAttributes(permissions: 0o040755))
    #expect(reader.remaining == 0)
}

@Test("Reads only the times when only their flag is set")
func decodesOnlyTimes() throws {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x0B])
    let attributes = try FileAttributes(reading: &reader)
    #expect(attributes == FileAttributes(times: .init(accessed: 10, modified: 11)))
    #expect(reader.remaining == 0)
}

@Test("Leaves the bytes after the attributes unread")
func leavesFollowingBytesUnread() throws {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x01, 0xA4, 0xAA, 0xBB])
    _ = try FileAttributes(reading: &reader)
    #expect(reader.remaining == 2)
}

@Test("Rejects attributes cut inside the flags")
func attributesCutInsideFlagsThrows() {
    var reader = ByteReader([0x00, 0x00, 0x00])
    #expect(throws: DecodeError.truncated) {
        try FileAttributes(reading: &reader)
    }
}

@Test("Rejects attributes whose flags promise a size that is not there")
func attributesWithoutPromisedSizeThrows() {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x05])
    #expect(throws: DecodeError.truncated) {
        try FileAttributes(reading: &reader)
    }
}

@Test("Rejects attributes with a user but no group")
func attributesWithoutGroupThrows() {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x01, 0xF6])
    #expect(throws: DecodeError.truncated) {
        try FileAttributes(reading: &reader)
    }
}

@Test("Rejects attributes with an access time but no modification time")
func attributesWithoutModificationTimeThrows() {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x08, 0x6B, 0x10, 0x6F, 0x2D])
    #expect(throws: DecodeError.truncated) {
        try FileAttributes(reading: &reader)
    }
}

@Test("Decodes extended attributes as pairs, in order")
func decodesExtendedAttributes() throws {
    var reader = ByteReader([
        0x80, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x02,
        0x00, 0x00, 0x00, 0x01, 0x61, 0x00, 0x00, 0x00, 0x01, 0x31,
        0x00, 0x00, 0x00, 0x02, 0x62, 0x63, 0x00, 0x00, 0x00, 0x00,
    ])

    let attributes = try FileAttributes(reading: &reader)

    #expect(attributes == FileAttributes(extended: [
        ExtensionPair(name: [0x61], data: [0x31]),
        ExtensionPair(name: [0x62, 0x63], data: []),
    ]))
    #expect(reader.remaining == 0)
}

@Test("Reads extended attributes after the other fields")
func readsExtendedAttributesLast() throws {
    var reader = ByteReader([
        0x80, 0x00, 0x00, 0x04,
        0x00, 0x00, 0x01, 0xA4,
        0x00, 0x00, 0x00, 0x01,
        0x00, 0x00, 0x00, 0x01, 0x6B, 0x00, 0x00, 0x00, 0x01, 0x76,
        0xEE,
    ])

    let attributes = try FileAttributes(reading: &reader)

    #expect(attributes == FileAttributes(
        permissions: 0o644,
        extended: [ExtensionPair(name: [0x6B], data: [0x76])]
    ))
    #expect(reader.remaining == 1)
}

@Test("Rejects extended attributes that promise more pairs than there are")
func missingExtendedPairThrows() {
    var reader = ByteReader([
        0x80, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x02,
        0x00, 0x00, 0x00, 0x01, 0x61, 0x00, 0x00, 0x00, 0x01, 0x31,
    ])
    #expect(throws: DecodeError.truncated) {
        try FileAttributes(reading: &reader)
    }
}

@Test("Rejects a count of four billion extended attributes with nothing behind it")
func hugeExtendedCountThrows() {
    var reader = ByteReader([0x80, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF])
    #expect(throws: DecodeError.truncated) {
        try FileAttributes(reading: &reader)
    }
}

@Test("Rejects attribute flags it does not know", arguments: [
    ([0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00], 0x0000_0010),
    ([0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], 0x4000_0000),
    ([0x00, 0x00, 0x01, 0x04, 0x00, 0x00, 0x01, 0xA4, 0x00, 0x00, 0x00, 0x00], 0x0000_0100),
    ([0x7F, 0xFF, 0xFF, 0xF0, 0x00, 0x00, 0x00, 0x00], 0x7FFF_FFF0),
] as [([UInt8], UInt32)])
func unknownAttributeFlagsThrow(bytes: [UInt8], unknownBits: UInt32) {
    var reader = ByteReader(bytes)
    #expect(throws: DecodeError.unknownAttributeFlags(unknownBits)) {
        try FileAttributes(reading: &reader)
    }
}

private func roundTrip(_ attributes: FileAttributes) throws -> (FileAttributes, [UInt8]) {
    var writer = ByteWriter()
    attributes.write(to: &writer)
    var reader = ByteReader(writer.bytes)
    let read = try FileAttributes(reading: &reader)
    #expect(reader.remaining == 0)
    return (read, writer.bytes)
}

@Test("Writes attributes without fields as flags of zero")
func writesEmptyAttributes() throws {
    let (read, bytes) = try roundTrip(FileAttributes())
    #expect(bytes == [0x00, 0x00, 0x00, 0x00])
    #expect(read == FileAttributes())
}

@Test("Writes only the permissions when only they are set")
func writesOnlyPermissions() throws {
    let (read, bytes) = try roundTrip(FileAttributes(permissions: 0o040755))
    #expect(bytes == [0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x41, 0xED])
    #expect(read == FileAttributes(permissions: 0o040755))
}

@Test("Writes the largest size as 8 bytes")
func writesLargestSize() throws {
    let (read, bytes) = try roundTrip(FileAttributes(size: .max))
    #expect(bytes == [0x00, 0x00, 0x00, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    #expect(read == FileAttributes(size: .max))
}

@Test("Writes every field, in the order of the flags, and reads back the same")
func writesEveryField() throws {
    let attributes = FileAttributes(
        size: 0x0102_0304_0506_0708,
        owner: .init(userID: 0x11, groupID: 0x22),
        permissions: 0x33,
        times: .init(accessed: 0x44, modified: 0x55),
        extended: [
            ExtensionPair(name: Array("a@x".utf8), data: [0x01]),
            ExtensionPair(name: Array("b@x".utf8), data: []),
        ]
    )
    let (read, bytes) = try roundTrip(attributes)
    #expect(Array(bytes.prefix(4)) == [0x80, 0x00, 0x00, 0x0F])
    #expect(Array(bytes[4..<32]) == [
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
        0x00, 0x00, 0x00, 0x11,
        0x00, 0x00, 0x00, 0x22,
        0x00, 0x00, 0x00, 0x33,
        0x00, 0x00, 0x00, 0x44,
        0x00, 0x00, 0x00, 0x55,
    ])
    #expect(Array(bytes[32..<36]) == [0x00, 0x00, 0x00, 0x02])
    #expect(read == attributes)
}
