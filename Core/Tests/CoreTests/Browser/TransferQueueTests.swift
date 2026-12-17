// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

@Suite("Transfer queue", .timeLimit(.minutes(2)))
@MainActor
struct TransferQueueTests {
    // What a queue wrote to the log.
    @MainActor
    private final class Log {
        var lines: [String] = []
    }

    private struct Setup {
        let queue: TransferQueue
        let log: Log
        let local: PaneModel
        let remote: PaneModel
    }

    private func setup(silenceNotice: TimeInterval = CopyRunner.silenceNotice) -> Setup {
        let log = Log()
        let local = PaneModel(worker: Worker(name: "queue test local pane"))
        let remote = PaneModel(worker: Worker(name: "queue test remote pane"))
        let queue = TransferQueue(local: local, remote: remote, log: { log.lines.append($0) }, silenceNotice: silenceNotice)
        return Setup(queue: queue, log: log, local: local, remote: remote)
    }

    // MARK: Helpers

    private static func eventually(seconds: TimeInterval = 30, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private static func path(_ url: URL) -> FilePath {
        FilePath(absolute: Array(url.path.utf8))!
    }

    private static func item(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.Item? {
        queue.items.first { $0.id == id }
    }

    private static func state(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.State? {
        item(queue, id)?.state
    }

    private static func ended(_ queue: TransferQueue, _ id: TransferQueue.ID) -> Bool {
        switch state(queue, id) {
        case .finished, .stopped:
            true
        default:
            false
        }
    }

    private static func report(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.Report? {
        switch state(queue, id) {
        case .finished(let report), .stopped(let report):
            report
        default:
            nil
        }
    }

    private static func conflict(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.Conflict? {
        if case .deciding(let conflict) = state(queue, id) {
            return conflict
        }
        return nil
    }

    // The failures of a report, by the name each was told with.
    private static func failures(_ report: TransferQueue.Report) -> [String: TransferQueue.FailureReason] {
        Dictionary(report.failures.map { ($0.name, $0.reason) }) { first, _ in first }
    }

    private static func done(_ count: Int, skipped: Int = 0, omitted: Int = 0) -> TransferQueue.Report {
        TransferQueue.Report(done: count, skipped: skipped, omitted: omitted, failures: [], failureCount: 0, stopped: false, lostConnection: false)
    }

    // Writes files of random bytes at paths inside a folder, making the folders on the way, and returns what each holds.
    @discardableResult
    private static func write(_ files: [String: Int], in folder: URL) throws -> [String: Data] {
        var written: [String: Data] = [:]
        for (path, size) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = Data(Fixtures.randomBytes(size))
            try data.write(to: url)
            written[path] = data
        }
        return written
    }

    // What every file below a folder holds, by its path inside the folder.
    private static func contents(of folder: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                continue
            }
            let relative = String(url.standardizedFileURL.path.dropFirst(folder.standardizedFileURL.path.count + 1))
            found[relative] = try Data(contentsOf: url)
        }
        return found
    }

    // The names below a folder that are partial or temporary files.
    private static func partials(in folder: URL) -> [String] {
        let enumerator = FileManager.default.enumerator(atPath: folder.path)
        var found: [String] = []
        while let path = enumerator?.nextObject() as? String {
            if path.hasSuffix(".part") {
                found.append(path)
            }
        }
        return found
    }

    // The rows of names in a folder of this Mac, as a pane lists them; the sftp-server of the tests serves this Mac too.
    private static func rows(_ names: [String], in folder: URL) throws -> [FileItem] {
        var all: [FileItem] = []
        try LocalDirectory().list(path(folder)) { all += $0 }
        return try names.map { wanted in
            try #require(all.first { $0.name.bytes == Array(wanted.utf8) })
        }
    }

    private static func fileRow(_ text: String, size: Int) -> FileItem {
        FileItem(name: name(text), attributes: FileAttributes(size: UInt64(size), permissions: 0o100644))
    }

    private static func folderRow(_ text: String) -> FileItem {
        FileItem(name: name(text), attributes: FileAttributes(permissions: 0o040755))
    }

    private static func memoryServer() throws -> (server: MemorySFTPServer, transport: ScriptedTransport, session: SFTPSession) {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        let transport = server.transport()
        return (server, transport, try SFTPSession(transport: transport))
    }

    // A transport the memory server answers, except the packets `drops` says to leave unanswered.
    private static func transport(of server: MemorySFTPServer, dropping drops: @escaping @Sendable ([UInt8]) -> Bool) -> ScriptedTransport {
        ScriptedTransport { packet in drops(packet) ? [] : server.answer(packet) }
    }

    // Holds the replies of a server while it is closed, as a server that does not answer.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var closed = false
        // How many more requests get their replies before it closes again; nil: no end.
        private var allowance: Int?
        private var held: [[UInt8]] = []

        func close() {
            lock.withLock { closed = true }
        }

        // Returns the replies held, and lets the replies of this many more requests through before it closes again, or all with nil.
        func open(letting count: Int?) -> [[UInt8]] {
            lock.withLock {
                closed = false
                allowance = count
                defer { held = [] }
                return held
            }
        }

        func pass(_ replies: [[UInt8]]) -> [[UInt8]] {
            lock.withLock {
                if !closed, let left = allowance, left <= 0 {
                    closed = true
                }
                if closed {
                    held += replies
                    return []
                }
                allowance = allowance.map { $0 - 1 }
                return replies
            }
        }
    }

    private static func serverPath(_ text: String) -> FilePath {
        FilePath(absolute: Array(text.utf8))!
    }

    // The data of a file of the memory server.
    private static func data(at path: String, of server: MemorySFTPServer) -> [UInt8]? {
        if case .file(let file)? = server.node(at: path) {
            return file.data
        }
        return nil
    }

    private static func setModified(_ url: URL, _ seconds: Int) throws {
        try Fixtures.setModified(url, seconds)
    }

    // MARK: Copying

    @Test("Uploads a folder of three levels as it is, and knows every file of it once the walk ends")
    func uploadsAFolder() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(["sec/a.php": 1_000, "sec/b/c.php": 70_000, "sec/b/d/e.php": 5], in: local)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec", "sec"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(Self.state(setup.queue, id) == .preparing)
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let item = try #require(Self.item(setup.queue, id))
        #expect(item.state == .finished(Self.done(3)))
        #expect(item.progress.filesKnown == 3)
        #expect(item.progress.filesDone == 3)
        #expect(item.progress.walkFinished)
        #expect(item.progress.knownBytes == 71_005)
        #expect(item.progress.confirmedBytes == 71_005)
        #expect(item.title == "sec")
        #expect(item.count == 1)
        #expect(item.direction == .upload)
        #expect(try Self.contents(of: remote) == files.mapValues { $0 })
        #expect(Self.partials(in: remote).isEmpty)
    }

    @Test("Downloads a folder of three levels as it is, with the mark of quarantine on every file")
    func downloadsAFolder() async throws {
        let remote = try Fixtures.folder("queue-remote")
        let local = try Fixtures.folder("queue-local")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(["sec/a.php": 1_000, "sec/b/c.php": 70_000, "sec/b/d/e.php": 5, "top.txt": 300], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.download(try Self.rows(["sec", "top.txt"], in: remote), from: Self.path(remote), to: Self.path(local)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(4)))
        #expect(try Self.contents(of: local) == files)
        for path in files.keys {
            #expect(Fixtures.extendedAttribute("com.apple.quarantine", of: local.appendingPathComponent(path)) != nil)
        }
        #expect(Self.item(setup.queue, id)?.count == 2)
        #expect(Self.partials(in: local).isEmpty)
    }

    @Test("Copies a folder of more files than wait for the copy at once")
    func copiesManyFiles() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(Dictionary(uniqueKeysWithValues: (0..<400).map { ("many/f-\($0)", 100) }), in: local)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["many"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(400)))
        #expect(try Self.contents(of: remote) == files)
    }

    @Test("Merges with a folder that is already at the destination: what is only there stays")
    func mergesFolders() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(["sec/a.php": 100, "sec/in/b.php": 200], in: local)
        let kept = try Self.write(["sec/only-there.txt": 50, "sec/in/also-there.txt": 60], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(2)))
        #expect(try Self.contents(of: remote) == files.merging(kept) { new, _ in new })
    }

    @Test("Makes no listing of a folder of the server it has just made")
    func listsNoFolderItMade() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Self.write(["sec/a": 10, "sec/b/c": 10, "sec/b/d/e": 10], in: local)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(3)))
        let listed = bench.recorder.sent.filter { $0.first == 11 }.map { packet -> String in
            var reader = ByteReader(packet)
            _ = try? reader.readUInt8()
            _ = try? reader.readUInt32()
            return String(decoding: (try? reader.readString()) ?? [], as: UTF8.self)
        }
        #expect(listed == [remote.path])
    }

    // MARK: Conflicts

    @Test("Asks at the first file that exists, with what both are, and replaces them all when told to do the same with the rest")
    func asksAndReplacesAll() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(["sec/a.php": 1_000, "sec/b.php": 2_000, "sec/c.php": 3_000], in: local)
        try Self.write(["sec/a.php": 10, "sec/b.php": 20], in: remote)
        for (name, seconds) in [("a.php", 1_600_000_000), ("b.php", 1_600_000_100)] {
            try Self.setModified(remote.appendingPathComponent("sec/\(name)"), seconds)
            try Self.setModified(local.appendingPathComponent("sec/\(name)"), seconds + 5_000)
        }
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        let conflict = try #require(Self.conflict(setup.queue, id))
        let (old, new, seconds): (UInt64, UInt64, Int) = conflict.name == "a.php" ? (10, 1_000, 1_600_000_000) : (20, 2_000, 1_600_000_100)
        #expect(["a.php", "b.php"].contains(conflict.name))
        #expect(conflict.folder == Self.path(remote).appending(name("sec")).displayText)
        #expect(conflict.existing == TransferQueue.FileFacts(size: old, modified: Date(timeIntervalSince1970: TimeInterval(seconds))))
        #expect(conflict.incoming == TransferQueue.FileFacts(size: new, modified: Date(timeIntervalSince1970: TimeInterval(seconds + 5_000))))
        #expect(!conflict.canContinue)

        setup.queue.decide(.replace, forAll: true, item: id)

        #expect(Self.state(setup.queue, id) != nil && Self.conflict(setup.queue, id) == nil)
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(3)))
        #expect(try Self.contents(of: remote) == files)
    }

    @Test("Replaces only what changed, and counts what is the same as skipped")
    func replacesWhatChanged() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(["sec/same.php": 1_000, "sec/changed.php": 2_000], in: local)
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("sec"), withIntermediateDirectories: false)
        try files["sec/same.php"]!.write(to: remote.appendingPathComponent("sec/same.php"))
        try Data(Fixtures.randomBytes(2_000)).write(to: remote.appendingPathComponent("sec/changed.php"))
        for name in ["same.php", "changed.php"] {
            try Self.setModified(local.appendingPathComponent("sec/\(name)"), 1_650_000_000)
        }
        try Self.setModified(remote.appendingPathComponent("sec/same.php"), 1_650_000_000)
        try Self.setModified(remote.appendingPathComponent("sec/changed.php"), 1_640_000_000)
        let untouched = Fixtures.identity(remote.appendingPathComponent("sec/same.php"))
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec"], in: local), from: Self.path(local), to: Self.path(remote)))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        setup.queue.decide(.replaceIfChanged, forAll: true, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(1, skipped: 1)))
        #expect(try Self.contents(of: remote) == files)
        #expect(Fixtures.identity(remote.appendingPathComponent("sec/same.php")) == untouched)
        #expect(Self.item(setup.queue, id)?.progress.passedBytes == 1_000)
        #expect(Self.item(setup.queue, id)?.progress.fraction == 1)
    }

    @Test("Skips the files that exist when told to, and copies the rest")
    func skipsWhatExists() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(["sec/a.php": 1_000, "sec/b.php": 2_000, "sec/new.php": 3_000], in: local)
        let old = try Self.write(["sec/a.php": 10, "sec/b.php": 20], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec"], in: local), from: Self.path(local), to: Self.path(remote)))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        setup.queue.decide(.skip, forAll: true, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(1, skipped: 2)))
        #expect(try Self.contents(of: remote) == old.merging(["sec/new.php": files["sec/new.php"]!]) { _, new in new })
    }

    @Test("Cancels the whole copy from a conflict, keeping what was copied")
    func cancelsFromAConflict() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(["sec/a.php": 1_000, "sec/b.php": 2_000, "sec/c.php": 3_000], in: local)
        let old = try Self.write(["sec/b.php": 20], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec"], in: local), from: Self.path(local), to: Self.path(remote)))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        setup.queue.decide(.cancel, forAll: false, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let report = try #require(Self.report(setup.queue, id))
        guard case .stopped = Self.state(setup.queue, id) else {
            Issue.record("The copy did not stop")
            return
        }
        #expect(report.stopped)
        let copied = try Self.contents(of: remote)
        #expect(copied["sec/b.php"] == old["sec/b.php"])
        for (path, data) in copied where path != "sec/b.php" {
            #expect(data == files[path])
        }
        #expect(Self.partials(in: remote).isEmpty)
    }

    @Test("Offers to continue a download from a partial file of ours that an earlier copy left, and continues from it")
    func continuesADownload() async throws {
        let remote = try Fixtures.folder("queue-remote")
        let local = try Fixtures.folder("queue-local")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let size = 20 * 1_024 * 1_024
        let files = try Self.write(["big": size], in: remote)
        try Self.write(["big": 5], in: local)
        let bench = try SFTPServerBench()
        let earlier = try CopyRequest.download(
            "big", from: remote, to: local, replacing: .local(try #require(Fixtures.identity(local.appendingPathComponent("big"))))
        )
        let session = bench.session
        let paused = await Task.detached {
            let control = CopyControl()
            return copyOne(earlier, session: session, control: control) { event in
                if case .progress(_, let confirmed) = event, confirmed >= 10 << 20 {
                    control.pause()
                }
            }
        }.value
        #expect(paused == .failure(.stopped))
        #expect(Self.partials(in: local) == ["big.part"])
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))
        let before = bench.recorder.sent.count

        let id = try #require(setup.queue.download(try Self.rows(["big"], in: remote), from: Self.path(remote), to: Self.path(local)))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        #expect(Self.conflict(setup.queue, id)?.canContinue == true)
        setup.queue.decide(.continueCopy, forAll: false, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(1)))
        #expect(try Self.contents(of: local) == files)
        #expect(bench.readBytes(after: before) < size)
    }

    @Test("Offers to continue an upload from a temporary file of ours that an earlier copy left, and continues from it")
    func continuesAnUpload() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let size = 20 * 1_024 * 1_024
        let files = try Self.write(["big": size], in: local)
        try Self.write(["big": 5], in: remote)
        let bench = try SFTPServerBench()
        let earlier = try CopyRequest.upload("big", from: local, to: remote, replacing: .remote)
        let session = bench.session
        let limits = try session.limits()
        let paused = await Task.detached {
            let control = CopyControl()
            return copyOne(earlier, session: session, limits: limits, control: control) { event in
                if case .progress(_, let confirmed) = event, confirmed >= 10 << 20 {
                    control.pause()
                }
            }
        }.value
        #expect(paused == .failure(.stopped))
        #expect(Self.partials(in: remote).count == 1)
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))
        let before = bench.recorder.sent.count

        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.path(remote)))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        #expect(Self.conflict(setup.queue, id)?.canContinue == true)
        setup.queue.decide(.continueCopy, forAll: false, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(1)))
        #expect(try Self.contents(of: remote) == files)
        #expect(bench.writtenBytes(after: before) < size)
    }

    // MARK: What is never copied over

    @Test("Never follows or replaces a link at the destination of an upload, and never asks about it")
    func leavesRemoteLinksAlone() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Self.write(["sec/x.php": 100, "sec/in/y.php": 100, "f.txt": 100], in: local)
        let kept = try Self.write(["elsewhere/keep.txt": 30, "target.txt": 40], in: remote)
        try FileManager.default.createSymbolicLink(atPath: remote.appendingPathComponent("sec").path, withDestinationPath: "elsewhere")
        try FileManager.default.createSymbolicLink(atPath: remote.appendingPathComponent("f.txt").path, withDestinationPath: "target.txt")
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec", "f.txt"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let report = try #require(Self.report(setup.queue, id))
        #expect(Self.failures(report) == ["sec": .destinationIsLink, "f.txt": .destinationIsLink])
        #expect(report.failureCount == 2)
        #expect(report.done == 0)
        #expect(Self.item(setup.queue, id)?.progress.passedBytes == 100)
        #expect(try Self.contents(of: remote) == kept)
        #expect(Self.partials(in: remote).isEmpty)
    }

    @Test("Never follows or replaces a link at the destination of a download, and never asks about it")
    func leavesLocalLinksAlone() async throws {
        let remote = try Fixtures.folder("queue-remote")
        let local = try Fixtures.folder("queue-local")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Self.write(["sec/x.php": 100, "f.txt": 100], in: remote)
        let kept = try Self.write(["elsewhere/keep.txt": 30, "target.txt": 40], in: local)
        try FileManager.default.createSymbolicLink(atPath: local.appendingPathComponent("sec").path, withDestinationPath: "elsewhere")
        try FileManager.default.createSymbolicLink(atPath: local.appendingPathComponent("f.txt").path, withDestinationPath: "target.txt")
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.download(try Self.rows(["sec", "f.txt"], in: remote), from: Self.path(remote), to: Self.path(local)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let report = try #require(Self.report(setup.queue, id))
        #expect(Self.failures(report) == ["sec": .destinationIsLink, "f.txt": .destinationIsLink])
        #expect(try Self.contents(of: local) == kept)
        #expect(Self.partials(in: local).isEmpty)
        #expect(setup.log.lines.first == "Download 2 items to " + LogText.quoted(Self.path(local).displayText))
        #expect(setup.log.lines.contains("Could not download " + LogText.quoted("f.txt") + ": a link at the destination, never followed or replaced"))
        #expect(setup.log.lines.last == "Downloaded 0; 2 failed")
    }

    @Test("Never puts a file where a folder is, nor a folder where a file is")
    func keepsFilesAndFoldersApart() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Self.write(["sec/x.php": 100, "f.txt": 100], in: local)
        let kept = try Self.write(["sec": 30, "f.txt/inside": 40], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec", "f.txt"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let report = try #require(Self.report(setup.queue, id))
        #expect(Self.failures(report) == ["sec": .destinationIsFile, "f.txt": .destinationIsFolder])
        #expect(try Self.contents(of: remote) == kept)
        #expect(Self.item(setup.queue, id)?.progress.filesKnown == 1)
        #expect(Self.item(setup.queue, id)?.progress.filesDone == 1)

        let back = try Fixtures.folder("queue-back")
        defer { try? FileManager.default.removeItem(at: back) }
        let there = try Self.write(["sec": 30, "f.txt/inside": 40], in: back)
        #expect(mkfifo(back.appendingPathComponent("pipe").path, 0o600) == 0)
        try Self.write(["pipe": 10], in: local)
        let down = try #require(setup.queue.download(try Self.rows(["sec", "f.txt", "pipe"], in: local), from: Self.path(local), to: Self.path(back)))
        #expect(await Self.eventually { Self.ended(setup.queue, down) })
        #expect(Self.report(setup.queue, down).map(Self.failures) == ["sec": .destinationIsFile, "f.txt": .destinationIsFolder, "pipe": .destinationExists])
        #expect(try Self.contents(of: back) == there)
    }

    @Test("Downloads one of two names this Mac takes as one, and fails the other as a clash, files and folders")
    func failsNameClashes() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let (server, _, session) = try Self.memoryServer()
        // Swift takes the two forms of é as one string, so these are kept as a list and told apart by their bytes.
        let data: [(name: String, bytes: [UInt8])] = [
            ("Foto.jpg", Fixtures.randomBytes(300_000)), ("foto.jpg", Fixtures.randomBytes(200_000)),
            ("\u{E9}.txt", Fixtures.randomBytes(1_000)), ("e\u{301}.txt", Fixtures.randomBytes(2_000)),
        ]
        for file in data {
            server.put(.file(.init(data: file.bytes)), at: "/r/" + file.name)
        }
        server.put(.folder, at: "/r/Docs")
        server.put(.file(.init(data: [1, 2, 3])), at: "/r/Docs/one")
        server.put(.folder, at: "/r/docs")
        server.put(.file(.init(data: [4, 5])), at: "/r/docs/two")
        let rows = data.map { Self.fileRow($0.name, size: $0.bytes.count) } + [Self.folderRow("Docs"), Self.folderRow("docs")]
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.download(rows, from: Self.serverPath("/r"), to: Self.path(local)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let report = try #require(Self.report(setup.queue, id))
        #expect(report.failureCount == 3)
        #expect(report.failures.allSatisfy { $0.reason == .nameClash })
        #expect(report.done == 3)
        for pair in [data[0...1], data[2...3]] {
            let kept = pair.filter { file in !report.failures.contains { Array($0.name.utf8) == Array(file.name.utf8) } }
            #expect(kept.count == 1)
            if let kept = kept.first {
                #expect(try Data(contentsOf: local.appendingPathComponent(kept.name)) == Data(kept.bytes))
            }
        }
        #expect(Fixtures.names(in: local).count == 3)
        let folder = try #require(Fixtures.names(in: local).first { $0.lowercased() == "docs" })
        #expect(Fixtures.names(in: local.appendingPathComponent(folder)).count == 1)
        #expect(Self.partials(in: local).isEmpty)
    }

    @Test("Never lets one of two names this Mac takes as one replace the other, even when told to replace them all")
    func failsNameClashesWhenReplacingAll() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["FOTO.JPG": 5], in: local)
        let (server, _, session) = try Self.memoryServer()
        let data: [String: [UInt8]] = ["Foto.jpg": Fixtures.randomBytes(300_000), "foto.jpg": Fixtures.randomBytes(200_000)]
        for (name, bytes) in data {
            server.put(.file(.init(data: bytes)), at: "/r/" + name)
        }
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.download(data.map { Self.fileRow($0.key, size: $0.value.count) }, from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        setup.queue.decide(.replace, forAll: true, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let report = try #require(Self.report(setup.queue, id))
        #expect(report.done == 1)
        #expect(report.failures.map(\.reason) == [.nameClash])
        let kept = try #require(data.keys.first { $0 != report.failures.first?.name })
        #expect(Fixtures.names(in: local).count == 1)
        #expect(try Data(contentsOf: local.appendingPathComponent(Fixtures.names(in: local)[0])) == Data(data[kept]!))
    }

    @Test("Leaves out what the walk does not copy: links inside folders, special files and names the app marks")
    func leavesOutWhatTheWalkSkips() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Self.write(["sec/ok.php": 10, "sec/.DS_Store": 10, "sec/._ok.php": 10, "sec/bad\u{202E}gpj.exe": 10], in: local)
        try FileManager.default.createSymbolicLink(atPath: local.appendingPathComponent("sec/link").path, withDestinationPath: "/etc")
        #expect(mkfifo(local.appendingPathComponent("sec/pipe").path, 0o600) == 0)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let report = try #require(Self.report(setup.queue, id))
        #expect(report.done == 1)
        #expect(report.omitted == 2)
        #expect(Self.failures(report) == ["sec/link": .link, "sec/pipe": .special, "sec/bad⟨202E⟩gpj.exe": .suspiciousName])
        #expect(Set(try Self.contents(of: remote).keys) == ["sec/ok.php"])
        #expect(setup.log.lines.last == "Uploaded 1; 2 omitted; 3 failed")
    }

    // MARK: Pausing, stopping and losing the connection

    @Test("Pauses after what is in flight, keeps the temporary file, and on resuming sends nothing it finished")
    func pausesAndResumes() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        // Larger than what may be in flight, so that what waits for the held reply is not the last of its file.
        let files = try Self.write(["a": 8 << 20, "b": 8 << 20, "c": 8 << 20], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.upload(try Self.rows(["a", "b", "c"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 && Self.item(setup.queue, id)?.progress.filesDone == 2 })
        #expect(Self.state(setup.queue, id) == .copying)
        setup.queue.pause(id)
        #expect(Self.state(setup.queue, id) == .pausing)
        setup.queue.decide(.replace, forAll: true, item: id)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(Self.state(setup.queue, id) == .pausing)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(setup.queue, id) == .paused })
        let temporary = try #require(server.paths.first { $0.hasSuffix(".part") })
        let unfinished = String(temporary.dropFirst("/r/.".count).prefix(1))
        let asked = server.requests.count

        setup.queue.resume(id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(3)))
        for (name, data) in files {
            #expect(Self.data(at: "/r/" + name, of: server) == Array(data))
        }
        let opened = server.requests.dropFirst(asked).compactMap { request -> String? in
            if case .open(_, let path, _, _) = request {
                return String(decoding: path, as: UTF8.self)
            }
            return nil
        }
        #expect(opened.contains { $0.hasPrefix("/r/.\(unfinished).") })
        #expect(opened.allSatisfy { $0.hasPrefix("/r/.\(unfinished).") })
        #expect(setup.log.lines == [
            "Upload 3 items to " + LogText.quoted("/r"), "Uploaded 2; paused",
            "Resume: upload 3 items to " + LogText.quoted("/r"), "Uploaded 3",
        ])
        #expect(!server.paths.contains { $0.hasSuffix(".part") })
    }

    @Test("Stops an upload at once, removing its temporary file")
    func stopsAnUpload() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["big": 1_024 * 1_024], in: local)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.holdsFirstWrite = true
        // The server takes its time with each REMOVE: the item ends only once what it removes is gone.
        let session = try SFTPSession(transport: ScriptedTransport { packet in
            if packet.first == 13 {
                usleep(200_000)
            }
            return server.answer(packet)
        })
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 && (Self.item(setup.queue, id)?.progress.confirmedBytes ?? 0) > 0 })
        setup.queue.stop(id)

        #expect(await Self.eventually(seconds: 5) { Self.ended(setup.queue, id) })
        guard case .stopped(let report) = Self.state(setup.queue, id) else {
            Issue.record("The copy did not stop")
            return
        }
        #expect(report.stopped)
        #expect(server.paths == ["/r"])
        #expect(setup.log.lines == ["Upload 1 item to " + LogText.quoted("/r"), "Uploaded 0; stopped"])
    }

    @Test("Stops a download at once, removing its partial file")
    func stopsADownload() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let (server, _, session) = try Self.memoryServer()
        server.put(.file(.init(data: Fixtures.randomBytes(1_024 * 1_024))), at: "/r/big")
        server.holdsFirstRead = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.download([Self.fileRow("big", size: 1_024 * 1_024)], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { server.heldCount == 1 })
        setup.queue.stop(id)

        #expect(await Self.eventually(seconds: 5) { Self.ended(setup.queue, id) })
        #expect(Fixtures.names(in: local).isEmpty)
    }

    @Test("Stopping a paused item removes the temporary file it left")
    func stopsAPausedItem() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["big": 8 << 20], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 })
        setup.queue.pause(id)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(setup.queue, id) == .paused })
        #expect(server.paths.contains { $0.hasSuffix(".part") })

        setup.queue.stop(id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(await Self.eventually { server.paths == ["/r"] })
    }

    @Test("Is interrupted when the connection is lost, and resumes on the same server, reading back what it had sent")
    func resumesAfterALostConnection() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let files = try Self.write(["big": 1_024 * 1_024], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 && server.paths.contains { $0.hasSuffix(".part") } })

        transport.close()

        #expect(await Self.eventually { Self.state(setup.queue, id) == .interrupted })
        setup.queue.connectionLost()
        setup.queue.resumeInterrupted()
        setup.queue.resume(id)
        #expect(Self.state(setup.queue, id) == .interrupted)
        let again = try SFTPSession(transport: server.transport())
        setup.queue.connected(again, server: .named("memory"))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(Self.state(setup.queue, id) == .interrupted)
        let asked = server.requests.count

        setup.queue.resumeInterrupted()

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(1)))
        #expect(Self.data(at: "/r/big", of: server) == Array(files["big"]!))
        #expect(server.requests.dropFirst(asked).contains { if case .read = $0 { true } else { false } })
        #expect(setup.log.lines.contains("Uploaded 0; connection lost"))
    }

    @Test("Leaves what waited interrupted when the connection is lost, and does not resume it on another server")
    func keepsInterruptedOnAnotherServer() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["a": 100_000, "b": 100], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let first = try #require(setup.queue.upload(try Self.rows(["a"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        let second = try #require(setup.queue.upload(try Self.rows(["b"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 })
        #expect(Self.state(setup.queue, second) == .waiting)

        transport.close()
        #expect(await Self.eventually { Self.state(setup.queue, first) == .interrupted })
        #expect(Self.state(setup.queue, second) == .waiting)
        setup.queue.connectionLost()
        #expect(Self.state(setup.queue, second) == .interrupted)
        let other = try Self.memoryServer()
        setup.queue.connected(other.session, server: .named("another"))
        setup.queue.resumeInterrupted()
        setup.queue.resume(first)
        try? await Task.sleep(for: .milliseconds(100))

        #expect(Self.state(setup.queue, first) == .interrupted)
        #expect(Self.state(setup.queue, second) == .interrupted)
        #expect(setup.queue.upload(try Self.rows(["b"], in: local), from: Self.path(local), to: Self.serverPath("/r")) != nil)
        setup.queue.remove(first)
        setup.queue.remove(second)
        #expect(setup.queue.items.count == 1)
    }

    @Test("Keeps a new connection to the same server when the run of the old one ends after it was made")
    func keepsANewerConnection() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let files = try Self.write(["big": 8 << 20], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 })

        setup.queue.connectionLost()
        setup.queue.connected(try SFTPSession(transport: server.transport()), server: .named("memory"))
        transport.close()
        #expect(await Self.eventually { Self.state(setup.queue, id) == .interrupted })
        setup.queue.resumeInterrupted()

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(1)))
        #expect(Self.data(at: "/r/big", of: server) == Array(files["big"]!))
    }

    @Test("Stops at once an item whose server does not answer anything, whether the copy waits for its limits or for the walk")
    func stopsWithASilentServer() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["a": 100], in: local)
        // With its limits announced the copy asks for them first; without, it waits for files the walk never gives.
        for announcesLimits in [true, false] {
            var greeting = ByteWriter()
            greeting.writeUInt8(2)
            greeting.writeUInt32(3)
            if announcesLimits {
                greeting.writeString(Array("limits@openssh.com".utf8))
                greeting.writeString(Array("1".utf8))
            }
            let version = greeting.bytes
            let transport = ScriptedTransport { packet in packet.first == 1 ? [version] : [] }
            let session = try SFTPSession(transport: transport)
            let setup = setup()
            setup.queue.connected(session, server: .named("silent"))
            let id = try #require(setup.queue.upload(try Self.rows(["a"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
            try? await Task.sleep(for: .milliseconds(200))

            setup.queue.stop(id)

            // What fails here is never ending; a busy machine may take several seconds.
            #expect(await Self.eventually(seconds: 30) { Self.ended(setup.queue, id) })
            let closed = Latch<Bool>()
            Task {
                await setup.queue.close()
                closed.set(true)
            }
            #expect(await Self.eventually(seconds: 30) { closed.wait(until: .distantPast) != nil })
            transport.close()
        }
    }

    // MARK: Order

    @Test("Runs one item at a time in order; one can be moved up and one taken out while they wait")
    func runsInOrder() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["a": 1_000, "b": 1_000, "c": 1_000], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let ids = try ["a", "b", "c"].map { name in
            try #require(setup.queue.upload(try Self.rows([name], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        }
        #expect(await Self.eventually { server.heldCount == 1 })
        #expect(Self.state(setup.queue, ids[1]) == .waiting)
        #expect(Self.state(setup.queue, ids[2]) == .waiting)

        setup.queue.move(ids[2], by: -1)
        #expect(setup.queue.items.map(\.id) == [ids[0], ids[2], ids[1]])
        setup.queue.move(ids[1], by: -10)
        #expect(setup.queue.items.map(\.id) == [ids[1], ids[0], ids[2]])
        setup.queue.move(ids[1], by: 10)
        #expect(setup.queue.items.map(\.id) == [ids[0], ids[2], ids[1]])
        setup.queue.move(ids[0], by: 1)
        setup.queue.remove(ids[0])
        #expect(setup.queue.items.map(\.id) == [ids[0], ids[2], ids[1]])
        setup.queue.remove(ids[1])
        #expect(setup.queue.items.map(\.id) == [ids[0], ids[2]])
        setup.queue.pause(ids[2])
        #expect(Self.state(setup.queue, ids[2]) == .paused)
        transport.release(server.takeHeld())

        #expect(await Self.eventually { Self.ended(setup.queue, ids[0]) })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(Self.state(setup.queue, ids[2]) == .paused)
        setup.queue.resume(ids[2])
        #expect(await Self.eventually { Self.ended(setup.queue, ids[0]) && Self.ended(setup.queue, ids[2]) })
        #expect(Self.data(at: "/r/a", of: server) != nil)
        #expect(Self.data(at: "/r/b", of: server) == nil)
        #expect(Self.data(at: "/r/c", of: server) != nil)
        let opened = server.requests.compactMap { request -> String? in
            if case .open(_, let path, _, _) = request {
                return String(decoding: path, as: UTF8.self)
            }
            return nil
        }
        let lastOfA = try #require(opened.lastIndex { $0.hasPrefix("/r/.a.") })
        let firstOfC = try #require(opened.firstIndex { $0.hasPrefix("/r/.c.") })
        #expect(lastOfA < firstOfC)
        setup.queue.clearFinished()
        #expect(setup.queue.items.isEmpty)
    }

    // MARK: Failures

    @Test("Fails each file in a folder of the server it may not write to, and leaves no temporary file")
    func failsWithoutPermission() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer {
            chmod(remote.path, 0o755)
            [local, remote].forEach { try? FileManager.default.removeItem(at: $0) }
        }
        try Self.write(["a": 100, "b": 200], in: local)
        #expect(chmod(remote.path, 0o555) == 0)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["a", "b"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        guard case .finished(let report) = Self.state(setup.queue, id) else {
            Issue.record("The copy did not finish")
            return
        }
        #expect(Self.failures(report) == ["a": .failed(.browse(.accessDenied)), "b": .failed(.browse(.accessDenied))])
        #expect(report.done == 0)
        #expect(Fixtures.names(in: remote).isEmpty)
        #expect(Self.item(setup.queue, id)?.progress.knownBytes == 0)
        #expect(Self.item(setup.queue, id)?.progress.confirmedBytes == 0)
        #expect(Self.item(setup.queue, id)?.progress.filesDone == 2)
        #expect(Self.item(setup.queue, id)?.progress.passedBytes == 300)
        #expect(Self.item(setup.queue, id)?.progress.fraction == 1)
    }

    @Test("Makes an empty folder at the destination, both ways, and counts nothing done")
    func copiesEmptyFolders() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try FileManager.default.createDirectory(at: local.appendingPathComponent("up"), withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("down"), withIntermediateDirectories: false)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let up = try #require(setup.queue.upload(try Self.rows(["up"], in: local), from: Self.path(local), to: Self.path(remote)))
        let down = try #require(setup.queue.download(try Self.rows(["down"], in: remote), from: Self.path(remote), to: Self.path(local)))

        #expect(await Self.eventually { Self.ended(setup.queue, up) && Self.ended(setup.queue, down) })
        #expect(Self.state(setup.queue, up) == .finished(Self.done(0)))
        #expect(Self.state(setup.queue, down) == .finished(Self.done(0)))
        var isFolder: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: remote.appendingPathComponent("up").path, isDirectory: &isFolder) && isFolder.boolValue)
        #expect(FileManager.default.fileExists(atPath: local.appendingPathComponent("down").path, isDirectory: &isFolder) && isFolder.boolValue)
    }

    @Test("Keeps twenty failures and counts them all, writing one line for each kept and one for the rest")
    func keepsTwentyFailures() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Self.write(Dictionary(uniqueKeysWithValues: (0..<25).map { ("sus/x\u{202E}\($0)", 10) }), in: local)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sus"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let report = try #require(Self.report(setup.queue, id))
        #expect(report.failures.count == TransferQueue.failuresKept)
        #expect(report.failureCount == 25)
        #expect(setup.log.lines.filter { $0.hasPrefix("Could not upload ") }.count == 20)
        #expect(setup.log.lines.contains("…and 5 more failures"))
    }

    // MARK: Progress

    @Test("Counts only the bytes the server confirmed, not those sent")
    func countsConfirmedBytes() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        // One WRITE: the standard limits of the memory server take 32 KiB at a time.
        try Self.write(["one": 32_768], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.upload(try Self.rows(["one"], in: local), from: Self.path(local), to: Self.serverPath("/r")))

        #expect(await Self.eventually { server.heldCount == 1 && Self.item(setup.queue, id)?.progress.knownBytes == 32_768 })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(Self.state(setup.queue, id) == .copying)
        #expect(Self.item(setup.queue, id)?.progress.confirmedBytes == 0)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.item(setup.queue, id)?.progress.confirmedBytes == 32_768)
    }

    @Test("Tells how long a server with an item running has been silent, and stops telling once it answers")
    func tellsSilence() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["one": 65_536], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup(silenceNotice: 0.3)
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.upload(try Self.rows(["one"], in: local), from: Self.path(local), to: Self.serverPath("/r")))

        #expect(setup.queue.silentFor == nil)
        #expect(await Self.eventually { setup.queue.silentFor != nil })
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(setup.queue.silentFor == nil)
    }

    // MARK: Log and panes

    @Test("Writes a line when an item starts, one for each failure, and one when it ends")
    func writesLines() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Self.write(["new.txt": 10, "old.txt": 10, "bad\u{202E}gpj.exe": 10], in: local)
        try Self.write(["old.txt": 3], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(
            try Self.rows(["new.txt", "old.txt", "bad\u{202E}gpj.exe"], in: local), from: Self.path(local), to: Self.path(remote)
        ))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        setup.queue.decide(.skip, forAll: false, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(setup.log.lines == [
            "Upload 3 items to " + LogText.quoted(Self.path(remote).displayText),
            "Could not upload " + LogText.quoted("bad⟨202E⟩gpj.exe") + ": suspicious name",
            "Uploaded 1; 1 skipped; 1 failed",
        ])
    }

    @Test("Lists again the folder a pane shows when an item copied into it, and not another pane showing the same path")
    func refreshesTheDestinationPane() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        let shown = try Fixtures.folder("queue-shown")
        defer { [local, remote, shown].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Self.write(["up.txt": 10], in: local)
        try Self.write(["down.txt": 10], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))
        var sources: [ScriptedSource] = []
        for pane in [setup.local, setup.remote] {
            let scripted = ScriptedSource(home: Self.path(shown))
            scripted.set(Self.path(shown), [])
            sources.append(scripted)
            let source = Confined<any DirectorySource>(on: pane.worker)
            _ = try await pane.worker.run { source.value = scripted }
            await pane.attach(source, at: Self.path(shown))
        }
        let (localShown, remoteShown) = (sources[0], sources[1])
        let lists = { (source: ScriptedSource) in source.count(of: .list(Self.path(shown))) }
        #expect(lists(localShown) == 1 && lists(remoteShown) == 1)

        let up = try #require(setup.queue.upload(try Self.rows(["up.txt"], in: local), from: Self.path(local), to: Self.path(shown)))
        #expect(await Self.eventually { Self.ended(setup.queue, up) })
        #expect(await Self.eventually { lists(remoteShown) == 2 })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(lists(remoteShown) == 2)
        #expect(lists(localShown) == 1)

        let down = try #require(setup.queue.download(try Self.rows(["down.txt"], in: remote), from: Self.path(remote), to: Self.path(shown)))
        #expect(await Self.eventually { Self.ended(setup.queue, down) })
        #expect(await Self.eventually { lists(localShown) == 2 })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(lists(localShown) == 2)
        #expect(lists(remoteShown) == 2)

        let elsewhere = try #require(setup.queue.upload(try Self.rows(["up.txt"], in: local), from: Self.path(local), to: Self.path(remote)))
        #expect(await Self.eventually { Self.ended(setup.queue, elsewhere) })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(lists(remoteShown) == 2)
    }

    // MARK: What the review of each check asked for

    @Test("Starts over when told to replace rather than to continue from a partial file of ours")
    func replacesFromNothing() async throws {
        let remote = try Fixtures.folder("queue-remote")
        let local = try Fixtures.folder("queue-local")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let size = 20 * 1_024 * 1_024
        let files = try Self.write(["big": size], in: remote)
        try Self.write(["big": 5], in: local)
        let bench = try SFTPServerBench()
        let earlier = try CopyRequest.download(
            "big", from: remote, to: local, replacing: .local(try #require(Fixtures.identity(local.appendingPathComponent("big"))))
        )
        let session = bench.session
        let paused = await Task.detached {
            let control = CopyControl()
            return copyOne(earlier, session: session, control: control) { event in
                if case .progress(_, let confirmed) = event, confirmed >= 10 << 20 {
                    control.pause()
                }
            }
        }.value
        #expect(paused == .failure(.stopped))
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))
        let before = bench.recorder.sent.count

        let id = try #require(setup.queue.download(try Self.rows(["big"], in: remote), from: Self.path(remote), to: Self.path(local)))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        #expect(Self.conflict(setup.queue, id)?.canContinue == true)
        setup.queue.decide(.replace, forAll: false, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(1)))
        #expect(try Self.contents(of: local) == files)
        #expect(bench.readBytes(after: before) >= size)
    }

    @Test("Asks about each file in turn when not told to do the same with the rest")
    func asksEachTime() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(["a": 100, "b": 200], in: local)
        let old = try Self.write(["a": 10, "b": 20], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["a", "b"], in: local), from: Self.path(local), to: Self.path(remote)))
        #expect(await Self.eventually { Self.conflict(setup.queue, id)?.name == "a" })
        setup.queue.decide(.skip, forAll: false, item: id)
        #expect(await Self.eventually { Self.conflict(setup.queue, id)?.name == "b" })
        setup.queue.decide(.replace, forAll: false, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(1, skipped: 1)))
        #expect(try Self.contents(of: remote) == ["a": old["a"]!, "b": files["b"]!])
    }

    @Test("Goes on copying what was decided while it asks about another file")
    func copiesWhileItAsks() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try Self.write(["new.txt": 300_000, "old.txt": 100], in: local)
        try Self.write(["old.txt": 10], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["new.txt", "old.txt"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually(seconds: 10) { Self.conflict(setup.queue, id) != nil && Self.item(setup.queue, id)?.progress.filesDone == 1 })
        #expect(try Data(contentsOf: remote.appendingPathComponent("new.txt")) == files["new.txt"])
        setup.queue.decide(.replace, forAll: false, item: id)
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(2)))
    }

    @Test("Pauses while it asks, closing what it had open, and asks again when it resumes")
    func pausesWhileItAsks() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["d/x": 5], in: local)
        let (server, _, session) = try Self.memoryServer()
        let data = Fixtures.randomBytes(1_000)
        server.put(.folder, at: "/r/d")
        server.put(.file(.init(data: data)), at: "/r/d/x")
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        #expect(server.openHandles == 1)

        setup.queue.pause(id)

        #expect(await Self.eventually { Self.state(setup.queue, id) == .paused })
        #expect(await Self.eventually { server.openHandles == 0 })
        setup.queue.resume(id)
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        setup.queue.decide(.replace, forAll: false, item: id)
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(try Data(contentsOf: local.appendingPathComponent("d/x")) == Data(data))
    }

    @Test("Walks at most a few dozen files ahead of the copy, and stops a walk that waits for room")
    func walksALittleAhead() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        for index in 0..<1_000 {
            server.put(.file(.init(data: [1, 2, 3])), at: "/r/d/f-\(index)")
        }
        // No READ is answered, so no copy ends and the files decided pile up before the copy.
        let session = try SFTPSession(transport: Self.transport(of: server) { $0.first == 5 })
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))
        // The walk goes past the 64 files the copy takes at once; with the machine busy it may stand still for a while first.
        #expect(await Self.eventually { (Self.item(setup.queue, id)?.progress.filesKnown ?? 0) > 64 })
        var known = -1
        while Self.item(setup.queue, id)?.progress.filesKnown != known {
            known = Self.item(setup.queue, id)?.progress.filesKnown ?? 0
            try? await Task.sleep(for: .milliseconds(500))
        }

        #expect(known > 64)
        #expect(known <= SFTPLimits.standard.openFiles + TransferRun.bufferLimit + 1)

        setup.queue.stop(id)
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.item(setup.queue, id)?.progress.walkFinished == false)
        #expect(await Self.eventually { server.openHandles == 0 })
        let reads = server.requests.filter { if case .readDirectory = $0 { true } else { false } }.count
        try? await Task.sleep(for: .milliseconds(300))
        #expect(server.requests.filter { if case .readDirectory = $0 { true } else { false } }.count == reads)
        // The count reads the whole folder ahead; the walk that decides, the one that read least, only what the copy took.
        var readsByHandle: [[UInt8]: Int] = [:]
        for request in server.requests {
            if case .readDirectory(_, let handle) = request {
                readsByHandle[handle, default: 0] += 1
            }
        }
        #expect(readsByHandle.count == 2)
        #expect((readsByHandle.values.min() ?? 0) < 10)
    }

    @Test("Stops an item that is pausing, removing its temporary file")
    func stopsWhilePausing() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["big": 8 << 20], in: local)
        let (server, _, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 })
        setup.queue.pause(id)
        #expect(Self.state(setup.queue, id) == .pausing)

        setup.queue.stop(id)

        #expect(await Self.eventually(seconds: 5) { Self.ended(setup.queue, id) })
        guard case .stopped(let report) = Self.state(setup.queue, id) else {
            Issue.record("The copy did not stop")
            return
        }
        #expect(report.stopped)
        #expect(server.paths == ["/r"])
    }

    @Test("Keeps the decision taken for every file when it resumes, and asks nothing more")
    func keepsTheDecisionWhenItResumes() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let files = try Self.write(["a": 8 << 20, "b": 8 << 20], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.put(.file(.init(data: [1, 2, 3, 4, 5], modified: 1_500_000_000)), at: "/r/a")
        server.put(.file(.init(data: [6, 7, 8, 9, 10], modified: 1_500_000_000)), at: "/r/b")
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["a", "b"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
        setup.queue.decide(.replace, forAll: true, item: id)
        #expect(await Self.eventually { server.heldCount == 1 && Self.item(setup.queue, id)?.progress.filesDone == 1 })
        setup.queue.pause(id)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(setup.queue, id) == .paused })

        setup.queue.resume(id)

        #expect(await Self.eventually(seconds: 10) { Self.ended(setup.queue, id) })
        #expect(Self.state(setup.queue, id) == .finished(Self.done(2)))
        for (name, data) in files {
            #expect(Self.data(at: "/r/" + name, of: server) == Array(data))
        }
    }

    @Test("Is interrupted when the connection is lost while it asks")
    func isInterruptedWhileItAsks() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["a": 100], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.put(.file(.init(data: [1])), at: "/r/a")
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["a"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })

        transport.close()
        setup.queue.connectionLost()

        #expect(await Self.eventually(seconds: 10) { Self.state(setup.queue, id) == .interrupted })
    }

    @Test("Is interrupted when the connection is lost while it walks")
    func isInterruptedWhileItWalks() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        server.put(.file(.init(data: [1])), at: "/r/d/x")
        let transport = Self.transport(of: server) { $0.first == 11 }
        let session = try SFTPSession(transport: transport)
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { transport.sent.contains { $0.first == 11 } })

        transport.close()

        #expect(await Self.eventually(seconds: 10) { Self.state(setup.queue, id) == .interrupted })
    }

    @Test("Is interrupted when the connection is lost before the copy could start")
    func isInterruptedBeforeCopying() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["a": 100], in: local)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.file(.init(data: [1])), at: "/r/a")
        server.extensions.append(("limits@openssh.com", "1"))
        // The limits are never answered, and the walk waits for the person: only the copy can tell the connection is lost.
        let transport = Self.transport(of: server) { $0.first == 200 }
        let session = try SFTPSession(transport: transport)
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["a"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })

        transport.close()

        #expect(await Self.eventually(seconds: 10) { Self.state(setup.queue, id) == .interrupted })
    }

    @Test("Stops telling the server is silent once it answers again, while the copy goes on")
    func tellsSilenceEnds() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["big": 8 << 20], in: local)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        let gate = Gate()
        let firstWrite = OSAllocatedUnfairLock(initialState: true)
        // The server goes silent from the first WRITE on.
        let transport = ScriptedTransport { packet in
            if packet.first == 6, firstWrite.withLock({ first in defer { first = false }; return first }) {
                gate.close()
            }
            return gate.pass(server.answer(packet))
        }
        let session = try SFTPSession(transport: transport)
        // A silence of three seconds, so that the time between two silences outlasts a delivery to the main thread on a busy Mac.
        let setup = setup(silenceNotice: 3)
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { setup.queue.silentFor != nil })

        transport.release(gate.open(letting: 20))

        #expect(await Self.eventually { setup.queue.silentFor == nil && Self.state(setup.queue, id) == .copying })
        #expect(await Self.eventually { setup.queue.silentFor != nil })
        setup.queue.stop(id)
        transport.release(gate.open(letting: nil))
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
    }

    @Test("Closes in a few seconds with a server that stopped answering, whatever is left to remove")
    func closesWithASilentServer() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["big": 8 << 20], in: local)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.holdsFirstWrite = true
        let gate = Gate()
        let transport = ScriptedTransport { packet in gate.pass(server.answer(packet)) }
        let session = try SFTPSession(transport: transport)
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 })
        setup.queue.pause(id)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(setup.queue, id) == .paused })
        gate.close()

        let closed = Latch<Bool>()
        Task {
            await setup.queue.close()
            closed.set(true)
        }

        // What fails here is never closing; a busy machine may take longer than the three seconds closing waits.
        #expect(await Self.eventually(seconds: 30) { closed.wait(until: .distantPast) != nil })
        transport.release(gate.open(letting: nil))
        transport.close()
    }

    @Test("Fails every name chosen when the folder of this Mac they were chosen in or go to cannot be opened")
    func failsWithoutTheLocalFolder() async throws {
        let gone = Self.serverPath("/nonexistent-\(UUID().uuidString)")
        let (_, _, session) = try Self.memoryServer()
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let up = try #require(setup.queue.upload([Self.fileRow("a", size: 1), Self.fileRow("b", size: 1)], from: gone, to: Self.serverPath("/r")))
        let down = try #require(setup.queue.download([Self.fileRow("c", size: 1)], from: Self.serverPath("/r"), to: gone))

        #expect(await Self.eventually { Self.ended(setup.queue, up) && Self.ended(setup.queue, down) })
        #expect(Self.report(setup.queue, up).map(Self.failures) == ["a": .failed(.browse(.notFound)), "b": .failed(.browse(.notFound))])
        #expect(Self.report(setup.queue, up)?.failureCount == 2)
        #expect(Self.report(setup.queue, down).map(Self.failures) == ["c": .failed(.browse(.notFound))])
    }

    @Test("Fails each file of a folder at the destination it may not look into, and goes on")
    func failsInAFolderItMayNotRead() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        let closed = remote.appendingPathComponent("sec")
        defer {
            chmod(closed.path, 0o755)
            [local, remote].forEach { try? FileManager.default.removeItem(at: $0) }
        }
        try Self.write(["sec/a": 10, "sec/b": 10], in: local)
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false)
        #expect(chmod(closed.path, 0o000) == 0)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let id = try #require(setup.queue.upload(try Self.rows(["sec"], in: local), from: Self.path(local), to: Self.path(remote)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        guard case .finished(let report) = Self.state(setup.queue, id) else {
            Issue.record("The copy did not finish")
            return
        }
        #expect(Self.failures(report) == ["sec/a": .failed(.browse(.accessDenied)), "sec/b": .failed(.browse(.accessDenied))])
    }

    @Test("Copies the file a link chosen directly leads to, both ways")
    func followsALinkChosenDirectly() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let up = try Self.write(["up-target": 1_000], in: local)
        let down = try Self.write(["down-target": 2_000], in: remote)
        try FileManager.default.createSymbolicLink(atPath: local.appendingPathComponent("up-link").path, withDestinationPath: "up-target")
        try FileManager.default.createSymbolicLink(atPath: remote.appendingPathComponent("down-link").path, withDestinationPath: "down-target")
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let upload = try #require(setup.queue.upload(try Self.rows(["up-link"], in: local), from: Self.path(local), to: Self.path(remote)))
        let download = try #require(setup.queue.download(try Self.rows(["down-link"], in: remote), from: Self.path(remote), to: Self.path(local)))

        #expect(await Self.eventually { Self.ended(setup.queue, upload) && Self.ended(setup.queue, download) })
        #expect(Self.state(setup.queue, upload) == .finished(Self.done(1)))
        #expect(Self.state(setup.queue, download) == .finished(Self.done(1)))
        #expect(try Data(contentsOf: remote.appendingPathComponent("up-link")) == up["up-target"])
        #expect(try Data(contentsOf: local.appendingPathComponent("down-link")) == down["down-target"])
        var info = stat()
        #expect(lstat(remote.appendingPathComponent("up-link").path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG)
        #expect(lstat(local.appendingPathComponent("down-link").path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG)
    }

    @Test("Copies the folder a link chosen directly leads to, both ways, without following the links inside it")
    func followsALinkToAFolderChosenDirectly() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        let outside = try Fixtures.folder("queue-outside")
        defer { [local, remote, outside].forEach { try? FileManager.default.removeItem(at: $0) } }
        // A folder inside with the name of the link: only the link chosen is followed, never a folder named as it.
        let up = try Self.write(["up-target/a": 1_000, "up-target/inner/b": 500, "up-target/up-link/deep": 300], in: local)
        let down = try Self.write(["down-target/c": 2_000], in: remote)
        try Self.write(["secret": 10], in: outside)
        try FileManager.default.createSymbolicLink(atPath: local.appendingPathComponent("up-link").path, withDestinationPath: "up-target")
        try FileManager.default.createSymbolicLink(atPath: remote.appendingPathComponent("down-link").path, withDestinationPath: "down-target")
        try FileManager.default.createSymbolicLink(atPath: local.appendingPathComponent("up-target/out").path, withDestinationPath: outside.path)
        try FileManager.default.createSymbolicLink(atPath: remote.appendingPathComponent("down-target/out").path, withDestinationPath: outside.path)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))

        let upload = try #require(setup.queue.upload(try Self.rows(["up-link"], in: local), from: Self.path(local), to: Self.path(remote)))
        let download = try #require(setup.queue.download(try Self.rows(["down-link"], in: remote), from: Self.path(remote), to: Self.path(local)))

        #expect(await Self.eventually { Self.ended(setup.queue, upload) && Self.ended(setup.queue, download) })
        #expect(Self.report(setup.queue, upload).map(Self.failures) == ["up-link/out": .link])
        #expect(Self.report(setup.queue, download).map(Self.failures) == ["down-link/out": .link])
        #expect(Self.report(setup.queue, upload)?.done == 3)
        #expect(Self.report(setup.queue, download)?.done == 1)
        #expect(try Self.contents(of: remote.appendingPathComponent("up-link")) == [
            "a": up["up-target/a"]!, "inner/b": up["up-target/inner/b"]!, "up-link/deep": up["up-target/up-link/deep"]!,
        ])
        #expect(try Self.contents(of: local.appendingPathComponent("down-link")) == ["c": down["down-target/c"]!])
        var info = stat()
        #expect(lstat(remote.appendingPathComponent("up-link").path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR)
        #expect(lstat(local.appendingPathComponent("down-link").path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR)
    }

    @Test("Never lets a name this Mac takes as one replace a file this copy made before, even when told to replace them all")
    func failsALaterNameClash() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["other.txt": 5], in: local)
        let (server, _, session) = try Self.memoryServer()
        let first = Fixtures.randomBytes(300_000)
        server.put(.file(.init(data: first)), at: "/r/Foto.jpg")
        server.put(.file(.init(data: Fixtures.randomBytes(1_000))), at: "/r/other.txt")
        server.put(.file(.init(data: Fixtures.randomBytes(200_000))), at: "/r/foto.jpg")
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let rows = [Self.fileRow("Foto.jpg", size: 300_000), Self.fileRow("other.txt", size: 1_000), Self.fileRow("foto.jpg", size: 200_000)]

        let id = try #require(setup.queue.download(rows, from: Self.serverPath("/r"), to: Self.path(local)))
        // The walk waits for the person at the second name, while the first is copied.
        #expect(await Self.eventually { Self.conflict(setup.queue, id)?.name == "other.txt" && Self.item(setup.queue, id)?.progress.filesDone == 1 })
        setup.queue.decide(.replace, forAll: true, item: id)

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        let report = try #require(Self.report(setup.queue, id))
        #expect(report.failures == [TransferQueue.Failure(name: "foto.jpg", reason: .nameClash)])
        #expect(report.done == 2)
        #expect(try Data(contentsOf: local.appendingPathComponent("Foto.jpg")) == Data(first))
    }

    @Test("Leaves an item that waits for another server interrupted when connected elsewhere")
    func interruptsWhatWaitsForAnotherServer() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["big": 8 << 20], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 })
        setup.queue.pause(id)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(setup.queue, id) == .paused })
        setup.queue.connectionLost()
        setup.queue.resume(id)
        #expect(Self.state(setup.queue, id) == .waiting)

        setup.queue.connected(try Self.memoryServer().session, server: .named("another"))

        #expect(Self.state(setup.queue, id) == .interrupted)
    }

    @Test("Tells how much of an item is done once its totals are known, counting what ended without being copied")
    func tellsTheFraction() {
        var progress = TransferQueue.Progress()
        progress.confirmedBytes = 300
        progress.knownBytes = 500
        progress.filesDone = 1
        progress.filesKnown = 3
        #expect(progress.fraction == nil)
        #expect(progress.totalBytes == nil && progress.totalFiles == nil && progress.remainingBytes == nil)

        progress.countedBytes = 2_000
        progress.countedFiles = 10
        progress.passedBytes = 200
        #expect(progress.totalBytes == 2_000 && progress.totalFiles == 10)
        #expect(progress.doneBytes == 500)
        #expect(progress.fraction == 0.25)
        #expect(progress.remainingBytes == 1_500)

        progress.walkFinished = true
        #expect(progress.totalBytes == 700 && progress.totalFiles == 3)
        #expect(progress.fraction == 500.0 / 700.0)
        #expect(progress.remainingBytes == 200)
        progress.confirmedBytes = 900
        #expect(progress.fraction == 1)
        #expect(progress.remainingBytes == 0)
        progress.passedBytes = .max
        #expect(progress.doneBytes == .max && progress.fraction == 1)

        var empty = TransferQueue.Progress()
        empty.countedBytes = 0
        empty.countedFiles = 4
        empty.filesDone = 1
        #expect(empty.fraction == 0.25)
        empty.countedFiles = 0
        #expect(empty.fraction == nil)
    }

    @Test("Tells the time left from the totals counted ahead, before the walk ends")
    func tellsTimeLeftFromTheCount() {
        var samples: [(time: UInt64, bytes: UInt64)] = []
        var progress = TransferQueue.Progress()
        progress.countedBytes = 10_000_000
        progress.passedBytes = 1_000_000
        progress.confirmedBytes = 1_000_000
        _ = TransferQueue.timed(progress, samples: &samples, now: 10_000_000_000)
        progress.confirmedBytes = 3_000_000

        let later = TransferQueue.timed(progress, samples: &samples, now: 12_000_000_000)

        #expect(later.bytesPerSecond == 1_000_000)
        #expect(later.secondsLeft == 6)
    }

    @Test("Counts everything chosen ahead of the walk that decides, while that walk waits for the copy, and ends with the bar full")
    func countsAhead() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        var files: [String: Int] = [:]
        for index in 0..<300 {
            files["d/f-\(index)"] = 1_000
        }
        files["d/e/inside"] = 500
        try Self.write(files, in: local)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        // No WRITE is answered, so no upload ends and the walk that decides waits for room.
        let session = try SFTPSession(transport: Self.transport(of: server) { $0.first == 6 })
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.upload(try Self.rows(["d"], in: local), from: Self.path(local), to: Self.serverPath("/r")))

        #expect(await Self.eventually { Self.item(setup.queue, id)?.progress.countedFiles == 301 })
        let progress = try #require(Self.item(setup.queue, id)?.progress)
        #expect(progress.countedBytes == 300_500)
        #expect(!progress.walkFinished)
        #expect(progress.filesKnown < 301)
        #expect(progress.fraction == 0)
        setup.queue.stop(id)
        #expect(await Self.eventually { Self.ended(setup.queue, id) })

        let (other, _, again) = try Self.memoryServer()
        other.put(.folder, at: "/r/d")
        other.put(.file(.init(data: [9])), at: "/r/d/f-0")
        let next = self.setup()
        next.queue.connected(again, server: .named("memory"))
        let copy = try #require(next.queue.upload(try Self.rows(["d"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { Self.conflict(next.queue, copy) != nil })
        next.queue.decide(.skip, forAll: true, item: copy)
        #expect(await Self.eventually { Self.ended(next.queue, copy) })
        #expect(Self.item(next.queue, copy)?.progress.fraction == 1)
        #expect(Self.item(next.queue, copy)?.progress.passedBytes == 1_000)
    }

    @Test("Measures the speed over the last seconds, and the time left once the totals are final")
    func measuresSpeed() {
        var samples: [(time: UInt64, bytes: UInt64)] = []
        var progress = TransferQueue.Progress()
        progress.knownBytes = 10_000_000

        progress.confirmedBytes = 1_000_000
        let first = TransferQueue.timed(progress, samples: &samples, now: 10_000_000_000)
        progress.confirmedBytes = 1_200_000
        let soon = TransferQueue.timed(progress, samples: &samples, now: 10_400_000_000)
        progress.confirmedBytes = 3_000_000
        let later = TransferQueue.timed(progress, samples: &samples, now: 12_000_000_000)
        progress.walkFinished = true
        let final = TransferQueue.timed(progress, samples: &samples, now: 12_000_000_000)

        #expect(first.bytesPerSecond == nil && soon.bytesPerSecond == nil)
        #expect(later.bytesPerSecond == 1_000_000)
        #expect(later.secondsLeft == nil)
        #expect(final.secondsLeft == 7)

        progress.confirmedBytes = 4_000_000
        let old = TransferQueue.timed(progress, samples: &samples, now: 16_000_000_000)
        #expect(old.bytesPerSecond == 250_000)
        let dropped = TransferQueue.timed(progress, samples: &samples, now: 17_500_000_000)
        #expect(dropped.bytesPerSecond == 0)
        progress.confirmedBytes = 100
        #expect(TransferQueue.timed(progress, samples: &samples, now: 18_000_000_000).bytesPerSecond == nil)
    }

    @Test("Tells each reason of the walk and of a copy as the failure it is")
    func tellsReasons() {
        let skips: [(SkipReason, TransferQueue.FailureReason?)] = [
            (.excluded, nil), (.link, .link), (.special, .special), (.suspiciousName, .suspiciousName),
            (.notAllowedOnMac, .notAllowedOnMac), (.tooDeep, .tooDeep), (.failed(.alreadyExists), .failed(.alreadyExists)),
        ]
        for (skip, failure) in skips {
            #expect(TransferRun.reason(skip) == failure)
        }
        let errors: [(CopyError, TransferQueue.FailureReason)] = [
            (.notRegularFile, .notRegularFile), (.sourceShrank, .sourceShrank), (.sourceChanged, .sourceChanged),
            (.noSpace, .noSpace), (.sizeMismatch, .sizeMismatch), (.destinationExists, .destinationExists),
            (.destinationIsFolder, .destinationIsFolder), (.destinationIsLink, .destinationIsLink),
            (.destinationChanged, .destinationChanged), (.local(EACCES), .failed(.browse(.accessDenied))),
            (.local(EPERM), .failed(.notAllowedByMacOS)), (.remote(.status(code: .noSuchFile, message: [])), .failed(.browse(.notFound))),
            (.serverStalls, .failed(.browse(.serverStalls))),
        ]
        for (error, failure) in errors {
            #expect(TransferRun.reason(error) == failure)
        }
    }

    @Test("Writes a short technical text for each failure")
    func writesFailureTexts() {
        let texts: [(TransferQueue.FailureReason, String)] = [
            (.link, "a link inside a folder, not followed"), (.special, "not a regular file or a folder"),
            (.suspiciousName, "suspicious name"), (.notAllowedOnMac, "a name this Mac does not take"), (.tooDeep, "too deep"),
            (.nameClash, "on this Mac it would have the name of another item of this copy"),
            (.destinationIsLink, "a link at the destination, never followed or replaced"),
            (.destinationIsFolder, "a folder at the destination"), (.destinationIsFile, "a file at the destination"),
            (.destinationExists, "something appeared at the destination"), (.destinationChanged, "the file at the destination changed"),
            (.notRegularFile, "not a regular file"), (.sourceShrank, "it shrank while it was copied"),
            (.sourceChanged, "it changed while it was copied"), (.noSpace, "no room on the disk"),
            (.sizeMismatch, "the copy does not measure what the original did"), (.failed(.browse(.accessDenied)), "permission denied"),
        ]
        for (reason, text) in texts {
            #expect(TransferQueue.logText(reason) == text)
        }
    }

    @Test("Stopping an interrupted download removes the partial file it left on this Mac")
    func stopsAnInterruptedDownload() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let (server, transport, session) = try Self.memoryServer()
        server.put(.file(.init(data: Fixtures.randomBytes(8 << 20))), at: "/r/big")
        server.holdsFirstRead = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.download([Self.fileRow("big", size: 8 << 20)], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { server.heldCount == 1 })
        transport.close()
        #expect(await Self.eventually { Self.state(setup.queue, id) == .interrupted })
        setup.queue.connectionLost()
        #expect(Fixtures.names(in: local) == ["big.part"])

        setup.queue.stop(id)

        #expect(await Self.eventually { Fixtures.names(in: local).isEmpty })
    }

    @Test("Is interrupted when the connection is lost while it pauses")
    func isInterruptedWhilePausing() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["big": 8 << 20], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 })
        setup.queue.pause(id)

        transport.close()

        #expect(await Self.eventually { Self.state(setup.queue, id) == .interrupted })
    }

    @Test("Never removes partial files on a server other than the one an item copied to")
    func removesNothingOnAnotherServer() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["big": 8 << 20], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let id = try #require(setup.queue.upload(try Self.rows(["big"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(await Self.eventually { server.heldCount == 1 && server.paths.contains { $0.hasSuffix(".part") } })
        let temporary = try #require(server.paths.first { $0.hasSuffix(".part") })
        transport.close()
        #expect(await Self.eventually { Self.state(setup.queue, id) == .interrupted })
        setup.queue.connectionLost()
        let other = try Self.memoryServer()
        other.server.put(.file(.init(data: [1, 2, 3])), at: temporary)
        setup.queue.connected(other.session, server: .named("another"))

        setup.queue.stop(id)
        try? await Task.sleep(for: .milliseconds(300))

        #expect(other.server.paths.contains(temporary))
    }

    @Test("Lists again the folder a pane shows when a stopped item had copied into it, or a finished one made only a folder there")
    func refreshesAfterStoppingOrMakingAFolder() async throws {
        let local = try Fixtures.folder("queue-local")
        let remote = try Fixtures.folder("queue-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Self.write(["new.txt": 1_000, "old.txt": 100], in: local)
        try FileManager.default.createDirectory(at: local.appendingPathComponent("empty"), withIntermediateDirectories: false)
        try Self.write(["old.txt": 10], in: remote)
        let bench = try SFTPServerBench()
        let setup = setup()
        setup.queue.connected(bench.session, server: .named("server"))
        let shown = ScriptedSource(home: Self.path(remote))
        shown.set(Self.path(remote), [])
        let source = Confined<any DirectorySource>(on: setup.remote.worker)
        _ = try await setup.remote.worker.run { source.value = shown }
        await setup.remote.attach(source, at: Self.path(remote))
        let lists = { shown.count(of: .list(Self.path(remote))) }

        let stopped = try #require(setup.queue.upload(try Self.rows(["new.txt", "old.txt"], in: local), from: Self.path(local), to: Self.path(remote)))
        #expect(await Self.eventually { Self.conflict(setup.queue, stopped) != nil && Self.item(setup.queue, stopped)?.progress.filesDone == 1 })
        setup.queue.decide(.cancel, forAll: false, item: stopped)
        #expect(await Self.eventually { Self.ended(setup.queue, stopped) })
        #expect(await Self.eventually { lists() == 2 })

        let made = try #require(setup.queue.upload(try Self.rows(["empty"], in: local), from: Self.path(local), to: Self.path(remote)))
        #expect(await Self.eventually { Self.ended(setup.queue, made) })
        #expect(Self.state(setup.queue, made) == .finished(Self.done(0)))
        #expect(await Self.eventually { lists() == 3 })
    }

    @Test("Tells in the log what was replaced in two steps, written over in place, or grew while it was copied")
    func writesWhatHappenedToFiles() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["a": 1_000], in: local)
        let twoSteps = MemorySFTPServer()
        twoSteps.extensions = [("fsync@openssh.com", "1")]
        twoSteps.put(.folder, at: "/r")
        twoSteps.put(.file(.init(data: [1])), at: "/r/a")
        let inPlace = MemorySFTPServer()
        inPlace.refusesTemporaryFiles = true
        inPlace.put(.folder, at: "/r")
        inPlace.put(.file(.init(data: [1])), at: "/r/a")
        let growing = MemorySFTPServer()
        growing.endless = true
        growing.put(.folder, at: "/r")
        growing.put(.file(.init(data: Fixtures.randomBytes(1_000))), at: "/r/g")
        let setup = setup()

        for (server, line) in [
            (twoSteps, "1 replaced in two steps: the server has no posix-rename"),
            (inPlace, "1 written over in place: the temporary file could not be used"),
        ] {
            setup.queue.connected(try SFTPSession(transport: server.transport()), server: .named("memory"))
            let id = try #require(setup.queue.upload(try Self.rows(["a"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
            #expect(await Self.eventually { Self.conflict(setup.queue, id) != nil })
            setup.queue.decide(.replace, forAll: false, item: id)
            #expect(await Self.eventually { Self.ended(setup.queue, id) })
            #expect(Self.state(setup.queue, id) == .finished(Self.done(1)))
            #expect(setup.log.lines.suffix(2) == [line, "Uploaded 1"])
        }
        setup.queue.connected(try SFTPSession(transport: growing.transport()), server: .named("memory"))
        let id = try #require(setup.queue.download([Self.fileRow("g", size: 1_000)], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(setup.log.lines.suffix(2) == ["1 grew while copied, and were copied with the size they had at the start", "Downloaded 1"])
    }

    @Test("Never overflows its counts with the sizes a hostile server makes up")
    func boundsMadeUpSizes() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let (server, _, session) = try Self.memoryServer()
        server.put(.folder, at: "/r/d")
        for name in ["a", "b", "c"] {
            server.put(.file(.init(data: [1, 2, 3])), at: "/r/d/" + name)
        }
        server.claimedSize = 1 << 63
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))

        #expect(await Self.eventually { Self.ended(setup.queue, id) })
        #expect(Self.report(setup.queue, id)?.failureCount == 3)
        #expect(Self.report(setup.queue, id)?.done == 0)
    }

    @Test("Adds nothing without a connection")
    func needsAConnection() throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["a": 10], in: local)
        let setup = setup()

        #expect(setup.queue.upload(try Self.rows(["a"], in: local), from: Self.path(local), to: Self.serverPath("/r")) == nil)
        #expect(setup.queue.download([Self.fileRow("a", size: 10)], from: Self.serverPath("/r"), to: Self.path(local)) == nil)
        #expect(setup.queue.items.isEmpty)
        #expect(!setup.queue.isBusy)
        setup.queue.connected(try Self.memoryServer().session, server: .named("memory"))
        #expect(setup.queue.upload([], from: Self.path(local), to: Self.serverPath("/r")) == nil)
        #expect(setup.queue.items.isEmpty)
    }

    @Test("Tells which item runs, while it walks, copies, asks or pauses, and none once it ended")
    func tellsTheCurrentItem() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["a": 8 << 20, "b": 100], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.put(.file(.init(data: Array("old".utf8))), at: "/r/b")
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        #expect(setup.queue.current == nil)

        let first = try #require(setup.queue.upload(try Self.rows(["a"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        let second = try #require(setup.queue.upload(try Self.rows(["b"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(setup.queue.current?.id == first)
        #expect(await Self.eventually { server.heldCount == 1 })
        setup.queue.pause(first)
        #expect(Self.state(setup.queue, first) == .pausing)
        #expect(setup.queue.current?.id == first)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(setup.queue, first) == .paused })
        #expect(await Self.eventually { Self.conflict(setup.queue, second) != nil })
        #expect(setup.queue.current?.id == second)
        setup.queue.decide(.skip, forAll: true, item: second)
        #expect(await Self.eventually { Self.ended(setup.queue, second) })

        #expect(setup.queue.current == nil)
    }

    @Test("Can resume a paused item at any time, and an interrupted one only once connected to its server again")
    func tellsWhatCanResume() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Self.write(["a": 8 << 20, "b": 100], in: local)
        let (server, transport, session) = try Self.memoryServer()
        server.holdsFirstWrite = true
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))
        let first = try #require(setup.queue.upload(try Self.rows(["a"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        let second = try #require(setup.queue.upload(try Self.rows(["b"], in: local), from: Self.path(local), to: Self.serverPath("/r")))
        #expect(!setup.queue.canResume(first))
        #expect(!setup.queue.canResume(second))
        setup.queue.pause(second)
        #expect(setup.queue.canResume(second))
        #expect(await Self.eventually { server.heldCount == 1 })

        transport.close()
        #expect(await Self.eventually { Self.state(setup.queue, first) == .interrupted })
        setup.queue.connectionLost()
        #expect(!setup.queue.canResume(first))
        #expect(setup.queue.canResume(second))
        #expect(!setup.queue.canResumeInterrupted)
        setup.queue.connected(try Self.memoryServer().session, server: .named("another"))
        #expect(!setup.queue.canResume(first))
        #expect(!setup.queue.canResumeInterrupted)
        setup.queue.connectionLost()
        let told = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = setup.queue.canResumeInterrupted
        } onChange: {
            told.withLock { $0 = true }
        }

        setup.queue.connected(try SFTPSession(transport: server.transport()), server: .named("memory"))

        #expect(told.withLock { $0 })
        #expect(setup.queue.canResume(first))
        #expect(setup.queue.canResumeInterrupted)
        #expect(!setup.queue.canResume(12_345))
        setup.queue.resumeInterrupted()
        #expect(!setup.queue.canResumeInterrupted)
        #expect(await Self.eventually { Self.ended(setup.queue, first) })
        setup.queue.stop(second)
    }

    // MARK: The editing lane

    // Waits until the server has had no new request for half a second.
    private static func quiet(_ server: MemorySFTPServer) async -> Bool {
        var count = -1
        var quietSince = Date()
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            let now = server.requests.count
            if now != count {
                count = now
                quietSince = Date()
            } else if Date().timeIntervalSince(quietSince) > 0.5 {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test("Copies with the open files of the server the editing lane leaves it")
    func leavesOpenFilesToTheEditingLane() async throws {
        let local = try Fixtures.folder("queue-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let names = (0..<100).map { "f-\($0)" }
        try Self.write(Dictionary(uniqueKeysWithValues: names.map { ($0, 4_096) }), in: local)
        let (server, _, session) = try Self.memoryServer()
        server.holdsWrites = { _ in true }
        let setup = setup()
        setup.queue.connected(session, server: .named("memory"))

        let id = try #require(setup.queue.upload(try Self.rows(names, in: local), from: Self.path(local), to: Self.serverPath("/r")))

        #expect(await Self.eventually { server.openHandles >= 60 })
        #expect(await Self.quiet(server))
        #expect(server.mostOpenHandles == 60)
        setup.queue.stop(id)
        #expect(await Self.eventually { Self.ended(setup.queue, id) })
    }
}
