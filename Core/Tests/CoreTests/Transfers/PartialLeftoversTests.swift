// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Partial files a copy left behind", .timeLimit(.minutes(1)), .onOwnThreads)
struct PartialLeftoversTests {
    private struct Folders {
        let local: URL
        let remote: URL

        init() throws {
            local = try Fixtures.folder("leftovers-local")
            remote = try Fixtures.folder("leftovers-remote")
        }

        func remove() {
            [local, remote].forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    // Copies until this many bytes are confirmed, then pauses, which leaves the partial or temporary file.
    private func pause(_ request: CopyRequest, at bytes: UInt64, on bench: SFTPServerBench) throws {
        let control = CopyControl()
        let result = copyOne(request, session: bench.session, limits: try bench.session.limits(), control: control) { event in
            if case .progress(_, let confirmed) = event, confirmed >= bytes {
                control.pause()
            }
        }
        #expect(result == .failure(.stopped))
    }

    @Test("Tells a marked partial file of a download for a file of the same size and date, and nothing else")
    func tellsADownloadPartial() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let source = folders.remote.appendingPathComponent("data.bin")
        try Data(Fixtures.randomBytes(8 << 20)).write(to: source)
        try Fixtures.setModified(source, 1_600_000_000)
        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 65_536, on: bench)
        let request = try CopyRequest.download("data.bin", from: folders.remote, to: folders.local)

        #expect(request.hasPartial(size: 8 << 20, modified: 1_600_000_000, on: bench.session))
        #expect(!request.hasPartial(size: (8 << 20) + 1, modified: 1_600_000_000, on: bench.session))
        #expect(!request.hasPartial(size: 8 << 20, modified: 1_600_000_001, on: bench.session))
        #expect(!request.hasPartial(size: nil, modified: 1_600_000_000, on: bench.session))
        #expect(!(try CopyRequest.download("other", from: folders.remote, to: folders.local)).hasPartial(size: 8 << 20, modified: 1_600_000_000, on: bench.session))
        #expect(removexattr(folders.local.appendingPathComponent("data.bin.part").path, ResumeRecord.attributeName, 0) == 0)
        #expect(!request.hasPartial(size: 8 << 20, modified: 1_600_000_000, on: bench.session))
    }

    @Test("Never takes the partial file of a download whose size the server did not say for one to go on from")
    func ignoresAPartialWithoutSize() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let partial = folders.local.appendingPathComponent("data.bin.part")
        try Data([1, 2, 3]).write(to: partial)
        let mark = ResumeRecord(size: UInt64.max, modified: 1_600_000_000, safe: 0).bytes
        #expect(setxattr(partial.path, ResumeRecord.attributeName, mark, mark.count, 0, 0) == 0)
        let request = try CopyRequest.download("data.bin", from: folders.remote, to: folders.local)

        #expect(!request.hasPartial(size: nil, modified: 1_600_000_000, on: bench.session))
    }

    @Test("Tells a marked partial file of a download under the name of a later attempt")
    func tellsALaterAttempt() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let source = folders.remote.appendingPathComponent("data.bin")
        try Data(Fixtures.randomBytes(8 << 20)).write(to: source)
        try Fixtures.setModified(source, 1_600_000_000)
        try Data([1, 2, 3]).write(to: folders.local.appendingPathComponent("data.bin.part"))
        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 65_536, on: bench)
        #expect(Fixtures.names(in: folders.local) == ["data.bin.1.part", "data.bin.part"])
        let request = try CopyRequest.download("data.bin", from: folders.remote, to: folders.local)

        #expect(request.hasPartial(size: 8 << 20, modified: 1_600_000_000, on: bench.session))

        request.removePartial(on: bench.session)

        #expect(Fixtures.names(in: folders.local) == ["data.bin.part"])
    }

    @Test("Never takes a link with the name of a partial file for one")
    func ignoresALinkedPartial() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let source = folders.remote.appendingPathComponent("data.bin")
        try Data(Fixtures.randomBytes(8 << 20)).write(to: source)
        try Fixtures.setModified(source, 1_600_000_000)
        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 65_536, on: bench)
        let partial = folders.local.appendingPathComponent("data.bin.part")
        let moved = folders.local.appendingPathComponent("elsewhere")
        try FileManager.default.moveItem(at: partial, to: moved)
        try FileManager.default.createSymbolicLink(atPath: partial.path, withDestinationPath: "elsewhere")
        let request = try CopyRequest.download("data.bin", from: folders.remote, to: folders.local)

        #expect(!request.hasPartial(size: 8 << 20, modified: 1_600_000_000, on: bench.session))
        request.removePartial(on: bench.session)
        #expect(Fixtures.names(in: folders.local) == ["data.bin.part", "elsewhere"])
    }

    @Test("Removes the partial file of a download that is ours, and never one that is not")
    func removesADownloadPartial() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data(Fixtures.randomBytes(8 << 20)).write(to: folders.remote.appendingPathComponent("data.bin"))
        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 65_536, on: bench)
        try Data([1, 2, 3]).write(to: folders.local.appendingPathComponent("other.part"))

        (try CopyRequest.download("data.bin", from: folders.remote, to: folders.local)).removePartial(on: bench.session)
        (try CopyRequest.download("other", from: folders.remote, to: folders.local)).removePartial(on: bench.session)

        #expect(Fixtures.names(in: folders.local) == ["other.part"])
    }

    @Test("Tells the temporary file an upload left on the server, and not one of another file or of a changed original")
    func tellsAnUploadTemporary() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data(Fixtures.randomBytes(8 << 20)).write(to: folders.local.appendingPathComponent("data.bin"))
        try Data(Fixtures.randomBytes(100)).write(to: folders.local.appendingPathComponent("other"))
        try pause(try .upload("data.bin", from: folders.local, to: folders.remote), at: 65_536, on: bench)
        let request = try CopyRequest.upload("data.bin", from: folders.local, to: folders.remote)

        #expect(request.hasPartial(size: nil, modified: nil, on: bench.session))
        #expect(!(try CopyRequest.upload("other", from: folders.local, to: folders.remote)).hasPartial(size: nil, modified: nil, on: bench.session))
        #expect(!(try CopyRequest.upload("data.bin", from: folders.local, to: folders.remote, as: "renamed")).hasPartial(size: nil, modified: nil, on: bench.session))
        try Fixtures.appendBytes(1, to: folders.local.appendingPathComponent("data.bin"))
        #expect(!request.hasPartial(size: nil, modified: nil, on: bench.session))
    }

    @Test("Removes the temporary file an upload left on the server, and never a link with its name")
    func removesAnUploadTemporary() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data(Fixtures.randomBytes(8 << 20)).write(to: folders.local.appendingPathComponent("data.bin"))
        try Data(Fixtures.randomBytes(100)).write(to: folders.local.appendingPathComponent("linked"))
        try pause(try .upload("data.bin", from: folders.local, to: folders.remote), at: 65_536, on: bench)
        #expect(Fixtures.names(in: folders.remote).count == 1)
        let linked = try CopyRequest.upload("linked", from: folders.local, to: folders.remote)
        var info = stat()
        #expect(lstat(folders.local.appendingPathComponent("linked").path, &info) == 0)
        let temporary = PartialName.remote(for: Fixtures.name("linked"), marker: FileUpload.marker(of: info))
        try Data([7]).write(to: folders.remote.appendingPathComponent("kept"))
        try FileManager.default.createSymbolicLink(
            atPath: folders.remote.appendingPathComponent(String(decoding: temporary.bytes, as: UTF8.self)).path, withDestinationPath: "kept"
        )

        (try CopyRequest.upload("data.bin", from: folders.local, to: folders.remote)).removePartial(on: bench.session)
        linked.removePartial(on: bench.session)

        #expect(Fixtures.names(in: folders.remote) == [String(decoding: temporary.bytes, as: UTF8.self), "kept"].sorted())
        #expect(!linked.hasPartial(size: nil, modified: nil, on: bench.session))
    }
}
