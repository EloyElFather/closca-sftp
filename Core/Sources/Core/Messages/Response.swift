// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// A message sent from the server to the client.
///
/// Everything in it comes from the server and is kept as bytes.
public enum Response: Equatable, Sendable {
    /// Answers INIT with the protocol version and the extensions the server supports. It has no id.
    case version(UInt32, extensions: [ExtensionPair])

    /// Reports the result of a request that returns no data.
    case status(id: UInt32, code: StatusCode, message: [UInt8], languageTag: [UInt8])

    /// Returns the handle of an open file or directory.
    case handle(id: UInt32, handle: [UInt8])

    /// Returns bytes read from a file.
    case data(id: UInt32, data: [UInt8])

    /// Returns file names with their attributes: a batch of a directory listing, or a resolved path.
    case name(id: UInt32, entries: [NameEntry])

    /// Returns the attributes of a file.
    case attributes(id: UInt32, attributes: FileAttributes)

    /// Answers an extension, with data in that extension's own encoding.
    case extendedReply(id: UInt32, data: [UInt8])

    /// The longest handle accepted, in bytes. SFTP v3 forbids longer ones.
    public static let maxHandleLength = 256

    /// The id of the request this answers, or `nil` for VERSION, which has none.
    public var id: UInt32? {
        switch self {
        case .version:
            nil
        case .status(let id, _, _, _), .handle(let id, _), .data(let id, _), .name(let id, _), .attributes(let id, _),
             .extendedReply(let id, _):
            id
        }
    }

    /// Decodes a packet, without the length in front.
    ///
    /// Bytes after the last field are ignored, as OpenSSH does.
    ///
    /// - Throws: `DecodeError.unknownMessageType` if the type is not a known response,
    ///   `DecodeError.truncated` if the packet ends before its fields do,
    ///   `DecodeError.handleTooLong` if a handle is above `maxHandleLength`, or
    ///   `DecodeError.unknownAttributeFlags` if attributes use flags outside SFTP v3.
    public init(decoding packet: [UInt8]) throws {
        var reader = ByteReader(packet)
        let typeByte = try reader.readUInt8()

        switch MessageType(rawValue: typeByte) {
        case .version:
            let version = try reader.readUInt32()
            var extensions: [ExtensionPair] = []
            while reader.remaining > 0 {
                extensions.append(try ExtensionPair(reading: &reader))
            }
            self = .version(version, extensions: extensions)
        case .status:
            let id = try reader.readUInt32()
            let code = StatusCode(rawValue: try reader.readUInt32())
            // Some servers leave out the language tag, or the message too.
            let message = reader.remaining > 0 ? try reader.readString() : []
            let languageTag = reader.remaining > 0 ? try reader.readString() : []
            self = .status(id: id, code: code, message: message, languageTag: languageTag)
        case .handle:
            let id = try reader.readUInt32()
            let handle = try reader.readString()
            guard handle.count <= Self.maxHandleLength else {
                throw DecodeError.handleTooLong
            }
            self = .handle(id: id, handle: handle)
        case .data:
            let id = try reader.readUInt32()
            self = .data(id: id, data: try reader.readString())
        case .name:
            let id = try reader.readUInt32()
            // The count comes from the server: entries are read one by one, never reserved up front.
            let count = try reader.readUInt32()
            var entries: [NameEntry] = []
            for _ in 0..<count {
                let filename = try reader.readString()
                let longname = try reader.readString()
                let attributes = try FileAttributes(reading: &reader)
                entries.append(NameEntry(filename: filename, longname: longname, attributes: attributes))
            }
            self = .name(id: id, entries: entries)
        case .attributes:
            let id = try reader.readUInt32()
            self = .attributes(id: id, attributes: try FileAttributes(reading: &reader))
        case .extendedReply:
            let id = try reader.readUInt32()
            // What follows the id is the extension's own business; it is read by whoever asked for it.
            self = .extendedReply(id: id, data: Array(packet.dropFirst(packet.count - reader.remaining)))
        default:
            throw DecodeError.unknownMessageType(typeByte)
        }
    }
}
