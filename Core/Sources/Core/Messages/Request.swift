// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// A message sent from the client to the server.
///
/// Paths and handles are bytes: SFTP v3 does not define a text encoding.
public enum Request: Equatable, Sendable {
    /// Starts the session by announcing the protocol version. It has no id.
    case initialize(version: UInt32)

    /// Asks the server for the absolute form of a path.
    case realPath(id: UInt32, path: [UInt8])

    /// Opens a file as the flags say, with the attributes given for one that it makes.
    case open(id: UInt32, path: [UInt8], flags: OpenFlags, attributes: FileAttributes)

    /// Opens a directory for listing.
    case openDirectory(id: UInt32, path: [UInt8])

    /// Asks for the next batch of entries of an open directory.
    case readDirectory(id: UInt32, handle: [UInt8])

    /// Closes a handle returned by the server.
    case close(id: UInt32, handle: [UInt8])

    /// Asks for the attributes of a path, following symbolic links.
    case stat(id: UInt32, path: [UInt8])

    /// Asks for the attributes of a path itself, without following a symbolic link.
    case linkStat(id: UInt32, path: [UInt8])

    /// Changes the attributes of a path, following symbolic links.
    case setStat(id: UInt32, path: [UInt8], attributes: FileAttributes)

    /// Removes anything that is not a directory; a symbolic link itself, not what it points to.
    case remove(id: UInt32, path: [UInt8])

    /// Makes a directory with the attributes given.
    case makeDirectory(id: UInt32, path: [UInt8], attributes: FileAttributes)

    /// Removes an empty directory.
    case removeDirectory(id: UInt32, path: [UInt8])

    /// Gives a path a new one. The standard says it fails when the new path exists; not every server keeps to it.
    case rename(id: UInt32, from: [UInt8], to: [UInt8])

    /// Asks where a symbolic link points.
    case readLink(id: UInt32, path: [UInt8])

    /// Asks for up to `length` bytes of an open file, from `offset`.
    case read(id: UInt32, handle: [UInt8], offset: UInt64, length: UInt32)

    /// Writes bytes to an open file, at `offset`.
    case write(id: UInt32, handle: [UInt8], offset: UInt64, data: [UInt8])

    /// Asks for the attributes of an open file.
    case fileStat(id: UInt32, handle: [UInt8])

    /// Changes the attributes of an open file: only those given.
    case fileSetStat(id: UInt32, handle: [UInt8], attributes: FileAttributes)

    /// Asks for an extension the server announced: its name, then data already in its own encoding.
    case extended(id: UInt32, name: [UInt8], data: [UInt8])

    /// Returns the bytes of the packet, without the length in front.
    public func encoded() -> [UInt8] {
        var writer = ByteWriter()
        switch self {
        case .initialize(let version):
            writer.writeUInt8(MessageType.initialize.rawValue)
            writer.writeUInt32(version)
        case .realPath(let id, let path):
            writeStart(.realPath, id: id, path: path, to: &writer)
        case .open(let id, let path, let flags, let attributes):
            writeStart(.open, id: id, path: path, to: &writer)
            writer.writeUInt32(flags.rawValue)
            attributes.write(to: &writer)
        case .openDirectory(let id, let path):
            writeStart(.openDirectory, id: id, path: path, to: &writer)
        case .readDirectory(let id, let handle):
            writeStart(.readDirectory, id: id, path: handle, to: &writer)
        case .close(let id, let handle):
            writeStart(.close, id: id, path: handle, to: &writer)
        case .stat(let id, let path):
            writeStart(.stat, id: id, path: path, to: &writer)
        case .linkStat(let id, let path):
            writeStart(.linkStat, id: id, path: path, to: &writer)
        case .setStat(let id, let path, let attributes):
            writeStart(.setStat, id: id, path: path, to: &writer)
            attributes.write(to: &writer)
        case .remove(let id, let path):
            writeStart(.remove, id: id, path: path, to: &writer)
        case .makeDirectory(let id, let path, let attributes):
            writeStart(.makeDirectory, id: id, path: path, to: &writer)
            attributes.write(to: &writer)
        case .removeDirectory(let id, let path):
            writeStart(.removeDirectory, id: id, path: path, to: &writer)
        case .rename(let id, let from, let to):
            writeStart(.rename, id: id, path: from, to: &writer)
            writer.writeString(to)
        case .readLink(let id, let path):
            writeStart(.readLink, id: id, path: path, to: &writer)
        case .read(let id, let handle, let offset, let length):
            writeStart(.read, id: id, path: handle, to: &writer)
            writer.writeUInt64(offset)
            writer.writeUInt32(length)
        case .write(let id, let handle, let offset, let data):
            writeStart(.write, id: id, path: handle, to: &writer)
            writer.writeUInt64(offset)
            writer.writeString(data)
        case .fileStat(let id, let handle):
            writeStart(.fileStat, id: id, path: handle, to: &writer)
        case .fileSetStat(let id, let handle, let attributes):
            writeStart(.fileSetStat, id: id, path: handle, to: &writer)
            attributes.write(to: &writer)
        case .extended(let id, let name, let data):
            writeStart(.extended, id: id, path: name, to: &writer)
            writer.writeBytes(data)
        }
        return writer.bytes
    }

    // Writes the type, the id and one string, which is how every request with an id starts.
    private func writeStart(_ type: MessageType, id: UInt32, path: [UInt8], to writer: inout ByteWriter) {
        writer.writeUInt8(type.rawValue)
        writer.writeUInt32(id)
        writer.writeString(path)
    }
}

extension Request {
    /// Replaces a path with another, even one that exists, in one step: `posix-rename@openssh.com`.
    static func posixRename(id: UInt32, from: [UInt8], to: [UInt8]) -> Request {
        var writer = ByteWriter()
        writer.writeString(from)
        writer.writeString(to)
        return .extended(id: id, name: Array("posix-rename@openssh.com".utf8), data: writer.bytes)
    }

    /// Asks the server to put an open file on its disk: `fsync@openssh.com`.
    static func fsync(id: UInt32, handle: [UInt8]) -> Request {
        var writer = ByteWriter()
        writer.writeString(handle)
        return .extended(id: id, name: Array("fsync@openssh.com".utf8), data: writer.bytes)
    }

    /// Asks the server how large its packets, reads and writes may be: `limits@openssh.com`.
    static func limits(id: UInt32) -> Request {
        .extended(id: id, name: Array("limits@openssh.com".utf8), data: [])
    }

    /// Tells whether a reply of this kind and code can answer this request; anything else breaks the protocol.
    func allows(_ response: Response) -> Bool {
        var isStatus = false
        var isRefusal = false
        if case .status(_, let code, _, _) = response {
            isStatus = true
            isRefusal = code != .ok
        }
        switch self {
        case .initialize:
            // VERSION has no id, so the session handles it before any request has one.
            return false
        case .open, .openDirectory:
            if case .handle = response { return true }
            return isRefusal
        case .readDirectory, .realPath, .readLink:
            if case .name = response { return true }
            return isRefusal
        case .read:
            if case .data = response { return true }
            return isRefusal
        case .stat, .linkStat, .fileStat:
            if case .attributes = response { return true }
            return isRefusal
        case .close, .setStat, .remove, .makeDirectory, .removeDirectory, .rename, .write, .fileSetStat:
            return isStatus
        case .extended:
            if case .extendedReply = response { return true }
            return isStatus
        }
    }

    /// The data bytes this request puts in flight: what a READ asks for or a WRITE carries; 0 for the rest.
    var dataCost: Int {
        switch self {
        case .read(_, _, _, let length):
            Int(length)
        case .write(_, _, _, let data):
            data.count
        default:
            0
        }
    }
}
