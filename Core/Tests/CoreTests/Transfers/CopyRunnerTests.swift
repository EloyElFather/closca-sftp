// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Copy runner: many files at once", .timeLimit(.minutes(2)), .onOwnThreads)
struct CopyRunnerTests {
    private struct Run {
        var results: [UInt64: Result<CopyOutcome, CopyError>] = [:]
        var asked = 0
        var events: [CopyRunner.Event] = []
    }

    // Runs the requests in order with one runner, and collects how each one ended.
    private func run(
        _ requests: [CopyRequest],
        runner: CopyRunner,
        control: CopyControl = CopyControl(),
        onEvent: (CopyRunner.Event) -> Void = { _ in }
    ) -> Run {
        var run = Run()
        runner.run(next: {
            guard run.asked < requests.count else {
                return nil
            }
            defer { run.asked += 1 }
            return (request: requests[run.asked], tag: UInt64(run.asked))
        }, control: control) { event in
            run.events.append(event)
            onEvent(event)
            if case .finished(let tag, let result) = event {
                #expect(run.results[tag] == nil)
                run.results[tag] = result
            }
        }
        return run
    }

    private func silentTransport() -> ScriptedTransport {
        ScriptedTransport { packet in packet.first == 1 ? [versionReply] : [] }
    }

    @Test("Uploads and downloads five hundred small files, all the same")
    func copiesFiveHundredSmallFiles() throws {
        let local = try Fixtures.folder("runner-local")
        let remote = try Fixtures.folder("runner-remote")
        let back = try Fixtures.folder("runner-back")
        defer { [local, remote, back].forEach { try? FileManager.default.removeItem(at: $0) } }
        var contents: [String: Data] = [:]
        for index in 0..<500 {
            let data = Data(Fixtures.randomBytes(4_096))
            contents["f-\(index)"] = data
            try data.write(to: local.appendingPathComponent("f-\(index)"))
        }
        let bench = try SFTPServerBench()
        let runner = CopyRunner(session: bench.session, limits: try bench.session.limits())

        let up = run(try (0..<500).map { try .upload("f-\($0)", from: local, to: remote) }, runner: runner)
        let down = run(try (0..<500).map { try .download("f-\($0)", from: remote, to: back) }, runner: runner)

        #expect(up.results.count == 500 && down.results.count == 500)
        #expect(up.results.values.allSatisfy { (try? $0.get()) != nil })
        #expect(down.results.values.allSatisfy { (try? $0.get()) != nil })
        for (name, data) in contents {
            #expect(try Data(contentsOf: remote.appendingPathComponent(name)) == data)
            #expect(try Data(contentsOf: back.appendingPathComponent(name)) == data)
        }
        #expect(Fixtures.names(in: remote).count == 500)
        #expect(Fixtures.names(in: back).count == 500)
    }

    @Test("Keeps no more files open on the server than its limits allow, and many at once")
    func keepsWithinTheOpenFilesLimit() throws {
        let local = try Fixtures.folder("runner-local")
        defer { try? FileManager.default.removeItem(at: local) }
        for index in 0..<200 {
            try Data(Fixtures.randomBytes(4_096)).write(to: local.appendingPathComponent("f-\(index)"))
        }

        for openFiles in [8, 64] {
            let server = MemorySFTPServer()
            server.put(.folder, at: "/srv")
            let session = try SFTPSession(transport: server.transport())
            let runner = CopyRunner(session: session, limits: SFTPLimits(readLength: 32_768, writeLength: 32_768, openFiles: openFiles))

            let finished = run(try (0..<200).map { try .upload("f-\($0)", from: local, to: "/srv") }, runner: runner)

            #expect(finished.results.values.allSatisfy { (try? $0.get()) != nil })
            #expect(server.mostOpenHandles <= openFiles)
            #expect(server.mostOpenHandles > openFiles / 2)
            #expect(server.paths.count == 201)
        }
    }

    @Test("Keeps at most a few mebibytes of data asked or sent without an answer, however many files it copies")
    func boundsTheDataWaiting() throws {
        let local = try Fixtures.folder("runner-local")
        defer { try? FileManager.default.removeItem(at: local) }
        for index in 0..<20 {
            try Data(Fixtures.randomBytes(4 << 20)).write(to: local.appendingPathComponent("f-\(index)"))
        }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        let session = try SFTPSession(transport: server.transport())
        let runner = CopyRunner(session: session, limits: .standard)
        var most = 0

        let finished = run(try (0..<20).map { try .upload("f-\($0)", from: local, to: "/srv") }, runner: runner) { event in
            if case .progress = event {
                most = max(most, runner.queuedBytes)
            }
        }

        #expect(finished.results.values.allSatisfy { (try? $0.get()) != nil })
        #expect(most <= CopyRunner.queuedData)
        #expect(most > CopyRunner.queuedData / 2)
    }

    @Test("Pausing lets what is in flight end and leaves the partial and temporary files to resume")
    func pausingLeavesPartialFiles() throws {
        let local = try Fixtures.folder("runner-local")
        let remote = try Fixtures.folder("runner-remote")
        let source = try Fixtures.folder("runner-source")
        defer { [local, remote, source].forEach { try? FileManager.default.removeItem(at: $0) } }
        for index in 0..<3 {
            try Data(Fixtures.randomBytes(8 << 20)).write(to: remote.appendingPathComponent("down-\(index)"))
            try Data(Fixtures.randomBytes(8 << 20)).write(to: source.appendingPathComponent("up-\(index)"))
        }
        let bench = try SFTPServerBench()
        let runner = CopyRunner(session: bench.session, limits: .standard)

        let downControl = CopyControl()
        let down = run(try (0..<3).map { try .download("down-\($0)", from: remote, to: local) }, runner: runner, control: downControl) { event in
            if case .progress = event { downControl.pause() }
        }
        let upControl = CopyControl()
        let up = run(try (0..<3).map { try .upload("up-\($0)", from: source, to: remote) }, runner: runner, control: upControl) { event in
            if case .progress = event { upControl.pause() }
        }

        #expect(down.results.count == 3 && down.results.values.allSatisfy { $0 == .failure(.stopped) })
        #expect(up.results.count == 3 && up.results.values.allSatisfy { $0 == .failure(.stopped) })
        #expect(Fixtures.names(in: local) == ["down-0.part", "down-1.part", "down-2.part"])
        for name in Fixtures.names(in: local) {
            #expect(Fixtures.extendedAttribute(ResumeRecord.attributeName, of: local.appendingPathComponent(name)) != nil)
        }
        let temporaries = Fixtures.names(in: remote).filter { $0.hasPrefix(".up-") && $0.hasSuffix(".part") }
        #expect(temporaries.count == 3)
        #expect(temporaries.allSatisfy { Fixtures.permissions(remote.appendingPathComponent($0)) == 0o600 })
        #expect(Fixtures.names(in: remote).count == 6)
    }

    @Test("Stopping deletes the partial and temporary files of what was being copied")
    func stoppingDeletesPartialFiles() throws {
        let local = try Fixtures.folder("runner-local")
        let remote = try Fixtures.folder("runner-remote")
        let source = try Fixtures.folder("runner-source")
        defer { [local, remote, source].forEach { try? FileManager.default.removeItem(at: $0) } }
        for index in 0..<3 {
            try Data(Fixtures.randomBytes(8 << 20)).write(to: remote.appendingPathComponent("down-\(index)"))
            try Data(Fixtures.randomBytes(8 << 20)).write(to: source.appendingPathComponent("up-\(index)"))
        }
        let bench = try SFTPServerBench()
        let runner = CopyRunner(session: bench.session, limits: .standard)

        let downControl = CopyControl()
        let down = run(try (0..<3).map { try .download("down-\($0)", from: remote, to: local) }, runner: runner, control: downControl) { event in
            if case .progress = event { downControl.stop() }
        }
        let upControl = CopyControl()
        let up = run(try (0..<3).map { try .upload("up-\($0)", from: source, to: remote) }, runner: runner, control: upControl) { event in
            if case .progress = event { upControl.stop() }
        }

        #expect(down.results.count == 3 && down.results.values.allSatisfy { $0 == .failure(.stopped) })
        #expect(up.results.count == 3 && up.results.values.allSatisfy { $0 == .failure(.stopped) })
        #expect(Fixtures.names(in: local).isEmpty)
        let deadline = Date().addingTimeInterval(10)
        while Fixtures.names(in: remote).count > 3, Date() < deadline {
            usleep(20_000)
        }
        #expect(Fixtures.names(in: remote) == ["down-0", "down-1", "down-2"])
    }

    @Test("Stops at once when the server does not answer")
    func stopsWithASilentServer() throws {
        let local = try Fixtures.folder("runner-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(Fixtures.randomBytes(1 << 20)).write(to: local.appendingPathComponent("data.bin"))
        let session = try SFTPSession(transport: silentTransport())
        let runner = CopyRunner(session: session, limits: .standard)
        let control = CopyControl()
        let stoppedAt = OSAllocatedUnfairLock(initialState: DispatchTime.now())
        Thread.detachNewThread {
            usleep(300_000)
            stoppedAt.withLock { $0 = .now() }
            control.stop()
        }

        let finished = run([try .upload("data.bin", from: local, to: "/srv"), try .upload("data.bin", from: local, to: "/srv", as: "other")], runner: runner, control: control)

        let returned = DispatchTime.now().uptimeNanoseconds - stoppedAt.withLock { $0 }.uptimeNanoseconds
        #expect(returned < 1_000_000_000)
        #expect(finished.results.count == 2 && finished.results.values.allSatisfy { $0 == .failure(.stopped) })
    }

    @Test("Says the server has been silent for a while when requests are waiting")
    func noticesASilentServer() throws {
        let local = try Fixtures.folder("runner-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(Fixtures.randomBytes(1 << 20)).write(to: local.appendingPathComponent("data.bin"))
        let session = try SFTPSession(transport: silentTransport())
        let runner = CopyRunner(session: session, limits: .standard, freeSpace: CopyRunner.freeSpace, silenceNotice: 0.3)
        let control = CopyControl()
        let started = DispatchTime.now().uptimeNanoseconds
        var silentAfter: UInt64?
        Thread.detachNewThread {
            usleep(3_000_000)
            control.stop()
        }

        _ = run([try .upload("data.bin", from: local, to: "/srv")], runner: runner, control: control) { event in
            if case .silent = event, silentAfter == nil {
                silentAfter = DispatchTime.now().uptimeNanoseconds - started
                control.stop()
            }
        }

        #expect(silentAfter.map { $0 >= 300_000_000 && $0 < 2_000_000_000 } == true)
    }

    @Test("Takes no more files once the connection is lost, and ends each one it started")
    func takesNoMoreFilesOnceTheConnectionIsLost() throws {
        let local = try Fixtures.folder("runner-local")
        let remote = try Fixtures.folder("runner-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        for index in 0..<100 {
            try Data(Fixtures.randomBytes(1 << 20)).write(to: local.appendingPathComponent("f-\(index)"))
        }
        let bench = try SFTPServerBench()
        let runner = CopyRunner(session: bench.session, limits: .standard)

        let finished = run(try (0..<100).map { try .upload("f-\($0)", from: local, to: remote) }, runner: runner) { event in
            if case .progress = event {
                bench.kill()
            }
        }

        #expect(finished.asked <= 64)
        #expect(finished.results.count == finished.asked)
        #expect(finished.results.values.allSatisfy { if case .failure(.remote) = $0 { return true }; return false })
    }

    @Test("Asks again after being told to wait, while a copy is in flight and once none is, without spinning")
    func asksAgainAfterWaiting() throws {
        let local = try Fixtures.folder("runner-local")
        let remote = try Fixtures.folder("runner-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let first = Fixtures.randomBytes(100_000)
        let second = Fixtures.randomBytes(200_000)
        try Data(first).write(to: local.appendingPathComponent("a"))
        try Data(second).write(to: local.appendingPathComponent("b"))
        let bench = try SFTPServerBench()
        let runner = CopyRunner(session: bench.session, limits: try bench.session.limits())
        var handed = 0
        var finished: [UInt64: Result<CopyOutcome, CopyError>] = [:]
        var idleCalls: [DispatchTime] = []
        var callsInFlight = 0

        runner.run(supply: {
            switch handed {
            case 0:
                handed = 1
                return .copy(try! .upload("a", from: local, to: remote), tag: 1)
            case 1 where finished[1] == nil:
                callsInFlight += 1
                return .later
            case 1 where idleCalls.count < 4:
                idleCalls.append(.now())
                return .later
            case 1:
                handed = 2
                return .copy(try! .upload("b", from: local, to: remote), tag: 2)
            default:
                return finished[2] == nil ? .later : .end
            }
        }, control: CopyControl()) { event in
            if case .finished(let tag, let result) = event {
                finished[tag] = result
            }
        }

        #expect(finished.count == 2)
        #expect(finished.values.allSatisfy { (try? $0.get()) != nil })
        #expect(try Data(contentsOf: remote.appendingPathComponent("a")) == Data(first))
        #expect(try Data(contentsOf: remote.appendingPathComponent("b")) == Data(second))
        #expect(callsInFlight > 0)
        #expect(idleCalls.count == 4)
        for (earlier, later) in zip(idleCalls, idleCalls.dropFirst()) {
            #expect(later.uptimeNanoseconds - earlier.uptimeNanoseconds >= 30_000_000)
        }
    }

    @Test("Tells that a copy ended before it asks for another file")
    func tellsAnEndBeforeAsking() throws {
        let local = try Fixtures.folder("runner-local")
        let remote = try Fixtures.folder("runner-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        for index in 0..<40 {
            try Data(Fixtures.randomBytes(4_096)).write(to: remote.appendingPathComponent("f-\(index)"))
        }
        let bench = try SFTPServerBench()
        let runner = CopyRunner(session: bench.session, limits: try bench.session.limits())
        var handed = 0
        var finished: Set<UInt64> = []
        var placedUntold: [String] = []

        runner.run(supply: {
            // A download is put in its place on this Mac by the runner, so a file there is a copy that ended.
            for index in 0..<handed where !finished.contains(UInt64(index)) {
                if FileManager.default.fileExists(atPath: local.appendingPathComponent("f-\(index)").path) {
                    placedUntold.append("f-\(index)")
                }
            }
            if handed < 40 {
                handed += 1
                return .copy(try! .download("f-\(handed - 1)", from: remote, to: local), tag: UInt64(handed - 1))
            }
            return finished.count < 40 ? .later : .end
        }, control: CopyControl()) { event in
            if case .finished(let tag, _) = event {
                finished.insert(tag)
            }
        }

        #expect(finished.count == 40)
        #expect(placedUntold.isEmpty)
    }

    // MARK: The editing lane

    // Holds the server's thread while it answers a STAT of /gate, so that what is asked meanwhile waits in the session.
    private final class Gate: @unchecked Sendable {
        static let path = Array("/gate".utf8)
        static let marker = Array("/marker".utf8)
        private let entered = Latch<Void>()
        private let opened = Latch<Void>()

        func transport(answeredBy server: MemorySFTPServer) -> ScriptedTransport {
            ScriptedTransport { [self] packet in
                if case .stat(_, let path)? = MemorySFTPServer.decode(packet), path == Self.path {
                    entered.set(())
                    _ = opened.wait(until: Date().addingTimeInterval(30))
                }
                return server.answer(packet)
            }
        }

        // Asks for /gate from a thread of its own, and returns once the server holds it.
        func close(_ session: SFTPSession) -> Bool {
            Thread.detachNewThread {
                _ = try? session.attributes(of: Self.path)
            }
            return entered.wait(until: Date().addingTimeInterval(30)) != nil
        }

        func open() {
            opened.set(())
        }

        // Queues a STAT of /marker with the priority of control. A runner asks for another file right after one begins,
        // and tells a copy ended right after it sends what cleans up: either is the moment its requests wait in the session.
        static func queueMarker(on session: SFTPSession) {
            session.send({ .stat(id: $0, path: marker) }, priority: .control, to: ReplyInbox(), tag: 0)
        }

        // What the server was asked next after /gate.
        static func nextAfterGate(_ transport: ScriptedTransport) -> Request? {
            let sent = transport.sent.compactMap(MemorySFTPServer.decode)
            guard let gate = sent.firstIndex(where: { if case .stat(_, let path) = $0 { return path == Self.path }; return false }),
                  gate + 1 < sent.count else {
                return nil
            }
            return sent[gate + 1]
        }
    }

    private static func isMarker(_ request: Request?) -> Bool {
        if case .stat(_, let path)? = request {
            return path == Gate.marker
        }
        return false
    }

    @Test("Leaves four open files of the server to the editing lane, and always one to the queue")
    func leavesRoomForEditing() {
        let limits = SFTPLimits(readLength: 32_768, writeLength: 65_536, openFiles: 64)
        #expect(limits.leavingRoomForEditing == SFTPLimits(readLength: 32_768, writeLength: 65_536, openFiles: 60))
        #expect(SFTPLimits(readLength: 32_768, writeLength: 32_768, openFiles: 6).leavingRoomForEditing.openFiles == 2)
        #expect(SFTPLimits(readLength: 32_768, writeLength: 32_768, openFiles: 5).leavingRoomForEditing.openFiles == 1)
        #expect(SFTPLimits(readLength: 32_768, writeLength: 32_768, openFiles: 3).leavingRoomForEditing.openFiles == 1)
        #expect(SFTPLimits(readLength: 32_768, writeLength: 32_768, openFiles: .min).leavingRoomForEditing.openFiles == 1)
    }

    @Test("Uploads a small edited file while a large upload of the queue waits for replies the server holds, each runner getting its own")
    func editsPastAHeldQueue() throws {
        let local = try Fixtures.folder("runner-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let large = Fixtures.randomBytes(8 << 20)
        let small = Fixtures.randomBytes(4_096)
        try Data(large).write(to: local.appendingPathComponent("large"))
        try Data(small).write(to: local.appendingPathComponent("small"))
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.holdsWrites = { $0.starts(with: Array("/srv/.large.".utf8)) }
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        let largeRequest = try CopyRequest.upload("large", from: local, to: "/srv")
        let smallRequest = try CopyRequest.upload("small", from: local, to: "/srv")
        let queued = Latch<Result<CopyOutcome, CopyError>>()
        let edited = Latch<Result<CopyOutcome, CopyError>>()

        Thread.detachNewThread {
            queued.set(copyOne(largeRequest, session: session, lane: .queue))
        }
        let deadline = Date().addingTimeInterval(30)
        while server.heldCount < InFlightBudget.minimum / 32_768, Date() < deadline {
            usleep(10_000)
        }
        Thread.detachNewThread {
            edited.set(copyOne(smallRequest, session: session, lane: .editing))
        }
        let editedFirst = edited.wait(until: Date().addingTimeInterval(30))
        let heldMeanwhile = server.heldCount
        server.holdsWrites = nil
        transport.release(server.takeHeld())
        let queuedResult = queued.wait(until: Date().addingTimeInterval(60))

        #expect(heldMeanwhile >= InFlightBudget.minimum / 32_768)
        #expect(editedFirst.map { (try? $0.get()) != nil } == true)
        #expect(queuedResult.map { (try? $0.get()) != nil } == true)
        #expect(Self.data(at: "/srv/small", on: server) == small)
        #expect(Self.data(at: "/srv/large", on: server) == large)
    }

    @Test("Sends what the editing lane asks with its own priority, after control queued later")
    func asksWithTheEditingPriority() throws {
        let local = try Fixtures.folder("runner-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(Fixtures.randomBytes(4_096)).write(to: local.appendingPathComponent("small"))
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        let gate = Gate()
        let transport = gate.transport(answeredBy: server)
        let session = try SFTPSession(transport: transport)
        let request = try CopyRequest.upload("small", from: local, to: "/srv")
        let markerQueued = Latch<Void>()
        let finished = Latch<Result<CopyOutcome, CopyError>>()
        #expect(gate.close(session))

        Thread.detachNewThread {
            let runner = CopyRunner(session: session, limits: .standard, lane: .editing)
            var handed = false
            runner.run(supply: {
                guard handed else {
                    handed = true
                    return .copy(request, tag: 1)
                }
                Gate.queueMarker(on: session)
                markerQueued.set(())
                return .end
            }, control: CopyControl()) { event in
                if case .finished(_, let result) = event {
                    finished.set(result)
                }
            }
        }
        #expect(markerQueued.wait(until: Date().addingTimeInterval(30)) != nil)
        gate.open()

        #expect(finished.wait(until: Date().addingTimeInterval(30)).map { (try? $0.get()) != nil } == true)
        #expect(Self.isMarker(Gate.nextAfterGate(transport)))
    }

    @Test("Sends what the editing lane cleans up when stopped with its own priority, after control queued later")
    func cleansUpWithTheEditingPriority() throws {
        let local = try Fixtures.folder("runner-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(Fixtures.randomBytes(1 << 20)).write(to: local.appendingPathComponent("large"))
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.holdsWrites = { _ in true }
        let gate = Gate()
        let transport = gate.transport(answeredBy: server)
        let session = try SFTPSession(transport: transport)
        let request = try CopyRequest.upload("large", from: local, to: "/srv")
        let control = CopyControl()
        let markerQueued = Latch<Void>()
        let finished = Latch<Result<CopyOutcome, CopyError>>()

        Thread.detachNewThread {
            finished.set(copyOne(request, session: session, lane: .editing, control: control) { event in
                if case .finished = event {
                    Gate.queueMarker(on: session)
                    markerQueued.set(())
                }
            })
        }
        let deadline = Date().addingTimeInterval(30)
        while server.heldCount == 0, Date() < deadline {
            usleep(10_000)
        }
        #expect(gate.close(session))
        control.stop()
        #expect(markerQueued.wait(until: Date().addingTimeInterval(30)) != nil)
        gate.open()

        #expect(finished.wait(until: Date().addingTimeInterval(30)) == .failure(.stopped))
        let sentDeadline = Date().addingTimeInterval(30)
        while !transport.sent.contains(where: { $0.first == 13 }), Date() < sentDeadline {
            usleep(10_000)
        }
        #expect(Self.isMarker(Gate.nextAfterGate(transport)))
        #expect(transport.sent.contains { $0.first == 13 })
    }

    private static func data(at path: String, on server: MemorySFTPServer) -> [UInt8]? {
        if case .file(let file)? = server.node(at: path) {
            return file.data
        }
        return nil
    }

    @Test("Says nothing of a silence while it has nothing in flight")
    func saysNothingWhileIdle() throws {
        let bench = try SFTPServerBench()
        let runner = CopyRunner(session: bench.session, limits: .standard, freeSpace: CopyRunner.freeSpace, silenceNotice: 0.1)
        let started = DispatchTime.now()
        var events: [CopyRunner.Event] = []

        runner.run(supply: {
            DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds < 400_000_000 ? .later : .end
        }, control: CopyControl()) { event in
            events.append(event)
        }

        #expect(events.isEmpty)
    }
}
