// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Test("Frames a packet with its length in front")
func framesPacket() {
    let framed = PacketFramer.frame([0x01, 0x02, 0x03])
    #expect(framed == [0x00, 0x00, 0x00, 0x03, 0x01, 0x02, 0x03])
}

@Test("Has no packet before any bytes arrive")
func emptyFramerHasNoPacket() throws {
    var framer = PacketFramer()
    #expect(try framer.nextPacket() == nil)
}

@Test("Waits for the rest of the length")
func partialLengthIsNotAPacket() throws {
    var framer = PacketFramer()
    framer.append([0x00, 0x00])
    #expect(try framer.nextPacket() == nil)
}

@Test("Waits for the rest of the packet")
func partialBodyIsNotAPacket() throws {
    var framer = PacketFramer()
    framer.append([0x00, 0x00, 0x00, 0x03, 0x01])
    #expect(try framer.nextPacket() == nil)

    framer.append([0x02, 0x03])
    #expect(try framer.nextPacket() == [0x01, 0x02, 0x03])
    #expect(try framer.nextPacket() == nil)
}

@Test("Returns a packet received one byte at a time")
func packetReceivedByteByByte() throws {
    let framed = PacketFramer.frame([0x0A, 0x0B, 0x0C])
    var framer = PacketFramer()

    for (index, byte) in framed.enumerated() {
        framer.append([byte])
        if index < framed.count - 1 {
            #expect(try framer.nextPacket() == nil)
        }
    }

    #expect(try framer.nextPacket() == [0x0A, 0x0B, 0x0C])
    #expect(try framer.nextPacket() == nil)
}

@Test("Returns packets received together, in order")
func packetsReceivedTogether() throws {
    var framer = PacketFramer()
    framer.append(PacketFramer.frame([0x01]) + PacketFramer.frame([0x02, 0x03]))

    #expect(try framer.nextPacket() == [0x01])
    #expect(try framer.nextPacket() == [0x02, 0x03])
    #expect(try framer.nextPacket() == nil)
}

@Test("Rejects a packet of length zero")
func zeroLengthThrows() {
    var framer = PacketFramer()
    framer.append([0x00, 0x00, 0x00, 0x00])
    #expect(throws: DecodeError.emptyPacket) {
        try framer.nextPacket()
    }
}

@Test("Rejects a huge packet as soon as its length arrives")
func hugeLengthThrows() {
    var framer = PacketFramer()
    framer.append([0xFF, 0xFF, 0xFF, 0xFF])
    #expect(throws: DecodeError.packetTooLarge) {
        try framer.nextPacket()
    }
}

@Test("Accepts a packet of exactly the maximum length")
func maximumLengthIsAccepted() throws {
    let payload = [UInt8](repeating: 0x41, count: PacketFramer.maxPacketLength)
    var framer = PacketFramer()
    framer.append(PacketFramer.frame(payload))
    #expect(try framer.nextPacket() == payload)
}

@Test("Rejects a packet one byte over the maximum length")
func oneOverMaximumThrows() {
    var length = ByteWriter()
    length.writeUInt32(UInt32(PacketFramer.maxPacketLength + 1))

    var framer = PacketFramer()
    framer.append(length.bytes)
    #expect(throws: DecodeError.packetTooLarge) {
        try framer.nextPacket()
    }
}

@Test("Keeps failing after a bad length")
func staysFailedAfterError() {
    var framer = PacketFramer()
    framer.append([0x00, 0x00, 0x00, 0x00])
    #expect(throws: DecodeError.emptyPacket) {
        try framer.nextPacket()
    }

    framer.append(PacketFramer.frame([0x01]))
    #expect(throws: DecodeError.emptyPacket) {
        try framer.nextPacket()
    }
}

@Test("Keeps packets intact when chunks do not line up with them")
func chunksNotAlignedWithPackets() throws {
    var expected: [[UInt8]] = []
    var stream: [UInt8] = []
    for index in 0..<500 {
        let payload = [UInt8](repeating: UInt8(truncatingIfNeeded: index), count: 1 + index % 300)
        expected.append(payload)
        stream += PacketFramer.frame(payload)
    }

    var framer = PacketFramer()
    var received: [[UInt8]] = []
    var position = 0
    while position < stream.count {
        let end = min(position + 777, stream.count)
        framer.append(Array(stream[position..<end]))
        position = end
        while let packet = try framer.nextPacket() {
            received.append(packet)
        }
    }

    #expect(received == expected)
}

@Test("Has no pending bytes before any arrive or after a whole packet")
func noPendingBytesBetweenPackets() throws {
    var framer = PacketFramer()
    #expect(!framer.hasPendingBytes)

    framer.append(PacketFramer.frame([0x01, 0x02]))
    _ = try framer.nextPacket()
    #expect(!framer.hasPendingBytes)
}

@Test("Has pending bytes while a packet is incomplete")
func pendingBytesInsideAPacket() throws {
    var framer = PacketFramer()
    framer.append([0x00, 0x00])
    #expect(framer.hasPendingBytes)

    framer.append([0x00, 0x03, 0x01])
    #expect(try framer.nextPacket() == nil)
    #expect(framer.hasPendingBytes)
}

@Test("Waits for a packet that declares 262,144 bytes, exactly 256 KiB")
func waitsForPacketAtTheLimit() throws {
    var framer = PacketFramer()
    framer.append([0x00, 0x04, 0x00, 0x00])
    #expect(try framer.nextPacket() == nil)
}

@Test("Rejects a packet that declares 262,145 bytes, one more than 256 KiB")
func rejectsPacketOneOverTheLimit() {
    var framer = PacketFramer()
    framer.append([0x00, 0x04, 0x00, 0x01])
    #expect(throws: DecodeError.packetTooLarge) {
        try framer.nextPacket()
    }
}

@Test("Frees the bytes of the packets it has already returned")
func freesReturnedBytes() throws {
    var stream: [UInt8] = []
    for index in 0..<500 {
        stream += PacketFramer.frame([UInt8](repeating: 0x41, count: 1 + index % 300))
    }

    var framer = PacketFramer()
    var largest = 0
    var position = 0
    while position < stream.count {
        let end = min(position + 777, stream.count)
        framer.append(Array(stream[position..<end]))
        position = end
        largest = max(largest, framer.buffer.count)
        while try framer.nextPacket() != nil {}
    }

    #expect(stream.count == 67_250)
    #expect(largest <= 2_000)
    #expect(framer.buffer.isEmpty)
}
