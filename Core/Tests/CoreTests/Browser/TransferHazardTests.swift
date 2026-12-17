// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Transfer hazards", .timeLimit(.minutes(2)))
@MainActor
struct TransferHazardTests {
    @MainActor
    private final class Log {
        var lines: [String] = []
    }

    private func queue() -> (TransferQueue, Log) {
        let log = Log()
        let local = PaneModel(worker: Worker(name: "hazard local pane"))
        let remote = PaneModel(worker: Worker(name: "hazard remote pane"))
        return (TransferQueue(local: local, remote: remote, log: { log.lines.append($0) }), log)
    }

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

    private static func name(_ text: String) -> FileName {
        FileName(Array(text.utf8))!
    }

    private static func path(_ url: URL) -> FilePath {
        FilePath(absolute: Array(url.path.utf8))!
    }

    private static func serverPath(_ text: String) -> FilePath {
        FilePath(absolute: Array(text.utf8))!
    }

    private static func state(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.State? {
        queue.items.first { $0.id == id }?.state
    }

    private static func report(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.Report? {
        switch state(queue, id) {
        case .finished(let report), .stopped(let report):
            report
        default:
            nil
        }
    }

    private static func folderRow(_ text: String) -> FileItem {
        FileItem(name: name(text), attributes: FileAttributes(permissions: 0o040755))
    }

    // The paths of the OPEN requests a server got.
    private static func opened(_ server: MemorySFTPServer) -> [String] {
        server.requests.compactMap {
            if case .open(_, let path, _, _) = $0 { return String(decoding: path, as: UTF8.self) }
            return nil
        }
    }

    // MARK: A link at the destination where a folder goes

    private func uploadIntoALinkedFolder(listsLinkTargets: Bool) async throws -> (report: TransferQueue.Report?, opened: [String]) {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try FileManager.default.createDirectory(at: local.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try Data("new".utf8).write(to: local.appendingPathComponent("sub/a.txt"))
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/dest")
        server.put(.folder, at: "/r/outside")
        // Someone else with write permission in the destination put a link there with the name of the folder being uploaded.
        server.put(.link(Array("/r/outside".utf8)), at: "/r/dest/sub")
        server.listsLinkTargets = listsLinkTargets
        let session = try SFTPSession(transport: server.transport())
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        var rows: [FileItem] = []
        try LocalDirectory().list(Self.path(local)) { rows += $0 }

        let id = try #require(queue.upload(rows.filter { $0.name == Self.name("sub") }, from: Self.path(local), to: Self.serverPath("/r/dest")))

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        return (Self.report(queue, id), Self.opened(server))
    }

    @Test("Refuses a link at the destination where a folder goes, when the listing tells it is a link")
    func refusesALinkTheListingTells() async throws {
        let (report, opened) = try await uploadIntoALinkedFolder(listsLinkTargets: false)

        #expect(report?.failures.first?.reason == .destinationIsLink)
        #expect(!opened.contains { $0.hasPrefix("/r/dest/sub/") })
    }

    @Test("Refuses a link at the destination where a folder goes, even when the listing gives it the attributes of its target")
    func refusesALinkTheListingHides() async throws {
        let (report, opened) = try await uploadIntoALinkedFolder(listsLinkTargets: true)

        #expect(report?.failures.first?.reason == .destinationIsLink, "the folder was taken as a folder: \(String(describing: report))")
        #expect(!opened.contains { $0.hasPrefix("/r/dest/sub/") }, "the upload wrote through the link: \(opened)")
    }

    // MARK: A download of `x` and `x.part`

    @Test("Downloading a folder with x and x.part gives each file its own bytes, and never asks about the partial file of x")
    func downloadsAFileAndOneNamedAsItsPartial() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let foo = Fixtures.randomBytes(6 << 20)
        let fooPart = Fixtures.randomBytes(1_000)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        server.put(.file(.init(data: foo)), at: "/r/d/foo")
        // Names between `foo` and `foo.part`, in the order the server lists them, so that the walk reaches
        // `foo.part` once `foo` is being copied.
        for index in 0..<150 {
            server.put(.file(.init(data: Fixtures.randomBytes(100))), at: String(format: "/r/d/foo.a%03d", index))
        }
        server.put(.file(.init(data: fooPart)), at: "/r/d/foo.part")
        // The first piece of `foo` is held back, so that `foo` is still being copied while the walk reaches `foo.part`.
        let held = HeldReply()
        let transport = ScriptedTransport { packet in
            let replies = server.answer(packet)
            // Only `foo` asks for 32 KiB at offset 0 (the standard read length); the other files are 100 bytes.
            if let request = MemorySFTPServer.decode(packet), case .read(_, _, 0, 32_768) = request, held.take(replies) {
                return []
            }
            return replies
        }
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))

        let id = try #require(queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))

        // The walk passes `foo.part` while `foo` waits for its first piece: at the destination it finds the partial
        // file of `foo`, which this same copy made, so it tells a clash instead of asking whether to replace it.
        #expect(await Self.eventually { (Self.progress(queue, id)?.filesDone ?? 0) >= 151 })
        if case .deciding = Self.state(queue, id) {
            Issue.record("the copy asked about the partial file of foo")
        }
        transport.release(held.replies)

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        let report = Self.report(queue, id)
        let placedFoo = try? Data(contentsOf: local.appendingPathComponent("d/foo"))
        let placedPart = try? Data(contentsOf: local.appendingPathComponent("d/foo.part"))
        #expect(placedFoo == Data(foo), "foo holds \(placedFoo?.count ?? -1) bytes that are not those of foo")
        // Had the walk reached `foo.part` before `foo` made its partial file, both would be copied.
        let clashed = report?.failures.contains { $0.name == "d/foo.part" && $0.reason == .nameClash } ?? false
        #expect(placedPart == Data(fooPart) || clashed, "foo.part neither copied nor told as a clash: \(String(describing: report))")
    }

    @Test("Going on from the partial file of x, a download never asks about it as if it were x.part of the server")
    func resumesAFileAndOneNamedAsItsPartial() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let foo = Fixtures.randomBytes(6 << 20)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        server.put(.file(.init(data: foo)), at: "/r/d/foo")
        for index in 0..<150 {
            server.put(.file(.init(data: Fixtures.randomBytes(100))), at: String(format: "/r/d/foo.a%03d", index))
        }
        server.put(.file(.init(data: Fixtures.randomBytes(1_000))), at: "/r/d/foo.part")
        // Only `foo` asks for whole pieces of 32 KiB; while the gate is closed a few of them are not answered, as few as
        // keep `foo` from ending without filling what the session sends at once.
        let gate = CountedGate()
        let transport = ScriptedTransport { packet in
            let replies = server.answer(packet)
            if let request = MemorySFTPServer.decode(packet), case .read(_, _, _, 32_768) = request, gate.keep(replies) {
                return []
            }
            return replies
        }
        gate.close(keeping: 1)
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        let id = try #require(queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))
        // The first run passes everything but `foo`, which waits for its pieces, and is paused: `foo` keeps its partial file.
        #expect(await Self.eventually { (Self.progress(queue, id)?.filesDone ?? 0) >= 151 })
        queue.pause(id)
        transport.release(gate.open())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
        #expect(FileManager.default.fileExists(atPath: local.appendingPathComponent("d/foo.part").path))
        // The comparison of the next run asks for 64 KiB, two pieces: both wait.
        gate.close(keeping: 2)

        // The next run goes on from that partial file, and its walk passes `foo.part` while `foo` compares what it has.
        queue.resume(id)
        #expect(await Self.eventually {
            if case .deciding = Self.state(queue, id) { return true }
            return (Self.progress(queue, id)?.filesDone ?? 0) >= 151
        })
        if case .deciding = Self.state(queue, id) {
            Issue.record("the copy asked about the partial file of foo")
            queue.decide(.skip, forAll: true, item: id)
        }
        transport.release(gate.open())

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        #expect((try? Data(contentsOf: local.appendingPathComponent("d/foo"))) == Data(foo))
        transport.close()
    }

    // MARK: Pausing again and again

    // Uploads files of these sizes to a memory server whose WRITE answers wait while the gate holds them.
    private func pausedUpload(_ sizes: [String: Int]) async throws -> (TransferQueue, TransferQueue.ID, ScriptedTransport, MemorySFTPServer, OffsetGate, URL) {
        let local = try Fixtures.folder("hazard-local")
        for (file, size) in sizes {
            try Data(Fixtures.randomBytes(size)).write(to: local.appendingPathComponent(file))
        }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        let gate = OffsetGate()
        let transport = ScriptedTransport { packet in
            let replies = server.answer(packet)
            if let request = MemorySFTPServer.decode(packet), case .write(_, _, let offset, _) = request, gate.keep(replies, at: offset) {
                return []
            }
            return replies
        }
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        var rows: [FileItem] = []
        try LocalDirectory().list(Self.path(local)) { rows += $0 }
        let id = try #require(queue.upload(rows, from: Self.path(local), to: Self.serverPath("/r")))
        return (queue, id, transport, server, gate, local)
    }

    // Pauses once some writes wait, and lets them end.
    private func pauseOnceHeld(_ queue: TransferQueue, _ id: TransferQueue.ID, _ transport: ScriptedTransport, _ gate: OffsetGate) async {
        #expect(await Self.eventually { gate.count >= 4 })
        queue.pause(id)
        transport.release(gate.open())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
    }

    @Test("Keeps a file it left halfway once, however many pauses in a row leave it")
    func keepsEachLeftoverOnce() async throws {
        let (queue, id, transport, _, gate, local) = try await pausedUpload(["a": 8 << 20, "b": 8 << 20])
        defer { try? FileManager.default.removeItem(at: local) }
        gate.hold { _ in true }
        await pauseOnceHeld(queue, id, transport, gate)
        #expect(queue.leftoverCount(of: id) == 2)

        gate.hold { _ in true }
        queue.resume(id)
        await pauseOnceHeld(queue, id, transport, gate)

        #expect(queue.leftoverCount(of: id) == 2)
        queue.stop(id)
        transport.close()
    }

    @Test("Forgets a file it left halfway once a later run of the item copied it")
    func forgetsWhatALaterRunCopied() async throws {
        // Larger than the 4 MiB a copy keeps in flight, so that a pause cannot end either of them.
        let (queue, id, transport, server, gate, local) = try await pausedUpload(["a": 6 << 20, "b": 16 << 20])
        defer { try? FileManager.default.removeItem(at: local) }
        gate.hold { _ in true }
        await pauseOnceHeld(queue, id, transport, gate)
        #expect(queue.leftoverCount(of: id) == 2)

        // The next run copies all of `a`, and only the first 6 MiB of `b`.
        gate.hold { $0 >= 6 << 20 }
        queue.resume(id)
        #expect(await Self.eventually { server.node(at: "/r/a") != nil })
        await pauseOnceHeld(queue, id, transport, gate)

        #expect(queue.leftoverCount(of: id) == 1)
        queue.stop(id)
        transport.close()
    }

    // MARK: Closing

    @Test("Closing keeps the partial file of a paused item, to go on from when the same file is copied again")
    func closingKeepsWhatWasPaused() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.file(.init(data: Fixtures.randomBytes(8 << 20))), at: "/r/big")
        server.holdsFirstRead = true
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        let row = FileItem(name: Self.name("big"), attributes: FileAttributes(size: 8 << 20, permissions: 0o100644))
        let id = try #require(queue.download([row], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { server.heldCount == 1 })
        queue.pause(id)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })

        await queue.close()

        #expect(FileManager.default.fileExists(atPath: local.appendingPathComponent("big.part").path))
        transport.close()
    }

    @Test("Stopping an item paused again before it copied anything removes the partial file an earlier pause left")
    func stoppingRemovesWhatAnEarlierPauseLeft() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.file(.init(data: Fixtures.randomBytes(8 << 20))), at: "/r/big")
        server.holdsFirstRead = true
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        let row = FileItem(name: Self.name("big"), attributes: FileAttributes(size: 8 << 20, permissions: 0o100644))
        let id = try #require(queue.download([row], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { server.heldCount == 1 })
        queue.pause(id)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
        let partial = local.appendingPathComponent("big.part")
        #expect(FileManager.default.fileExists(atPath: partial.path))

        // Resumed and paused again at once: the second run ends before it takes the file again.
        queue.resume(id)
        queue.pause(id)
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
        queue.stop(id)

        #expect(await Self.eventually { !FileManager.default.fileExists(atPath: partial.path) })
        transport.close()
    }

    @Test("Closing starts nothing that waits its turn")
    func closingStartsNothingThatWaits() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.file(.init(data: Fixtures.randomBytes(8 << 20))), at: "/r/first")
        server.put(.file(.init(data: Fixtures.randomBytes(1_000))), at: "/r/second")
        server.holdsFirstRead = true
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        let first = try #require(queue.download(
            [FileItem(name: Self.name("first"), attributes: FileAttributes(size: 8 << 20, permissions: 0o100644))],
            from: Self.serverPath("/r"), to: Self.path(local)
        ))
        let second = try #require(queue.download(
            [FileItem(name: Self.name("second"), attributes: FileAttributes(size: 1_000, permissions: 0o100644))],
            from: Self.serverPath("/r"), to: Self.path(local)
        ))
        #expect(await Self.eventually { server.heldCount == 1 })

        // Closing starts while the first piece is still held back; a moment later it is answered and the copy can end.
        let held = server.takeHeld()
        Thread.detachNewThread {
            usleep(300_000)
            transport.release(held)
        }
        await queue.close()

        #expect(await Self.eventually { Self.state(queue, first) == .interrupted })
        #expect(Self.state(queue, second) == .waiting)
        #expect(!Self.opened(server).contains("/r/second"))
        transport.close()
    }

    private static func progress(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.Progress? {
        queue.items.first { $0.id == id }?.progress
    }
}

// Keeps the replies of the first few requests given to it while closed.
private final class CountedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [[UInt8]] = []
    private var left = 0

    func keep(_ replies: [[UInt8]]) -> Bool {
        lock.withLock {
            guard left > 0 else {
                return false
            }
            left -= 1
            held += replies
            return true
        }
    }

    func open() -> [[UInt8]] {
        lock.withLock {
            left = 0
            defer { held = [] }
            return held
        }
    }

    func close(keeping count: Int) {
        lock.withLock { left = count }
    }
}

// Keeps the replies of the writes at the offsets it is told to hold, until opened.
private final class OffsetGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [[UInt8]] = []
    private var holds: ((UInt64) -> Bool)?

    var count: Int {
        lock.withLock { held.count }
    }

    func keep(_ replies: [[UInt8]], at offset: UInt64) -> Bool {
        lock.withLock {
            guard let holds, holds(offset) else {
                return false
            }
            held += replies
            return true
        }
    }

    func hold(_ offsets: @escaping (UInt64) -> Bool) {
        lock.withLock { holds = offsets }
    }

    func open() -> [[UInt8]] {
        lock.withLock {
            holds = nil
            defer { held = [] }
            return held
        }
    }
}

// Keeps the replies of the first request it is given, once.
private final class HeldReply: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [[UInt8]]?

    func take(_ replies: [[UInt8]]) -> Bool {
        lock.withLock {
            guard held == nil else {
                return false
            }
            held = replies
            return true
        }
    }

    var replies: [[UInt8]] {
        lock.withLock { held ?? [] }
    }
}
