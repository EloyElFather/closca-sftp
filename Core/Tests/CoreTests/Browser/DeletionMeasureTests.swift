// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite(
    "Measures of deleting",
    .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil),
    .enabled(if: TemporarySSHD.isAvailable),
    .onOwnThreads
)
struct DeletionMeasureTests {
    @Test("Measures deleting ten thousand files on a near link")
    func measuresDeletingTenThousandFiles() throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let link = try SimulatedLink(target: server.port, roundTrip: 0.01, bytesPerSecond: 0, buffer: 4 * 1_024 * 1_024)
        defer { link.stop() }
        let folder = try Fixtures.folder("measure-delete")
        defer { try? FileManager.default.removeItem(at: folder) }
        let big = folder.appendingPathComponent("big")
        try FileManager.default.createDirectory(at: big, withIntermediateDirectories: false)
        for index in 0..<10_000 {
            FileManager.default.createFile(atPath: big.appendingPathComponent("f-\(index)").path, contents: nil)
        }
        let transport = try ProcessTransport(
            executableURL: server.sshProgram,
            arguments: ["-o", "BatchMode=yes", "-o", "HostKeyAlias=[127.0.0.1]:\(server.port)", "-p", String(link.port), "-s", "--", "127.0.0.1", "sftp"]
        )
        endIfStuck(transport.process, after: 600)
        let session = try SFTPSession(transport: transport)
        defer { session.close() }
        let source = RemoteDirectory(session: session)
        var walk = DeletionWalk(items: [(FilePath(absolute: Array(big.path.utf8))!, .directory)], in: FilePath(absolute: Array(folder.path.utf8))!)
        let stop = StopFlag()

        let start = DispatchTime.now().uptimeNanoseconds
        var rounds = 0
        while !walk.isFinished {
            try walk.advance(on: source, stop: stop)
            rounds += 1
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9

        print(String(format: "MEASURE deleting 10,000 files at 10 ms: %.2f s in %d rounds (%.2f ms a file)", seconds, rounds, seconds * 1000 / 10_000))
        #expect(walk.deleted == 10_001)
        #expect(walk.failures.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: big.path))
        #expect(seconds < 10)
    }
}
