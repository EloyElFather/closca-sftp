// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Copy hazards", .timeLimit(.minutes(2)), .onOwnThreads)
struct CopyHazardTests {
    private static let mebibyte = 1 << 20

    private func server(with files: [String: MemorySFTPServer.Node] = [:]) -> MemorySFTPServer {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        for (path, node) in files {
            server.put(node, at: path)
        }
        return server
    }

    private func temporaryPath(of url: URL, named name: String) throws -> String {
        var info = stat()
        #expect(lstat(url.path, &info) == 0)
        let temporary = PartialName.remote(for: Fixtures.name(name), marker: FileUpload.marker(of: info))
        return "/srv/" + String(decoding: temporary.bytes, as: UTF8.self)
    }

    // Runs one copy on a thread of its own and hands its result over when it ends.
    private func runInBackground(
        _ request: CopyRequest, session: SFTPSession, control: CopyControl, onEvent: @escaping @Sendable (CopyRunner.Event) -> Void
    ) -> Latch<Result<CopyOutcome, CopyError>> {
        let ended = Latch<Result<CopyOutcome, CopyError>>()
        Thread.detachNewThread {
            ended.set(copyOne(request, session: session, control: control, onEvent: onEvent))
        }
        return ended
    }

    // MARK: Finding: pausing while a resumed copy compares hangs for ever

    @Test("Pausing an upload that resumes, before it starts comparing, ends the copy as paused")
    func pausingAResumedUploadEnds() throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let source = local.appendingPathComponent("data.bin")
        try Data(data).write(to: source)
        let server = server()
        // A temporary file an earlier upload of this same original left, cut short (not paused): it is read back on resuming.
        server.put(.file(.init(data: Array(data.prefix(300_000)), permissions: 0o600)), at: try temporaryPath(of: source, named: "data.bin"))
        let session = try SFTPSession(transport: server.transport())
        let control = CopyControl()

        // The person presses Pause right after the copy began: the LSTAT, OPEN, FSTAT and probe of the resume are still to come.
        let ended = runInBackground(try .upload("data.bin", from: local, to: "/srv", resume: true), session: session, control: control) { event in
            if case .started = event {
                control.pause()
            }
        }

        let result = ended.wait(until: Date().addingTimeInterval(10))
        #expect(result == .failure(.stopped), "the paused copy never ended")
        // Lets the runner go, whatever happened.
        control.stop()
        _ = ended.wait(until: Date().addingTimeInterval(10))
    }

    @Test("Pausing a download that resumes, right when it starts comparing, ends the copy as paused")
    func pausingAResumedDownloadEnds() throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        // A partial file of ours, marked as safe up to 512 KiB, for a file of that size and date.
        let partial = local.appendingPathComponent("data.bin.part")
        try Data(data.prefix(512 * 1_024)).write(to: partial)
        let mark = ResumeRecord(size: UInt64(data.count), modified: 1_700_000_000, safe: 512 * 1_024).bytes
        #expect(setxattr(partial.path, ResumeRecord.attributeName, mark, mark.count, 0, 0) == 0)
        let session = try SFTPSession(transport: server.transport())
        let control = CopyControl()

        // `.started` comes from the answer of FSTAT, just before the copy starts comparing the partial file.
        let ended = runInBackground(try .download("data.bin", from: "/srv", to: local, resume: true), session: session, control: control) { event in
            if case .started = event {
                control.pause()
            }
        }

        let result = ended.wait(until: Date().addingTimeInterval(10))
        #expect(result == .failure(.stopped), "the paused copy never ended")
        control.stop()
        _ = ended.wait(until: Date().addingTimeInterval(10))
    }

    // MARK: A temporary file someone else made

    @Test("Goes on from no temporary file that others may read or that has another owner: it makes a new one", arguments: [
        (0o644 as UInt32, FileAttributes.Owner(userID: 501, groupID: 20)),
        (0o600 as UInt32, FileAttributes.Owner(userID: 999, groupID: 999)),
    ])
    func startsOverFromAStrangeTemporary(permissions: UInt32, owner: FileAttributes.Owner) throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let source = local.appendingPathComponent("data.bin")
        try Data(data).write(to: source)
        let server = server()
        // Its name says it is a temporary file of this original, and what it holds is right; who made it is not.
        let temporary = try temporaryPath(of: source, named: "data.bin")
        server.put(.file(.init(data: Array(data.prefix(300_000)), permissions: permissions, owner: owner)), at: temporary)
        let session = try SFTPSession(transport: server.transport())

        let outcome = copyOne(try .upload("data.bin", from: local, to: "/srv", resume: true), session: session)

        #expect(throws: Never.self) { try outcome.get() }
        // Nothing of it was read back to go on from.
        #expect(!server.requests.contains { if case .read = $0 { return true }; return false })
        if case .file(let file)? = server.node(at: "/srv/data.bin") {
            #expect(file.data == data)
        } else {
            Issue.record("data.bin is not on the server")
        }
        #expect(server.node(at: temporary) == nil)
    }

    @Test("Pausing a download while it compares lets the reads in flight end before it stops")
    func pausingLetsAComparisonEnd() throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.mebibyte)
        let server = server(with: ["/srv/data.bin": .file(.init(data: data))])
        // The first READ is the first of the comparison, and its answer is held back.
        server.holdsFirstRead = true
        let partial = local.appendingPathComponent("data.bin.part")
        try Data(data.prefix(512 * 1_024)).write(to: partial)
        let mark = ResumeRecord(size: UInt64(data.count), modified: 1_700_000_000, safe: 512 * 1_024).bytes
        #expect(setxattr(partial.path, ResumeRecord.attributeName, mark, mark.count, 0, 0) == 0)
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        let control = CopyControl()
        let ended = runInBackground(try .download("data.bin", from: "/srv", to: local, resume: true), session: session, control: control) { _ in }
        #expect(waitUntil { server.heldCount == 1 })

        control.pause()

        // What is in flight ends first: a pause is never a way to drop answers.
        #expect(ended.wait(until: Date().addingTimeInterval(0.5)) == nil)
        transport.release(server.takeHeld())
        #expect(ended.wait(until: Date().addingTimeInterval(10)) == .failure(.stopped))
        #expect(FileManager.default.fileExists(atPath: partial.path))
    }

    // MARK: Finding: a download puts in its place whatever has the name of its partial file

    @Test("A download never puts in its place a file that took the name of its partial file meanwhile")
    func neverPlacesAnotherFileByTheNameOfItsPartial() throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let foo = Fixtures.randomBytes(6 * Self.mebibyte)
        let fooPart = Fixtures.randomBytes(1_000)
        // A folder of the server with a file and another named as the partial file of the first: `x` and `x.part`.
        let server = server(with: ["/srv/foo": .file(.init(data: foo)), "/srv/foo.part": .file(.init(data: fooPart))])
        server.holdsFirstRead = true
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        let runner = CopyRunner(session: session, limits: .standard)
        let partialURL = local.appendingPathComponent("foo.part")
        var handedFirst = false
        var handedSecond = false
        var secondEnded = false
        var released = false
        var results: [UInt64: Result<CopyOutcome, CopyError>] = [:]

        runner.run(supply: {
            if !handedFirst {
                handedFirst = true
                return .copy(try! .download("foo", from: "/srv", to: local), tag: 1)
            }
            if !handedSecond {
                // Once `foo` has made its partial file, the walk finds `foo.part` at the destination, and the person
                // decides to replace it (or decided "Replace" for every file before): the request carries its identity.
                guard Fixtures.extendedAttribute(ResumeRecord.attributeName, of: partialURL) != nil,
                      let identity = Fixtures.identity(partialURL) else {
                    return .later
                }
                handedSecond = true
                return .copy(try! .download("foo.part", from: "/srv", to: local, replacing: .local(identity)), tag: 2)
            }
            guard secondEnded else {
                return .later
            }
            if !released {
                // `foo.part` is in place: now the first READ of `foo` is answered, and `foo` ends.
                released = true
                transport.release(server.takeHeld())
            }
            return .end
        }, control: CopyControl()) { event in
            if case .finished(let tag, let result) = event {
                results[tag] = result
                if tag == 2 {
                    secondEnded = true
                }
            }
        }

        // Each file ends up with its own bytes, or the copy that cannot place its file fails: never `foo` with the bytes of `foo.part`.
        let placedFoo = try? Data(contentsOf: local.appendingPathComponent("foo"))
        if case .success = results[1] {
            #expect(placedFoo == Data(foo), "foo was reported copied but holds \(placedFoo?.count ?? -1) bytes, not those of foo")
        }
        #expect(placedFoo != Data(fooPart), "foo holds the bytes of foo.part")
        #expect(results[1] != nil && results[2] != nil)
    }

    @Test("Stopping a download leaves alone a file that took the name of its partial file meanwhile")
    func stoppingLeavesAnotherFileByTheNameOfItsPartial() throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/foo": .file(.init(data: Fixtures.randomBytes(Self.mebibyte)))])
        server.holdsFirstRead = true
        let session = try SFTPSession(transport: server.transport())
        let control = CopyControl()
        let partialURL = local.appendingPathComponent("foo.part")
        let other = Data("someone else's".utf8)
        let ended = runInBackground(try .download("foo", from: "/srv", to: local), session: session, control: control) { _ in }
        #expect(waitUntil { Fixtures.extendedAttribute(ResumeRecord.attributeName, of: partialURL) != nil })

        // Another file takes the name of the partial file, as a copy of something named `foo.part` would.
        let replacement = local.appendingPathComponent("replacement")
        try other.write(to: replacement)
        #expect(rename(replacement.path, partialURL.path) == 0)
        control.stop()

        #expect(ended.wait(until: Date().addingTimeInterval(10)) == .failure(.stopped))
        #expect(try Data(contentsOf: partialURL) == other)
    }

    // MARK: Finding: the limits a server announces can make each READ one byte

    // A session to a memory server that answers limits@openssh.com with reads and writes of one byte.
    private func tinyLimitsSession(_ server: MemorySFTPServer) throws -> SFTPSession {
        server.extensions.append(("limits@openssh.com", "1"))
        let transport = ScriptedTransport { packet in
            guard let request = MemorySFTPServer.decode(packet), case .extended(let id, let name, _) = request,
                  name == Array("limits@openssh.com".utf8) else {
                return server.answer(packet)
            }
            var writer = ByteWriter()
            writer.writeUInt8(201)
            writer.writeUInt32(id)
            writer.writeUInt64(256 * 1_024)
            writer.writeUInt64(1)
            writer.writeUInt64(1)
            writer.writeUInt64(64)
            return [writer.bytes]
        }
        return try SFTPSession(transport: transport)
    }

    @Test("Asks for data in pieces of a sensible size, whatever limits the server announces")
    func ignoresTinyLimits() throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        var times: [(Int, TimeInterval, Int)] = []
        var lastLimits = SFTPLimits.standard
        for size in [2_048, 4_096, 8_192] {
            let data = Fixtures.randomBytes(size)
            let server = server(with: ["/srv/d\(size)": .file(.init(data: data))])
            let session = try tinyLimitsSession(server)
            let limits = try session.limits()
            lastLimits = limits
            let started = Date()
            let outcome = copyOne(try .download("d\(size)", from: "/srv", to: local), session: session, limits: limits)
            let elapsed = Date().timeIntervalSince(started)
            let reads = server.requests.filter { if case .read = $0 { return true }; return false }.count
            times.append((size, elapsed, reads))
            #expect(throws: Never.self) { try outcome.get() }
        }
        #expect(lastLimits.readLength >= 4_096, "the server made every READ \(lastLimits.readLength) bytes")
        #expect(times.allSatisfy { $0.2 < 100 }, "a READ per byte")
    }

    @Test("Keeps at most a limited number of pieces of one file in flight, however small the pieces")
    func capsPiecesInFlight() {
        var window = DataWindow(from: 0, to: 8 << 20, chunk: SFTPLimits.smallestLength)
        var taken: [Range<UInt64>] = []
        while let piece = window.take(span: CopyRunner.maxSpan) {
            taken.append(piece)
        }

        #expect(taken.count == DataWindow.mostInFlight)
        // One answer makes room for one more piece.
        window.answered(taken[5])
        #expect(window.take(span: CopyRunner.maxSpan) != nil)
        #expect(window.take(span: CopyRunner.maxSpan) == nil)
    }

    @Test("Stops at once a copy whose server announced tiny limits")
    func stopsWithTinyLimits() throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = server(with: ["/srv/data.bin": .file(.init(data: Fixtures.randomBytes(8 * Self.mebibyte)))])
        let session = try tinyLimitsSession(server)
        let limits = try session.limits()
        let control = CopyControl()
        let ended = Latch<Result<CopyOutcome, CopyError>>()

        // The person stops it as soon as the first bytes are written.
        Thread.detachNewThread {
            ended.set(copyOne(try! .download("data.bin", from: "/srv", to: local), session: session, limits: limits, control: control) { event in
                if case .progress = event {
                    control.stop()
                }
            })
        }

        let result = ended.wait(until: Date().addingTimeInterval(10))
        #expect(result == .failure(.stopped), "stopping did nothing for 10 s")
        #expect(!FileManager.default.fileExists(atPath: local.appendingPathComponent("data.bin").path))
    }
}
