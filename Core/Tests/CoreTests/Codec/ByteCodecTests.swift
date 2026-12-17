// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Test("Writes a single byte")
func writesSingleByte() {
    var writer = ByteWriter()
    writer.writeUInt8(0x68)
    #expect(writer.bytes == [0x68])
}

@Test("Writes a UInt32 as 4 bytes, big-endian")
func writesUInt32BigEndian() {
    var writer = ByteWriter()
    writer.writeUInt32(0x01020304)
    #expect(writer.bytes == [0x01, 0x02, 0x03, 0x04])
}

@Test("Writes a UInt64 as 8 bytes, big-endian")
func writesUInt64BigEndian() {
    var writer = ByteWriter()
    writer.writeUInt64(0x0102030405060708)
    #expect(writer.bytes == [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
}

@Test("Writes a string as its length followed by its bytes")
func writesStringWithLengthPrefix() {
    var writer = ByteWriter()
    writer.writeString("hi")
    #expect(writer.bytes == [0x00, 0x00, 0x00, 0x02, 0x68, 0x69])
}

@Test("Reads a single byte")
func readsSingleByte() throws {
    var reader = ByteReader([0x68])
    let value = try reader.readUInt8()
    #expect(value == 0x68)
    #expect(reader.remaining == 0)
}

@Test("Reading past the end throws instead of crashing")
func readingPastEndThrows() {
    var reader = ByteReader([])
    #expect(throws: DecodeError.truncated) {
        try reader.readUInt8()
    }
}

@Test("Reads 4 bytes as a big-endian UInt32")
func readsUInt32BigEndian() throws {
    var reader = ByteReader([0x01, 0x02, 0x03, 0x04])
    let value = try reader.readUInt32()
    #expect(value == 0x01020304)
}

@Test("Reading a UInt32 from 3 bytes throws")
func readingUInt32WithThreeBytesThrows() {
    var reader = ByteReader([0x01, 0x02, 0x03])
    #expect(throws: DecodeError.truncated) {
        try reader.readUInt32()
    }
}

@Test("Reads 8 bytes as a big-endian UInt64")
func readsUInt64BigEndian() throws {
    var reader = ByteReader([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
    let value = try reader.readUInt64()
    #expect(value == 0x0102030405060708)
}

@Test("Reads a string from its length and bytes")
func readsString() throws {
    var reader = ByteReader([0x00, 0x00, 0x00, 0x02, 0x68, 0x69])
    let value = try reader.readString()
    #expect(value == [0x68, 0x69])
    #expect(reader.remaining == 0)
}

@Test("Reading a string longer than the packet throws")
func readingOversizedStringThrows() {
    var reader = ByteReader([0xFF, 0xFF, 0xFF, 0xFF, 0x68, 0x69])
    #expect(throws: DecodeError.truncated) {
        try reader.readString()
    }
}

@Test("Reads back everything that was written")
func roundTrip() throws {
    var writer = ByteWriter()
    writer.writeUInt8(7)
    writer.writeUInt32(123_456)
    writer.writeUInt64(5_000_000_000)
    writer.writeString("hi")

    var reader = ByteReader(writer.bytes)
    #expect(try reader.readUInt8() == 7)
    #expect(try reader.readUInt32() == 123_456)
    #expect(try reader.readUInt64() == 5_000_000_000)
    #expect(try reader.readString() == [0x68, 0x69])
    #expect(reader.remaining == 0)
}

@Test("Reading a UInt64 from 7 bytes throws")
func readingUInt64WithSevenBytesThrows() {
    var reader = ByteReader([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
    #expect(throws: DecodeError.truncated) {
        try reader.readUInt64()
    }
}

@Test("Appends bytes as they are, without a length in front")
func writesRawBytes() {
    var writer = ByteWriter()
    writer.writeUInt8(0x01)
    writer.writeBytes([0xAA, 0xBB])
    #expect(writer.bytes == [0x01, 0xAA, 0xBB])
}
