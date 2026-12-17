// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

@testable import Core

/// The VERSION a server of protocol version 3 sends, without extensions.
let versionReply: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x03]

/// Builds a STATUS reply with a message and an empty language.
func statusReply(id: UInt8, code: UInt8, message: String = "") -> [UInt8] {
    let text = Array(message.utf8)
    return [0x65, 0x00, 0x00, 0x00, id, 0x00, 0x00, 0x00, code]
        + [0x00, 0x00, 0x00, UInt8(text.count)] + text
        + [0x00, 0x00, 0x00, 0x00]
}

/// Builds a HANDLE reply with a two-byte handle.
func handleReply(id: UInt8) -> [UInt8] {
    [0x66, 0x00, 0x00, 0x00, id, 0x00, 0x00, 0x00, 0x02, 0xAB, 0xCD]
}

/// Builds a NAME reply whose entries have no long name and no attributes.
func nameReply(id: UInt8, names: [[UInt8]]) -> [UInt8] {
    var packet: [UInt8] = [0x68, 0x00, 0x00, 0x00, id, 0x00, 0x00, 0x00, UInt8(names.count)]
    for name in names {
        packet += withUnsafeBytes(of: UInt32(name.count).bigEndian, Array.init) + name
        packet += [0x00, 0x00, 0x00, 0x00]
        packet += [0x00, 0x00, 0x00, 0x00]
    }
    return packet
}

/// Builds an ATTRS reply with only the permissions.
func attributesReply(id: UInt8, permissions: UInt32) -> [UInt8] {
    var writer = ByteWriter()
    writer.writeUInt8(0x69)
    writer.writeUInt32(UInt32(id))
    writer.writeUInt32(0x04)
    writer.writeUInt32(permissions)
    return writer.bytes
}
