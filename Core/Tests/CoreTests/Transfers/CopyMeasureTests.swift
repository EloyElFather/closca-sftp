// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import os
import Testing
@testable import Core

@Suite(
    "Measures of copying files",
    .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil),
    .enabled(if: TemporarySSHD.isAvailable),
    .onOwnThreads
)
struct CopyMeasureTests {
    private static func seconds(_ body: () throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    }

    // A session through ssh to the temporary server, straight or through the link's port.
    private static func session(_ server: TemporarySSHD, port: UInt16) throws -> (SFTPSession, ProcessTransport) {
        let transport = try ProcessTransport(
            executableURL: server.sshProgram,
            arguments: ["-o", "BatchMode=yes", "-o", "HostKeyAlias=[127.0.0.1]:\(server.port)", "-p", String(port), "-s", "--", "127.0.0.1", "sftp"]
        )
        endIfStuck(transport.process, after: 600)
        return (try SFTPSession(transport: transport), transport)
    }

    // Runs the sftp of OpenSSH with a batch of commands and returns how long it took.
    private static func sftp(_ server: TemporarySSHD, port: UInt16, _ commands: [String]) throws -> Double {
        let batch = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID().uuidString)")
        try commands.joined(separator: "\n").appending("\n").write(to: batch, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: batch) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sftp")
        process.arguments = [
            "-q", "-S", server.sshProgram.path, "-o", "BatchMode=yes", "-o", "HostKeyAlias=[127.0.0.1]:\(server.port)",
            "-P", String(port), "-b", batch.path, "127.0.0.1",
        ]
        process.standardOutput = FileHandle.nullDevice
        let time = try seconds {
            try process.run()
            endIfStuck(process, after: 600)
            process.waitUntilExit()
        }
        #expect(process.terminationStatus == 0)
        return time
    }

    // Copies requests with a runner of their own and returns how long it took; every copy has to work.
    private static func copy(_ requests: [CopyRequest], session: SFTPSession) throws -> Double {
        let runner = CopyRunner(session: session, limits: try session.limits())
        var index = 0
        var failures = 0
        let time = seconds {
            runner.run(next: {
                guard index < requests.count else {
                    return nil
                }
                defer { index += 1 }
                return (request: requests[index], tag: UInt64(index))
            }, control: CopyControl()) { event in
                if case .finished(_, .failure) = event {
                    failures += 1
                }
            }
        }
        #expect(failures == 0)
        return time
    }

    // Asks STAT every half second while the body runs, and returns how long each took.
    private static func browsing(_ session: SFTPSession, while body: () throws -> Void) rethrows -> [Double] {
        let probes = OSAllocatedUnfairLock(initialState: [Double]())
        let finished = OSAllocatedUnfairLock(initialState: false)
        let done = Latch<Void>()
        Thread.detachNewThread {
            usleep(500_000)
            while !finished.withLock({ $0 }) {
                let start = DispatchTime.now().uptimeNanoseconds
                guard (try? session.attributes(of: Array("/".utf8))) != nil else {
                    break
                }
                probes.withLock { $0.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9) }
                usleep(500_000)
            }
            done.set(())
        }
        try body()
        finished.withLock { $0 = true }
        _ = done.wait(until: Date().addingTimeInterval(10))
        return probes.withLock { $0 }.sorted()
    }

    private static func median(_ values: [Double]) -> Double {
        values.isEmpty ? .nan : values[values.count / 2]
    }

    private static func sparseFile(_ url: URL, size: UInt64) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: size)
        try handle.close()
    }

    @Test("Measures a large file through ssh on this Mac against the sftp of OpenSSH")
    func measuresALargeFileLocally() throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let source = try Fixtures.folder("measure-source")
        let target = try Fixtures.folder("measure-target")
        defer { [source, target].forEach { try? FileManager.default.removeItem(at: $0) } }
        let size: UInt64 = 1 << 30
        try Self.sparseFile(source.appendingPathComponent("big"), size: size)
        let (session, _) = try Self.session(server, port: server.port)
        defer { session.close() }

        let ourGet = try Self.copy([try .download("big", from: source, to: target)], session: session)
        try FileManager.default.removeItem(at: target.appendingPathComponent("big"))
        let theirGet = try Self.sftp(server, port: server.port, ["get \(source.path)/big \(target.path)/big"])
        try FileManager.default.removeItem(at: target.appendingPathComponent("big"))
        let ourPut = try Self.copy([try .upload("big", from: source, to: target)], session: session)
        try FileManager.default.removeItem(at: target.appendingPathComponent("big"))
        let theirPut = try Self.sftp(server, port: server.port, ["put \(source.path)/big \(target.path)/big"])

        let megabytes = Double(size) / 1e6
        print(String(
            format: "MEASURE 1 GiB on this Mac: download %.0f MB/s (sftp %.0f MB/s), upload %.0f MB/s (sftp %.0f MB/s)",
            megabytes / ourGet, megabytes / theirGet, megabytes / ourPut, megabytes / theirPut
        ))
        #expect(ourGet <= theirGet * 1.1)
        #expect(ourPut <= theirPut * 1.1)
    }

    @Test("Measures a large file on a slow, near link, browsing meanwhile")
    func measuresALargeFileOnASlowLink() throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let link = try SimulatedLink(target: server.port, roundTrip: 0.02, bytesPerSecond: 5_000_000, buffer: 256 * 1_024)
        defer { link.stop() }
        let source = try Fixtures.folder("measure-source")
        let target = try Fixtures.folder("measure-target")
        defer { [source, target].forEach { try? FileManager.default.removeItem(at: $0) } }
        let size = 50_000_000
        try Data(Fixtures.randomBytes(size)).write(to: source.appendingPathComponent("big"))
        let (session, _) = try Self.session(server, port: link.port)
        defer { session.close() }

        var down = 0.0
        let downBrowsing = try Self.browsing(session) {
            down = try Self.copy([try .download("big", from: source, to: target)], session: session)
        }
        try FileManager.default.removeItem(at: target.appendingPathComponent("big"))
        var up = 0.0
        let upBrowsing = try Self.browsing(session) {
            up = try Self.copy([try .upload("big", from: source, to: target)], session: session)
        }

        print(String(
            format: "MEASURE 20 ms, 5 MB/s: download %.2f MB/s browsing median %.0f ms max %.0f ms; upload %.2f MB/s browsing median %.0f ms max %.0f ms",
            Double(size) / down / 1e6, Self.median(downBrowsing) * 1000, (downBrowsing.last ?? .nan) * 1000,
            Double(size) / up / 1e6, Self.median(upBrowsing) * 1000, (upBrowsing.last ?? .nan) * 1000
        ))
        #expect(Double(size) / down >= 4_800_000)
        #expect(Double(size) / up >= 4_800_000)
        #expect(Self.median(downBrowsing) < 0.1)
        #expect(Self.median(upBrowsing) < 0.1)
    }

    @Test("Measures a small edited file replaced alone and while the queue uploads a large one, on a slow, near link")
    func measuresAnEditBesideTheQueue() throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let link = try SimulatedLink(target: server.port, roundTrip: 0.02, bytesPerSecond: 2_000_000, buffer: 256 * 1_024)
        defer { link.stop() }
        let source = try Fixtures.folder("measure-source")
        let target = try Fixtures.folder("measure-target")
        defer { [source, target].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Data(Fixtures.randomBytes(4_096)).write(to: source.appendingPathComponent("edited.txt"))
        try Data(Fixtures.randomBytes(64 << 20)).write(to: source.appendingPathComponent("big"))
        let (session, _) = try Self.session(server, port: link.port)
        defer { session.close() }
        let limits = try session.limits()
        _ = try Self.copy([try .upload("edited.txt", from: source, to: target)], session: session)
        let edit = try CopyRequest.upload("edited.txt", from: source, to: target, replacing: .remote)
        var failures = 0
        let times = { () -> [Double] in
            (0..<11).map { _ in
                Self.seconds {
                    if case .failure = copyOne(edit, session: session, limits: limits, lane: .editing) {
                        failures += 1
                    }
                }
            }.sorted()
        }

        let alone = times()
        let big = try CopyRequest.upload("big", from: source, to: target)
        let control = CopyControl()
        let copying = Latch<Void>()
        let ended = Latch<Void>()
        Thread.detachNewThread {
            let runner = CopyRunner(session: session, limits: limits.leavingRoomForEditing)
            var pending: CopyRequest? = big
            runner.run(next: {
                defer { pending = nil }
                return pending.map { (request: $0, tag: UInt64(0)) }
            }, control: control) { event in
                if case .progress = event {
                    copying.set(())
                }
            }
            ended.set(())
        }
        #expect(copying.wait(until: Date().addingTimeInterval(60)) != nil)
        let beside = times()
        let stillCopying = ended.wait(until: Date()) == nil
        control.stop()
        _ = ended.wait(until: Date().addingTimeInterval(30))

        print(String(
            format: "MEASURE edit of 4 KiB at 20 ms, 2 MB/s: alone median %.0f ms max %.0f ms; beside an upload of 64 MiB median %.0f ms max %.0f ms",
            Self.median(alone) * 1000, (alone.last ?? .nan) * 1000, Self.median(beside) * 1000, (beside.last ?? .nan) * 1000
        ))
        #expect(failures == 0)
        #expect(stillCopying)
        #expect((beside.last ?? .infinity) < Double(64 << 20) / 2_000_000 / 10)
    }

    @Test("Measures five hundred small files on a near link against the sftp of OpenSSH")
    func measuresSmallFilesOnANearLink() throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let link = try SimulatedLink(target: server.port, roundTrip: 0.01, bytesPerSecond: 0, buffer: 4 * 1_024 * 1_024)
        defer { link.stop() }
        let source = try Fixtures.folder("measure-source")
        let ours = try Fixtures.folder("measure-ours")
        let theirs = try Fixtures.folder("measure-theirs")
        defer { [source, ours, theirs].forEach { try? FileManager.default.removeItem(at: $0) } }
        let folder = source.appendingPathComponent("section")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for index in 0..<500 {
            try Data(Fixtures.randomBytes(4_096)).write(to: folder.appendingPathComponent("f-\(index)"))
        }
        let (session, _) = try Self.session(server, port: link.port)
        defer { session.close() }

        let ourTime = try Self.copy(try (0..<500).map { try .upload("f-\($0)", from: folder, to: ours) }, session: session)
        let theirTime = try Self.sftp(server, port: link.port, ["put -r \(folder.path) \(theirs.path)"])

        print(String(format: "MEASURE 500 files of 4 KiB at 10 ms: %.2f s (sftp put -r %.2f s, %.0f times as fast)", ourTime, theirTime, theirTime / ourTime))
        #expect(Fixtures.names(in: ours).count == 500)
        #expect(ourTime * 10 <= theirTime)
    }
}
