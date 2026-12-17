// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// Plays an SFTP server whose files live in memory, answering on the thread of a `ScriptedTransport`.
///
/// It keeps to SFTP v3 the way OpenSSH does unless a test tells it to misbehave, and records
/// every request, so that a transfer can be checked against a server that lies.
final class MemorySFTPServer: @unchecked Sendable {
    enum Node: Equatable {
        case file(File)
        case folder
        case link([UInt8])
        case fifo
    }

    struct File: Equatable {
        var data: [UInt8]
        var permissions: UInt32 = 0o644
        var owner = FileAttributes.Owner(userID: 501, groupID: 20)
        var modified: UInt32 = 1_700_000_000
        var accessed: UInt32?
    }

    private struct OpenFile {
        let path: [UInt8]
        // For an open directory: the names it lists, `.` and `..` first, and how far READDIR has gone.
        var names: [[UInt8]]?
        var position = 0
    }

    private let lock = NSLock()
    private var nodes: [[UInt8]: Node] = [[0x2F]: .folder]
    private var handles: [[UInt8]: OpenFile] = [:]
    private var lastHandle: UInt32 = 0
    private var recorded: [Request] = []
    private var mostOpen = 0
    private var linkStats: [[UInt8]: Int] = [:]
    private var held: [[UInt8]] = []
    private var heldRead = false
    private var heldWrite = false
    private var holdingWrites: (@Sendable ([UInt8]) -> Bool)?
    private var holdingReads: (@Sendable ([UInt8]) -> Bool)?
    private var holdingReplies: (@Sendable (Request) -> Bool)?
    private var readsAnswered = 0

    /// The extensions announced in VERSION.
    var extensions: [(String, String)] = [("posix-rename@openssh.com", "1"), ("fsync@openssh.com", "1")]
    /// Whether attributes carry the size.
    var reportsSize = true
    /// Whether attributes carry the dates.
    var reportsTimes = true
    /// Tells, by the path of the file a WRITE goes to, whether its reply is held back until `takeHeld()`; may change while it answers.
    var holdsWrites: (@Sendable ([UInt8]) -> Bool)? {
        get { lock.withLock { holdingWrites } }
        set { lock.withLock { holdingWrites = newValue } }
    }
    /// Tells, by the path of the file a READ goes to, whether its reply is held back until `takeHeld()`; may change while it answers.
    var holdsReads: (@Sendable ([UInt8]) -> Bool)? {
        get { lock.withLock { holdingReads } }
        set { lock.withLock { holdingReads = newValue } }
    }
    /// Tells, by the request, whether its reply is held back until `takeHeld()`, as a server that stops answering does; may change while it answers.
    var holdsReplies: (@Sendable (Request) -> Bool)? {
        get { lock.withLock { holdingReplies } }
        set { lock.withLock { holdingReplies = newValue } }
    }
    /// Gives how many bytes a READ gets, by its number from 0 and the bytes it asks for, as a server that sends a few at a time; `nil` for all of them.
    var readSize: (@Sendable (_ number: Int, _ asked: Int) -> Int)?
    /// The size every file says it has, whatever it holds, as a hostile server may say; `nil` for the true one.
    var claimedSize: UInt64?
    /// Whether a READ past the end of a file still gets data, as if the file had no end.
    var endless = false
    /// Whether each READ gets half of what it asks for.
    var shortReads = false
    /// The owner of the files the server makes.
    var newOwner = FileAttributes.Owner(userID: 501, groupID: 20)
    /// Whether a change of owner is answered OK and not made.
    var keepsOwners = false
    /// Whether making a hidden `.part` file is refused for lack of permission.
    var refusesTemporaryFiles = false
    /// Whether FSTAT says an open file is a named pipe.
    var fileStatSaysPipe = false
    /// Whether each READ gets data of no bytes.
    var emptyReads = false
    /// A READ at exactly this offset gets the end of the file, wherever the file ends.
    var endOfFileAt: UInt64?
    /// Whether making a file readable only by its owner is refused.
    var refusesPrivateFiles = false
    /// Whether a WRITE is answered OK and not kept.
    var losesWrites = false
    /// Whether CLOSE is refused, after the handle is closed.
    var refusesClosing = false
    /// Whether `fsync@openssh.com` is refused.
    var refusesSync = false
    /// Whether setting the dates of a file is refused.
    var refusesSettingDates = false
    /// Names every listing has besides its files, as the server sends them.
    var extraNames: [[UInt8]] = []
    /// The most names one READDIR gives.
    var listBatch = 100
    /// Whether READDIR is refused.
    var refusesReadingFolders = false
    /// Whether READDIR gives a link the attributes of what it leads to, as some servers do.
    var listsLinkTargets = false
    /// Whether the reply to the first READ is held back until `takeHeld()`.
    var holdsFirstRead = false
    /// Whether the reply to the first WRITE is held back until `takeHeld()`.
    var holdsFirstWrite = false
    /// Gives a node to put at a path just before an LSTAT of it is answered, with how many LSTATs that path has had.
    var beforeLinkStat: (@Sendable ([UInt8], Int) -> Node?)?
    /// What REALPATH answers for a path, as a hostile server may; a path not here gets what a link at it leads to, or itself.
    var realPaths: [[UInt8]: [UInt8]] = [:]

    /// Puts a node at a path.
    func put(_ node: Node, at path: String) {
        lock.withLock { nodes[Array(path.utf8)] = node }
    }

    /// The node at a path.
    func node(at path: String) -> Node? {
        lock.withLock { nodes[Array(path.utf8)] }
    }

    /// Takes away the node at a path, as someone else removing it would.
    func remove(at path: String) {
        lock.withLock { nodes[Array(path.utf8)] = nil }
    }

    /// The paths that have a node, apart from the root.
    var paths: [String] {
        lock.withLock { nodes.keys.filter { $0 != [0x2F] }.map { String(decoding: $0, as: UTF8.self) }.sorted() }
    }

    /// The requests answered so far, in order.
    var requests: [Request] {
        lock.withLock { recorded }
    }

    /// The most files that were open at once.
    var mostOpenHandles: Int {
        lock.withLock { mostOpen }
    }

    /// The files and folders open now.
    var openHandles: Int {
        lock.withLock { handles.count }
    }

    /// How many replies are held back now.
    var heldCount: Int {
        lock.withLock { held.count }
    }

    /// Takes the replies held back.
    func takeHeld() -> [[UInt8]] {
        lock.withLock {
            defer { held = [] }
            return held
        }
    }

    /// Makes a transport that this server answers.
    func transport() -> ScriptedTransport {
        ScriptedTransport { [self] packet in answer(packet) }
    }

    /// Answers one packet.
    func answer(_ packet: [UInt8]) -> [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        if packet.first == 1 {
            var writer = ByteWriter()
            writer.writeUInt8(2)
            writer.writeUInt32(3)
            for (name, data) in extensions {
                writer.writeString(Array(name.utf8))
                writer.writeString(Array(data.utf8))
            }
            return [writer.bytes]
        }
        guard let request = Self.decode(packet) else {
            return []
        }
        recorded.append(request)
        let reply = respond(to: request)
        if case .read = request, holdsFirstRead, !heldRead {
            heldRead = true
            held.append(reply)
            return []
        }
        if case .write = request, holdsFirstWrite, !heldWrite {
            heldWrite = true
            held.append(reply)
            return []
        }
        if case .write(_, let handle, _, _) = request, let holds = holdingWrites, let open = handles[handle], holds(open.path) {
            held.append(reply)
            return []
        }
        if case .read(_, let handle, _, _) = request, let holds = holdingReads, let open = handles[handle], holds(open.path) {
            held.append(reply)
            return []
        }
        if let holds = holdingReplies, holds(request) {
            held.append(reply)
            return []
        }
        return [reply]
    }

    private func respond(to request: Request) -> [UInt8] {
        switch request {
        case .open(let id, let path, let flags, let attributes):
            return open(id: id, path: path, flags: flags, attributes: attributes)
        case .close(let id, let handle):
            guard handles.removeValue(forKey: handle) != nil else {
                return status(id, 4)
            }
            return status(id, refusesClosing ? 4 : 0)
        case .read(let id, let handle, let offset, let length):
            guard let open = handles[handle], case .file(let file)? = nodes[resolved(open.path)] else {
                return status(id, 4)
            }
            if endOfFileAt == offset {
                return status(id, 1)
            }
            if emptyReads {
                return data(id, [])
            }
            var wanted = Int(length)
            if shortReads {
                wanted = max(1, wanted / 2)
            }
            if offset >= UInt64(file.data.count), !endless {
                return status(id, 1)
            }
            if let readSize {
                wanted = max(1, min(wanted, readSize(readsAnswered, wanted)))
                readsAnswered += 1
            }
            if offset >= UInt64(file.data.count) {
                return data(id, Array(repeating: 0x5A, count: wanted))
            }
            let start = Int(offset)
            let end = min(file.data.count, start + wanted)
            return data(id, Array(file.data[start..<end]))
        case .write(let id, let handle, let offset, let bytes):
            guard let open = handles[handle], case .file(var file)? = nodes[resolved(open.path)] else {
                return status(id, 4)
            }
            if losesWrites {
                return status(id, 0)
            }
            let end = Int(offset) + bytes.count
            if file.data.count < end {
                file.data += Array(repeating: 0, count: end - file.data.count)
            }
            file.data.replaceSubrange(Int(offset)..<end, with: bytes)
            nodes[resolved(open.path)] = .file(file)
            return status(id, 0)
        case .fileStat(let id, let handle):
            guard let open = handles[handle], let node = nodes[resolved(open.path)] else {
                return status(id, 4)
            }
            var attributes = Self.attributes(of: node, size: reportsSize, times: reportsTimes, claimed: claimedSize)
            if fileStatSaysPipe {
                attributes.permissions = 0o010644
            }
            return attributesReply(id, attributes)
        case .fileSetStat(let id, let handle, let attributes):
            guard let open = handles[handle] else {
                return status(id, 4)
            }
            return setAttributes(id: id, path: resolved(open.path), attributes)
        case .setStat(let id, let path, let attributes):
            return setAttributes(id: id, path: resolved(path), attributes)
        case .openDirectory(let id, let path):
            let folder = resolved(path)
            guard nodes[folder] == .folder else {
                return status(id, nodes[folder] == nil ? 2 : 4)
            }
            let prefix = folder == [0x2F] ? folder : folder + [0x2F]
            let names = nodes.keys
                .filter { $0.count > prefix.count && $0.starts(with: prefix) && !$0.dropFirst(prefix.count).contains(0x2F) }
                .map { Array($0.dropFirst(prefix.count)) }
                .sorted { $0.lexicographicallyPrecedes($1) }
            lastHandle += 1
            let handle = withUnsafeBytes(of: lastHandle.bigEndian, Array.init)
            handles[handle] = OpenFile(path: folder, names: [[0x2E], [0x2E, 0x2E]] + names + extraNames)
            mostOpen = max(mostOpen, handles.count)
            var writer = ByteWriter()
            writer.writeUInt8(102)
            writer.writeUInt32(id)
            writer.writeString(handle)
            return writer.bytes
        case .readDirectory(let id, let handle):
            guard var open = handles[handle], let names = open.names else {
                return status(id, 4)
            }
            if refusesReadingFolders {
                return status(id, 3)
            }
            guard open.position < names.count else {
                return status(id, 1)
            }
            let batch = names[open.position..<min(names.count, open.position + listBatch)]
            open.position += batch.count
            handles[handle] = open
            var writer = ByteWriter()
            writer.writeUInt8(104)
            writer.writeUInt32(id)
            writer.writeUInt32(UInt32(batch.count))
            for name in batch {
                writer.writeString(name)
                writer.writeString([])
                let child = open.path == [0x2F] ? [0x2F] + name : open.path + [0x2F] + name
                let listed = listsLinkTargets ? nodes[resolved(child)] : nodes[child]
                (listed.map { Self.attributes(of: $0, size: reportsSize, times: reportsTimes, claimed: claimedSize) } ?? FileAttributes()).write(to: &writer)
            }
            return writer.bytes
        case .linkStat(let id, let path):
            linkStats[path, default: 0] += 1
            if let replacement = beforeLinkStat?(path, linkStats[path]!) {
                nodes[path] = replacement
            }
            guard let node = nodes[path] else {
                return status(id, 2)
            }
            return attributesReply(id, Self.attributes(of: node, size: reportsSize, times: reportsTimes, claimed: claimedSize))
        case .realPath(let id, let path):
            if let answer = realPaths[path] {
                return nameReply(id, answer)
            }
            guard nodes[resolved(path)] != nil else {
                return status(id, 2)
            }
            return nameReply(id, resolved(path))
        case .stat(let id, let path):
            guard let node = nodes[resolved(path)] else {
                return status(id, 2)
            }
            return attributesReply(id, Self.attributes(of: node, size: reportsSize, times: reportsTimes, claimed: claimedSize))
        case .makeDirectory(let id, let path, _):
            // As OpenSSH: something with the name is a failure, and so is a folder above that is not there.
            guard nodes[path] == nil else {
                return status(id, 4)
            }
            guard let slash = path.lastIndex(of: 0x2F), nodes[slash == 0 ? [0x2F] : Array(path[..<slash])] == .folder else {
                return status(id, 2)
            }
            nodes[path] = .folder
            return status(id, 0)
        case .remove(let id, let path):
            guard let node = nodes[path] else {
                return status(id, 2)
            }
            guard node != .folder else {
                return status(id, 3)
            }
            nodes[path] = nil
            return status(id, 0)
        case .rename(let id, let from, let to):
            guard let node = nodes[from] else {
                return status(id, 2)
            }
            guard nodes[to] == nil else {
                return status(id, 4)
            }
            nodes[to] = node
            nodes[from] = nil
            return status(id, 0)
        case .extended(let id, let name, let payload):
            var reader = ByteReader(payload)
            switch String(decoding: name, as: UTF8.self) {
            case "posix-rename@openssh.com":
                guard let from = try? reader.readString(), let to = try? reader.readString(), let node = nodes[from] else {
                    return status(id, 2)
                }
                nodes[to] = node
                nodes[from] = nil
                return status(id, 0)
            case "fsync@openssh.com":
                return status(id, refusesSync ? 8 : 0)
            default:
                return status(id, 8)
            }
        default:
            return status(Self.id(of: request), 8)
        }
    }

    private func open(id: UInt32, path: [UInt8], flags: OpenFlags, attributes: FileAttributes) -> [UInt8] {
        if let node = nodes[path] {
            if flags.contains(.create) && flags.contains(.exclusive) {
                return status(id, 4)
            }
            guard case .file(var file)? = nodes[resolved(path)] else {
                return status(id, node == .folder ? 3 : 4)
            }
            if flags.contains(.truncate) {
                file.data = []
                nodes[resolved(path)] = .file(file)
            }
        } else {
            guard flags.contains(.create) else {
                return status(id, 2)
            }
            let name = path.split(separator: 0x2F).last.map(Array.init) ?? []
            if refusesTemporaryFiles, name.first == 0x2E, name.suffix(5) == Array(".part".utf8) {
                return status(id, 3)
            }
            let permissions = (attributes.permissions ?? 0o666) & 0o777 & ~0o022
            nodes[path] = .file(File(data: [], permissions: permissions, owner: newOwner))
        }
        lastHandle += 1
        let handle = withUnsafeBytes(of: lastHandle.bigEndian, Array.init)
        handles[handle] = OpenFile(path: path)
        mostOpen = max(mostOpen, handles.count)
        var writer = ByteWriter()
        writer.writeUInt8(102)
        writer.writeUInt32(id)
        writer.writeString(handle)
        return writer.bytes
    }

    private func setAttributes(id: UInt32, path: [UInt8], _ attributes: FileAttributes) -> [UInt8] {
        guard case .file(var file)? = nodes[path] else {
            return status(id, nodes[path] == nil ? 2 : 4)
        }
        if refusesPrivateFiles, attributes.permissions == 0o600 {
            return status(id, 3)
        }
        if refusesSettingDates, attributes.times != nil {
            return status(id, 3)
        }
        if let permissions = attributes.permissions {
            file.permissions = permissions & 0o7777
        }
        if let owner = attributes.owner, !keepsOwners {
            file.owner = owner
        }
        if let times = attributes.times {
            file.modified = times.modified
            file.accessed = times.accessed
        }
        if let size = attributes.size {
            file.data = Array(file.data.prefix(Int(size))) + Array(repeating: 0, count: max(0, Int(size) - file.data.count))
        }
        nodes[path] = .file(file)
        return status(id, 0)
    }

    // Follows a link at the end of a path, as the system does when it opens a file.
    private func resolved(_ path: [UInt8]) -> [UInt8] {
        if case .link(let target)? = nodes[path] {
            return target
        }
        return path
    }

    private static func attributes(of node: Node, size: Bool, times: Bool = true, claimed: UInt64? = nil) -> FileAttributes {
        switch node {
        case .file(let file):
            return FileAttributes(
                size: size ? claimed ?? UInt64(file.data.count) : nil,
                owner: file.owner,
                permissions: 0o100000 | file.permissions,
                times: times ? FileAttributes.Times(accessed: file.accessed ?? file.modified, modified: file.modified) : nil
            )
        case .folder:
            return FileAttributes(size: size ? 0 : nil, permissions: 0o040755)
        case .link(let target):
            return FileAttributes(size: size ? UInt64(target.count) : nil, permissions: 0o120777)
        case .fifo:
            return FileAttributes(size: size ? 0 : nil, permissions: 0o010644)
        }
    }

    private func status(_ id: UInt32, _ code: UInt32) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt8(101)
        writer.writeUInt32(id)
        writer.writeUInt32(code)
        writer.writeString([])
        writer.writeString([])
        return writer.bytes
    }

    private func nameReply(_ id: UInt32, _ name: [UInt8]) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt8(104)
        writer.writeUInt32(id)
        writer.writeUInt32(1)
        writer.writeString(name)
        writer.writeString([])
        FileAttributes().write(to: &writer)
        return writer.bytes
    }

    private func data(_ id: UInt32, _ bytes: [UInt8]) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt8(103)
        writer.writeUInt32(id)
        writer.writeString(bytes)
        return writer.bytes
    }

    private func attributesReply(_ id: UInt32, _ attributes: FileAttributes) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt8(105)
        writer.writeUInt32(id)
        attributes.write(to: &writer)
        return writer.bytes
    }

    private static func id(of request: Request) -> UInt32 {
        var reader = ByteReader(request.encoded())
        _ = try? reader.readUInt8()
        return (try? reader.readUInt32()) ?? 0
    }

    /// Reads a request the client wrote, for the kinds a transfer sends.
    static func decode(_ packet: [UInt8]) -> Request? {
        var reader = ByteReader(packet)
        guard let type = try? reader.readUInt8(), let id = try? reader.readUInt32() else {
            return nil
        }
        do {
            switch type {
            case 3:
                let path = try reader.readString()
                let flags = OpenFlags(rawValue: try reader.readUInt32())
                return .open(id: id, path: path, flags: flags, attributes: try FileAttributes(reading: &reader))
            case 4:
                return .close(id: id, handle: try reader.readString())
            case 5:
                let handle = try reader.readString()
                return .read(id: id, handle: handle, offset: try reader.readUInt64(), length: try reader.readUInt32())
            case 6:
                let handle = try reader.readString()
                let offset = try reader.readUInt64()
                return .write(id: id, handle: handle, offset: offset, data: try reader.readString())
            case 7:
                return .linkStat(id: id, path: try reader.readString())
            case 8:
                return .fileStat(id: id, handle: try reader.readString())
            case 9:
                let path = try reader.readString()
                return .setStat(id: id, path: path, attributes: try FileAttributes(reading: &reader))
            case 10:
                let handle = try reader.readString()
                return .fileSetStat(id: id, handle: handle, attributes: try FileAttributes(reading: &reader))
            case 11:
                return .openDirectory(id: id, path: try reader.readString())
            case 12:
                return .readDirectory(id: id, handle: try reader.readString())
            case 13:
                return .remove(id: id, path: try reader.readString())
            case 14:
                let path = try reader.readString()
                return .makeDirectory(id: id, path: path, attributes: try FileAttributes(reading: &reader))
            case 16:
                return .realPath(id: id, path: try reader.readString())
            case 17:
                return .stat(id: id, path: try reader.readString())
            case 18:
                let from = try reader.readString()
                return .rename(id: id, from: from, to: try reader.readString())
            case 200:
                let name = try reader.readString()
                return .extended(id: id, name: name, data: Array(packet.suffix(reader.remaining)))
            default:
                return nil
            }
        } catch {
            return nil
        }
    }
}
