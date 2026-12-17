// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// A hash of bytes that is the same in every run of the program, unlike `Hasher`, so that a name made from it can be found again.
enum StableHash {
    /// Hashes bytes with FNV-1a of 64 bits.
    static func fnv1a64(_ bytes: [UInt8]) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}

/// The names of the files a copy writes before the file is in its place: partial files on this Mac, temporary ones on the server.
///
/// A name that would pass 255 bytes, the limit of most file systems, gets a short name made
/// from a hash, so that the copy never fails for the length of a name it made up.
enum PartialName {
    /// The most bytes of a name; within it a name also fits the 255 UTF-16 units of APFS.
    static let maxLength = 255

    private static let suffix = Array(".part".utf8)

    /// Names the partial file of a download: `<name>.part`, or `.sftp-<16 hex>.part` if that does not fit.
    static func local(for name: FileName) -> FileName {
        local(for: name, attempt: 0)
    }

    /// Names the partial file of a download when the names of earlier attempts are taken by files that are not ours: `<name>.<attempt>.part`.
    static func local(for name: FileName, attempt: Int) -> FileName {
        let middle = attempt == 0 ? [] : Array(".\(attempt)".utf8)
        let full = name.bytes + middle + suffix
        guard full.count > maxLength else {
            return FileName(full)!
        }
        let seed = attempt == 0 ? name.bytes : name.bytes + bigEndian(UInt64(attempt))
        return short(StableHash.fnv1a64(seed))
    }

    /// Names the temporary file of an upload, hidden: `.<name>.<marker in 16 hex>.part`, or `.sftp-<16 hex>.part` if that does not fit.
    static func remote(for name: FileName, marker: UInt64) -> FileName {
        let full = [0x2E] + name.bytes + [0x2E] + hex(marker) + suffix
        guard full.count > maxLength else {
            return FileName(full)!
        }
        return short(StableHash.fnv1a64(name.bytes + bigEndian(marker)))
    }

    private static func short(_ hash: UInt64) -> FileName {
        FileName(Array(".sftp-".utf8) + hex(hash) + suffix)!
    }

    private static func hex(_ value: UInt64) -> [UInt8] {
        let digits = Array(String(value, radix: 16).utf8)
        return Array(repeating: 0x30, count: 16 - digits.count) + digits
    }

    private static func bigEndian(_ value: UInt64) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian, Array.init)
    }
}

/// The mark a download leaves on its partial file, as an extended attribute, so that a later copy can tell the file is ours and where to go on.
///
/// It is 20 bytes, big-endian: the size and the modification date the original had on the server,
/// and how many bytes from the start were forced to the disk.
struct ResumeRecord: Equatable {
    /// The name of the extended attribute.
    static let attributeName = "io.github.eloyelfather.sftpclient.partial"

    /// The size of the original, or `UInt64.max` when the server did not say it; such a file is never resumed.
    let size: UInt64
    /// The modification date of the original, in seconds since 1970.
    let modified: UInt32
    /// The bytes from the start that are on the disk: every one of them was confirmed and then forced there.
    let safe: UInt64

    init(size: UInt64, modified: UInt32, safe: UInt64) {
        self.size = size
        self.modified = modified
        self.safe = safe
    }

    /// Reads a mark, or returns `nil` if the bytes are not one.
    init?(bytes: [UInt8]) {
        guard bytes.count == 20 else {
            return nil
        }
        var reader = ByteReader(bytes)
        guard let size = try? reader.readUInt64(),
              let modified = try? reader.readUInt32(),
              let safe = try? reader.readUInt64() else {
            return nil
        }
        self.init(size: size, modified: modified, safe: safe)
    }

    /// The 20 bytes of the mark.
    var bytes: [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt64(size)
        writer.writeUInt32(modified)
        writer.writeUInt64(safe)
        return writer.bytes
    }
}

extension CopyRequest {
    /// Tells whether a partial file of ours is there for this copy to go on from.
    ///
    /// For a download it is a partial file on this Mac, under any of the names a download takes,
    /// with our mark for a file of this size and date. For an upload it is the temporary file on the
    /// server named after this very file of this Mac, which LSTAT says is a regular file. Whether
    /// its bytes match is checked when the copy goes on from it.
    public func hasPartial(size: UInt64?, modified: UInt32?, on session: SFTPSession) -> Bool {
        switch direction {
        case .download:
            guard let size else {
                return false
            }
            return localPartials().contains { $0.record.size == size && $0.record.modified == (modified ?? 0) }
        case .upload:
            return remoteTemporary(on: session) != nil
        }
    }

    /// Uploads: the name of the temporary file an upload of this very file of this Mac makes in `remoteFolder`; `nil`
    /// for a download, or when the file of this Mac is not a regular file.
    public var temporaryName: FileName? {
        guard direction == .upload else {
            return nil
        }
        var info = stat()
        guard LocalFolder.withName(localName, { fstatat(localFolder.descriptor, $0, &info, followsLink ? 0 : AT_SYMLINK_NOFOLLOW) }) == 0,
              info.st_mode & S_IFMT == S_IFREG else {
            return nil
        }
        return PartialName.remote(for: remoteName, marker: FileUpload.marker(of: info))
    }

    /// Downloads: the partial files of ours this copy left on this Mac, by their identity; none for an upload.
    public func partialIdentities() -> [LocalIdentity] {
        direction == .download ? localPartials().map(\.identity) : []
    }

    /// Removes the partial file or temporary file of ours this copy left, as far as it can; one that is not ours is never touched.
    ///
    /// Without a session only a partial file of this Mac can be removed.
    public func removePartial(on session: SFTPSession?) {
        switch direction {
        case .download:
            for partial in localPartials() {
                _ = LocalFolder.withName(partial.name) { unlinkat(localFolder.descriptor, $0, 0) }
            }
        case .upload:
            if let session, let temporary = remoteTemporary(on: session) {
                try? session.remove(temporary, priority: .control)
            }
        }
    }

    // The partial files of a download on this Mac that carry our mark, never through a link.
    private func localPartials() -> [(name: FileName, record: ResumeRecord, identity: LocalIdentity)] {
        (0..<FileDownload.partialAttempts).compactMap { attempt in
            let name = PartialName.local(for: localName, attempt: attempt)
            let descriptor = LocalFolder.withName(name) { openat(localFolder.descriptor, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
            guard descriptor >= 0 else {
                return nil
            }
            defer { close(descriptor) }
            var info = stat()
            var bytes = [UInt8](repeating: 0, count: 32)
            let length = fgetxattr(descriptor, ResumeRecord.attributeName, &bytes, bytes.count, 0, 0)
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, length >= 0,
                  let record = ResumeRecord(bytes: Array(bytes.prefix(length))) else {
                return nil
            }
            return (name, record, LocalIdentity(info))
        }
    }

    // The path of the temporary file an upload of this file of this Mac leaves on the server, if a regular file has it.
    private func remoteTemporary(on session: SFTPSession) -> [UInt8]? {
        guard let name = temporaryName else {
            return nil
        }
        let path = FileCopy.join(remoteFolder, name)
        guard let attributes = try? session.linkAttributes(of: path, priority: .control), FileCopy.kind(attributes) == FileCopy.regularFile else {
            return nil
        }
        return path
    }
}
