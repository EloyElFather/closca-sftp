// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

/// Folders, data and a server for the tests that copy files.
enum Fixtures {
    static func name(_ text: String) -> FileName {
        FileName(Array(text.utf8))!
    }

    /// Makes an empty folder in the temporary folder of the user.
    static func folder(_ label: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    /// Returns bytes at random, none of them zero, so that a run of zeros never matches them.
    static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        bytes.withUnsafeMutableBufferPointer { buffer in
            guard let start = buffer.baseAddress else {
                return
            }
            arc4random_buf(start, count)
            // Finds each zero with memchr: a loop over every byte takes seconds in a debug build.
            var next = start
            let end = start + count
            while next < end, let zero = memchr(next, 0, end - next) {
                let byte = zero.assumingMemoryBound(to: UInt8.self)
                byte.pointee = 1
                next = byte + 1
            }
        }
        return bytes
    }

    /// The permissions a file asked to have these gets here, after the umask of this process.
    static func createdPermissions(_ requested: UInt32 = 0o777) throws -> UInt32 {
        let folder = try folder("umask")
        defer { try? FileManager.default.removeItem(at: folder) }
        let descriptor = open(folder.appendingPathComponent("probe").path, O_CREAT | O_EXCL | O_WRONLY, mode_t(requested))
        defer { close(descriptor) }
        var info = stat()
        fstat(descriptor, &info)
        return UInt32(info.st_mode) & 0o777
    }

    static func permissions(_ url: URL) -> UInt32? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return nil
        }
        return UInt32(info.st_mode) & 0o7777
    }

    static func modified(_ url: URL) -> Int? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return nil
        }
        return info.st_mtimespec.tv_sec
    }

    static func identity(_ url: URL) -> LocalIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return nil
        }
        return LocalIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino)
    }

    static func setModified(_ url: URL, _ seconds: Int) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(seconds))], ofItemAtPath: url.path)
    }

    /// Reads an extended attribute of a path, without following a link.
    static func extendedAttribute(_ name: String, of url: URL) -> [UInt8]? {
        let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0 else {
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: size)
        let read = getxattr(url.path, name, &bytes, size, 0, XATTR_NOFOLLOW)
        return read == size ? bytes : nil
    }

    /// The names in a folder.
    static func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    static func appendBytes(_ count: Int, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x41, count: count))
        try handle.close()
    }
}

/// An sftp-server of this Mac, with its own umask, whose packets are recorded.
struct SFTPServerBench {
    let transport: ProcessTransport
    let recorder: RecordingLoop
    let session: SFTPSession

    init(umask: String = "022") throws {
        transport = try ProcessTransport(executableURL: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-u", umask])
        endIfStuck(transport.process, after: 60)
        recorder = RecordingLoop(transport)
        session = try SFTPSession(transport: recorder)
    }

    /// Kills the server at once, as a cut connection would end it.
    func kill() {
        Darwin.kill(transport.process.processIdentifier, SIGKILL)
    }

    /// The data bytes asked with READ since a count of the packets.
    func readBytes(after packets: Int = 0) -> Int {
        recorder.sent.dropFirst(packets).compactMap(RecordingLoop.read).reduce(0) { $0 + Int($1.length) }
    }

    /// The data bytes sent with WRITE since a count of the packets.
    func writtenBytes(after packets: Int = 0) -> Int {
        recorder.sent.dropFirst(packets).compactMap(RecordingLoop.write).reduce(0) { $0 + $1.count }
    }
}

/// Copies one file with a runner of its own, in a lane, and returns how it finished.
func copyOne(
    _ request: CopyRequest,
    session: SFTPSession,
    limits: SFTPLimits = .standard,
    lane: CopyRunner.Lane = .queue,
    control: CopyControl = CopyControl(),
    onEvent: (CopyRunner.Event) -> Void = { _ in },
    freeSpace: (@Sendable (Int32) -> CopyRunner.DiskSpace?)? = nil
) -> Result<CopyOutcome, CopyError> {
    let runner = CopyRunner(session: session, limits: limits, freeSpace: freeSpace ?? CopyRunner.freeSpace, lane: lane)
    var pending: CopyRequest? = request
    var result: Result<CopyOutcome, CopyError>?
    runner.run(next: {
        defer { pending = nil }
        return pending.map { (request: $0, tag: UInt64(7)) }
    }, control: control) { event in
        onEvent(event)
        if case .finished(7, let finished) = event {
            result = finished
        }
    }
    guard let result else {
        Issue.record("The copy did not finish")
        return .failure(.stopped)
    }
    return result
}

extension CopyRequest {
    static func download(_ name: String, from remote: URL, to local: URL, as localName: String? = nil, replacing: Replacing? = nil, resume: Bool = false) throws -> CopyRequest {
        try download(name, from: remote.path, to: local, as: localName, replacing: replacing, resume: resume)
    }

    static func download(
        _ name: String, from remote: String, to local: URL, as localName: String? = nil,
        replacing: Replacing? = nil, resume: Bool = false, followsLink: Bool = false
    ) throws -> CopyRequest {
        CopyRequest(
            direction: .download,
            remoteFolder: Array(remote.utf8),
            remoteName: Fixtures.name(name),
            localFolder: try LocalFolder(opening: Array(local.path.utf8)),
            localName: Fixtures.name(localName ?? name),
            replacing: replacing,
            resume: resume,
            followsLink: followsLink
        )
    }

    static func upload(_ name: String, from local: URL, to remote: URL, as remoteName: String? = nil, replacing: Replacing? = nil, resume: Bool = false) throws -> CopyRequest {
        try upload(name, from: local, to: remote.path, as: remoteName, replacing: replacing, resume: resume)
    }

    static func upload(
        _ name: String, from local: URL, to remote: String, as remoteName: String? = nil,
        replacing: Replacing? = nil, resume: Bool = false, followsLink: Bool = false
    ) throws -> CopyRequest {
        CopyRequest(
            direction: .upload,
            remoteFolder: Array(remote.utf8),
            remoteName: Fixtures.name(remoteName ?? name),
            localFolder: try LocalFolder(opening: Array(local.path.utf8)),
            localName: Fixtures.name(name),
            replacing: replacing,
            resume: resume,
            followsLink: followsLink
        )
    }
}

extension TransferQueue.Server {
    /// A server of the tests, by the host of its account, with no server on the way.
    static func named(_ host: String) -> Self {
        Self(account: try! ServerAccount(user: "root", host: host, port: 1), jump: nil)
    }
}
