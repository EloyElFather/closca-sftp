// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The attributes of a file, as sent by the server.
///
/// Every field is optional: the server sends only the ones it knows.
public struct FileAttributes: Equatable, Sendable {
    /// The user and group that own a file.
    public struct Owner: Equatable, Sendable {
        public var userID: UInt32
        public var groupID: UInt32

        /// Creates an owner from its numeric user and group.
        public init(userID: UInt32, groupID: UInt32) {
            self.userID = userID
            self.groupID = groupID
        }
    }

    /// The access and modification times of a file, in seconds since 1970 UTC.
    public struct Times: Equatable, Sendable {
        public var accessed: UInt32
        public var modified: UInt32

        /// Creates the times from seconds since 1970 UTC.
        public init(accessed: UInt32, modified: UInt32) {
            self.accessed = accessed
            self.modified = modified
        }
    }

    /// The size in bytes.
    public var size: UInt64?

    public var owner: Owner?

    /// The POSIX mode: file type and permission bits.
    public var permissions: UInt32?

    public var times: Times?

    /// The vendor-specific attributes, as sent by the server.
    public var extended: [ExtensionPair]

    /// Creates attributes with the given fields; the rest are absent.
    public init(
        size: UInt64? = nil,
        owner: Owner? = nil,
        permissions: UInt32? = nil,
        times: Times? = nil,
        extended: [ExtensionPair] = []
    ) {
        self.size = size
        self.owner = owner
        self.permissions = permissions
        self.times = times
        self.extended = extended
    }

    private static let sizeFlag: UInt32 = 0x0000_0001
    private static let ownerFlag: UInt32 = 0x0000_0002
    private static let permissionsFlag: UInt32 = 0x0000_0004
    private static let timesFlag: UInt32 = 0x0000_0008
    private static let extendedFlag: UInt32 = 0x8000_0000
    private static let knownFlags = sizeFlag | ownerFlag | permissionsFlag | timesFlag | extendedFlag

    /// Writes the flags of the fields that are present, then those fields in the order of the flags.
    func write(to writer: inout ByteWriter) {
        var flags: UInt32 = 0
        if size != nil { flags |= Self.sizeFlag }
        if owner != nil { flags |= Self.ownerFlag }
        if permissions != nil { flags |= Self.permissionsFlag }
        if times != nil { flags |= Self.timesFlag }
        if !extended.isEmpty { flags |= Self.extendedFlag }
        writer.writeUInt32(flags)
        if let size {
            writer.writeUInt64(size)
        }
        if let owner {
            writer.writeUInt32(owner.userID)
            writer.writeUInt32(owner.groupID)
        }
        if let permissions {
            writer.writeUInt32(permissions)
        }
        if let times {
            writer.writeUInt32(times.accessed)
            writer.writeUInt32(times.modified)
        }
        if !extended.isEmpty {
            writer.writeUInt32(UInt32(extended.count))
            for pair in extended {
                writer.writeString(pair.name)
                writer.writeString(pair.data)
            }
        }
    }

    /// Reads the flags, then each field the flags announce.
    ///
    /// An unknown flag would announce a field of unknown size, and everything
    /// after it would be read from the wrong position, so it is rejected.
    ///
    /// - Throws: `DecodeError.unknownAttributeFlags` if a flag is not part of SFTP v3, or
    ///   `DecodeError.truncated` if the packet ends before the announced fields do.
    init(reading reader: inout ByteReader) throws {
        let flags = try reader.readUInt32()
        let unknownFlags = flags & ~Self.knownFlags
        guard unknownFlags == 0 else {
            throw DecodeError.unknownAttributeFlags(unknownFlags)
        }
        extended = []

        if flags & Self.sizeFlag != 0 {
            size = try reader.readUInt64()
        }
        if flags & Self.ownerFlag != 0 {
            let userID = try reader.readUInt32()
            let groupID = try reader.readUInt32()
            owner = Owner(userID: userID, groupID: groupID)
        }
        if flags & Self.permissionsFlag != 0 {
            permissions = try reader.readUInt32()
        }
        if flags & Self.timesFlag != 0 {
            let accessed = try reader.readUInt32()
            let modified = try reader.readUInt32()
            times = Times(accessed: accessed, modified: modified)
        }
        if flags & Self.extendedFlag != 0 {
            // The count comes from the server: pairs are read one by one, never reserved up front.
            let count = try reader.readUInt32()
            for _ in 0..<count {
                extended.append(try ExtensionPair(reading: &reader))
            }
        }
    }
}
