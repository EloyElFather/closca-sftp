// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Copying a file with the real sftp-server", .timeLimit(.minutes(2)), .onOwnThreads)
struct FileCopyTests {
    private struct Folders {
        let remote: URL
        let local: URL

        init() throws {
            remote = try Fixtures.folder("copy-remote")
            local = try Fixtures.folder("copy-local")
        }

        func remove() {
            try? FileManager.default.removeItem(at: remote)
            try? FileManager.default.removeItem(at: local)
        }
    }

    // The temporary files a copy leaves on the server for a file: hidden, with the file's name and .part.
    private func temporaries(of name: String, in folder: URL) -> [String] {
        Fixtures.names(in: folder).filter { $0.hasPrefix(".\(name).") && $0.hasSuffix(".part") }
    }

    private func record(of url: URL) -> ResumeRecord? {
        Fixtures.extendedAttribute(ResumeRecord.attributeName, of: url).flatMap(ResumeRecord.init(bytes:))
    }

    // MARK: Downloading

    @Test("Downloads a file the same, byte for byte, with its date, its permissions cut by the umask and the quarantine mark")
    func downloadsAFile() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(10 << 20)
        let source = folders.remote.appendingPathComponent("data.bin")
        try Data(data).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: source.path)
        try Fixtures.setModified(source, 1_600_000_000)

        let outcome = try copyOne(.download("data.bin", from: folders.remote, to: folders.local), session: bench.session, limits: bench.session.limits()).get()

        let destination = folders.local.appendingPathComponent("data.bin")
        #expect(try Data(contentsOf: destination) == Data(data))
        #expect(Fixtures.permissions(destination) == (try Fixtures.createdPermissions(0o777)))
        #expect(Fixtures.modified(destination) == 1_600_000_000)
        let quarantine = Fixtures.extendedAttribute("com.apple.quarantine", of: destination).map { String(decoding: $0, as: UTF8.self) }
        #expect(quarantine?.hasPrefix("0081;") == true)
        #expect(record(of: destination) == nil)
        #expect(outcome == CopyOutcome(
            bytes: 10 << 20, placed: Fixtures.identity(destination), wroteInPlace: false, withoutAtomicReplace: false, grew: false,
            remote: outcome.remote, quarantined: true
        ))
        #expect(Fixtures.names(in: folders.local) == ["data.bin"])
    }

    @Test("Keeps the partial file readable only by its owner, and marked as ours, while it downloads")
    func keepsThePartialFilePrivate() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data(Fixtures.randomBytes(4 << 20)).write(to: folders.remote.appendingPathComponent("data.bin"))
        let partial = folders.local.appendingPathComponent("data.bin.part")
        var seen: (permissions: UInt32?, record: ResumeRecord?)?

        let result = copyOne(try .download("data.bin", from: folders.remote, to: folders.local), session: bench.session) { event in
            if case .progress = event, seen == nil {
                seen = (Fixtures.permissions(partial), record(of: partial))
            }
        }

        #expect(throws: Never.self) { try result.get() }
        #expect(seen?.permissions == 0o600)
        #expect(seen?.record?.size == 4 << 20)
    }

    @Test("Leaves a file at the destination alone unless it is the one chosen to be replaced, and keeps its permissions")
    func keepsTheDestination() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(100_000)
        try Data(data).write(to: folders.remote.appendingPathComponent("data.bin"))
        let destination = folders.local.appendingPathComponent("data.bin")
        try Data("old".utf8).write(to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: destination.path)
        let before = bench.recorder.sent.count

        let refused = copyOne(try .download("data.bin", from: folders.remote, to: folders.local), session: bench.session)
        let changed = copyOne(
            try .download("data.bin", from: folders.remote, to: folders.local, replacing: .local(LocalIdentity(device: 1, inode: 1))),
            session: bench.session
        )
        #expect(refused == .failure(.destinationExists))
        #expect(changed == .failure(.destinationChanged))
        #expect(bench.readBytes(after: before) == 0)
        #expect(try Data(contentsOf: destination) == Data("old".utf8))
        #expect(Fixtures.names(in: folders.local) == ["data.bin"])

        let identity = try #require(Fixtures.identity(destination))
        let replaced = copyOne(try .download("data.bin", from: folders.remote, to: folders.local, replacing: .local(identity)), session: bench.session)

        #expect(throws: Never.self) { try replaced.get() }
        #expect(try Data(contentsOf: destination) == Data(data))
        #expect(Fixtures.permissions(destination) == 0o640)
        #expect(Fixtures.names(in: folders.local) == ["data.bin"])
    }

    @Test("Never replaces a folder or a symbolic link at the destination")
    func neverReplacesAFolderOrALink() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data("new".utf8).write(to: folders.remote.appendingPathComponent("data.bin"))
        try Data("new".utf8).write(to: folders.remote.appendingPathComponent("link"))
        let folder = folders.local.appendingPathComponent("data.bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let target = folders.local.appendingPathComponent("target")
        try Data("target".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: folders.local.appendingPathComponent("link").path, withDestinationPath: "target")

        #expect(copyOne(try .download("data.bin", from: folders.remote, to: folders.local), session: bench.session) == .failure(.destinationIsFolder))
        #expect(copyOne(
            try .download("data.bin", from: folders.remote, to: folders.local, replacing: .local(Fixtures.identity(folder)!)),
            session: bench.session
        ) == .failure(.destinationIsFolder))
        #expect(copyOne(
            try .download("link", from: folders.remote, to: folders.local, replacing: .local(Fixtures.identity(folders.local.appendingPathComponent("link"))!)),
            session: bench.session
        ) == .failure(.destinationIsLink))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folders.local.appendingPathComponent("link").path) == "target")
        #expect(try Data(contentsOf: target) == Data("target".utf8))
        #expect(Fixtures.names(in: folders.local) == ["data.bin", "link", "target"])
    }

    @Test("Never opens on the server what is not a regular file, so the server keeps answering")
    func neverOpensANamedPipe() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        #expect(mkfifo(folders.remote.appendingPathComponent("pipe").path, 0o644) == 0)

        let result = copyOne(try .download("pipe", from: folders.remote, to: folders.local), session: bench.session)

        #expect(result == .failure(.notRegularFile))
        #expect(!bench.recorder.sent.contains { $0.first == 3 })
        let answered = Latch<Bool>()
        let session = bench.session
        Thread.detachNewThread {
            answered.set((try? session.attributes(of: Array("/".utf8))) != nil)
        }
        #expect(answered.wait(until: Date().addingTimeInterval(5)) == true)
        #expect(Fixtures.names(in: folders.local).isEmpty)
    }

    @Test("Downloads a file that grows with the size it had at the start, and says so")
    func downloadsAFileThatGrows() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(10 << 20)
        let source = folders.remote.appendingPathComponent("log")
        try Data(data).write(to: source)
        var appended = false

        let result = copyOne(try .download("log", from: folders.remote, to: folders.local), session: bench.session) { event in
            if case .progress = event, !appended {
                appended = true
                try? Fixtures.appendBytes(1 << 20, to: source)
            }
        }

        #expect(try result.get().grew)
        #expect(try Data(contentsOf: folders.local.appendingPathComponent("log")) == Data(data))
    }

    @Test("Fails a file that shrinks while it downloads, and keeps the partial file")
    func failsAFileThatShrinks() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let source = folders.remote.appendingPathComponent("log")
        try Data(Fixtures.randomBytes(10 << 20)).write(to: source)
        var cut = false

        let result = copyOne(try .download("log", from: folders.remote, to: folders.local), session: bench.session) { event in
            if case .progress = event, !cut {
                cut = true
                truncate(source.path, 1 << 20)
            }
        }

        #expect(result == .failure(.sourceShrank))
        #expect(Fixtures.names(in: folders.local) == ["log.part"])
        #expect(record(of: folders.local.appendingPathComponent("log.part")) != nil)
    }

    @Test("Refuses a download that does not fit on the disk before making the partial file")
    func refusesWhatDoesNotFit() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let image = folders.local.appendingPathComponent("small.dmg").path
        let mountPoint = folders.local.appendingPathComponent("small")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        #expect(Self.hdiutil(["create", "-size", "5m", "-fs", "HFS+", "-volname", "small", "-quiet", image]))
        #expect(Self.hdiutil(["attach", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mountPoint.path, "-quiet", image]))
        defer { _ = Self.hdiutil(["detach", mountPoint.path, "-force", "-quiet"]) }
        let bench = try SFTPServerBench()
        try Data(Fixtures.randomBytes(8 << 20)).write(to: folders.remote.appendingPathComponent("big"))
        let before = Fixtures.names(in: mountPoint)

        let result = copyOne(try .download("big", from: folders.remote, to: mountPoint), session: bench.session)

        #expect(result == .failure(.noSpace))
        #expect(Fixtures.names(in: mountPoint) == before)
        #expect(bench.recorder.reads.isEmpty)
    }

    @Test("Resumes a paused download from its safe point, asks for less than the whole file, and ends the same")
    func resumesADownload() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(20 << 20)
        let source = folders.remote.appendingPathComponent("data.bin")
        try Data(data).write(to: source)
        try Fixtures.setModified(source, 1_600_000_000)

        let partial = folders.local.appendingPathComponent("data.bin.part")
        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 10 << 20, on: bench)
        let mark = try #require(record(of: partial))
        #expect(mark.size == 20 << 20)
        #expect(mark.modified == 1_600_000_000)
        #expect(mark.safe > 0 && mark.safe <= 20 << 20)
        #expect(Fixtures.permissions(partial) == 0o600)
        let before = bench.recorder.sent.count

        let resumed = copyOne(try .download("data.bin", from: folders.remote, to: folders.local, resume: true), session: bench.session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(try Data(contentsOf: folders.local.appendingPathComponent("data.bin")) == Data(data))
        #expect(bench.readBytes(after: before) < 20 << 20)
        #expect(bench.readBytes(after: before) <= (20 << 20) - Int(mark.safe) + 65_536 + 1)
        #expect(Fixtures.names(in: folders.local) == ["data.bin"])
    }

    @Test("Starts a download over when the original changed or the partial file does not match it")
    func startsOverWhenThePartialFileIsNotValid() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(20 << 20)
        let source = folders.remote.appendingPathComponent("data.bin")
        try Data(data).write(to: source)
        try Fixtures.setModified(source, 1_600_000_000)
        let partial = folders.local.appendingPathComponent("data.bin.part")
        let destination = folders.local.appendingPathComponent("data.bin")

        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 10 << 20, on: bench)
        try Fixtures.setModified(source, 1_600_000_100)
        var before = bench.recorder.sent.count
        #expect(throws: Never.self) {
            try copyOne(try .download("data.bin", from: folders.remote, to: folders.local, resume: true), session: bench.session).get()
        }
        #expect(bench.readBytes(after: before) >= 20 << 20)
        #expect(try Data(contentsOf: destination) == Data(data))

        try FileManager.default.removeItem(at: destination)
        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 10 << 20, on: bench)
        let safe = Int(try #require(record(of: partial)).safe)
        let handle = try FileHandle(forUpdating: partial)
        try handle.seek(toOffset: UInt64(safe - 100))
        try handle.write(contentsOf: Data([data[safe - 100] ^ 0xFF]))
        try handle.close()
        before = bench.recorder.sent.count
        #expect(throws: Never.self) {
            try copyOne(try .download("data.bin", from: folders.remote, to: folders.local, resume: true), session: bench.session).get()
        }
        #expect(bench.readBytes(after: before) >= 20 << 20)
        #expect(try Data(contentsOf: destination) == Data(data))

        try FileManager.default.removeItem(at: destination)
        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 10 << 20, on: bench)
        try Fixtures.appendBytes(10, to: source)
        try Fixtures.setModified(source, 1_600_000_100)
        before = bench.recorder.sent.count
        #expect(throws: Never.self) {
            try copyOne(try .download("data.bin", from: folders.remote, to: folders.local, resume: true), session: bench.session).get()
        }
        #expect(bench.readBytes(after: before) >= 20 << 20)
        #expect(try Data(contentsOf: destination) == Data(data + Array(repeating: 0x41, count: 10)))

        try FileManager.default.removeItem(at: destination)
        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 10 << 20, on: bench)
        before = bench.recorder.sent.count
        #expect(throws: Never.self) {
            try copyOne(try .download("data.bin", from: folders.remote, to: folders.local), session: bench.session).get()
        }
        #expect(bench.readBytes(after: before) >= 20 << 20)
        #expect(Fixtures.names(in: folders.local) == ["data.bin"])
    }

    @Test("Goes on from a partial file someone made longer, and ends the same")
    func resumesFromALongerPartialFile() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(20 << 20)
        try Data(data).write(to: folders.remote.appendingPathComponent("data.bin"))

        try pause(try .download("data.bin", from: folders.remote, to: folders.local), at: 10 << 20, on: bench)
        let partial = folders.local.appendingPathComponent("data.bin.part")
        let safe = try #require(record(of: partial)).safe
        let handle = try FileHandle(forUpdating: partial)
        try handle.truncate(atOffset: 30 << 20)
        try handle.close()
        let before = bench.recorder.sent.count

        let resumed = copyOne(try .download("data.bin", from: folders.remote, to: folders.local, resume: true), session: bench.session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(bench.readBytes(after: before) <= (20 << 20) - Int(safe) + 65_536 + 1)
        #expect(try Data(contentsOf: folders.local.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Marks how far a long download is safe as it goes, not only when it stops")
    func marksASafePointAsItGoes() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data(Fixtures.randomBytes(70 << 20)).write(to: folders.remote.appendingPathComponent("long"))
        let partial = folders.local.appendingPathComponent("long.part")
        var safe: UInt64?

        let result = copyOne(try .download("long", from: folders.remote, to: folders.local), session: bench.session, limits: try bench.session.limits()) { event in
            if case .progress(_, let confirmed) = event, confirmed >= 69 << 20, safe == nil {
                safe = record(of: partial)?.safe
            }
        }

        #expect(throws: Never.self) { try result.get() }
        #expect(safe.map { $0 >= 64 << 20 } == true)
    }

    @Test("Never lets two downloads whose names this Mac takes as one share a partial file or replace each other")
    func neverSharesAPartialFile() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let first = Fixtures.randomBytes(2 << 20)
        let second = Fixtures.randomBytes(2 << 20)
        try Data(first).write(to: folders.remote.appendingPathComponent("a.jpg"))
        try Data(second).write(to: folders.remote.appendingPathComponent("b.jpg"))
        let requests = [
            try CopyRequest.download("a.jpg", from: folders.remote, to: folders.local, as: "Foto.jpg"),
            try CopyRequest.download("b.jpg", from: folders.remote, to: folders.local, as: "foto.jpg"),
        ]
        var index = 0
        var results: [UInt64: Result<CopyOutcome, CopyError>] = [:]

        CopyRunner(session: bench.session, limits: .standard).run(next: {
            guard index < requests.count else {
                return nil
            }
            defer { index += 1 }
            return (request: requests[index], tag: UInt64(index))
        }, control: CopyControl()) { event in
            if case .finished(let tag, let result) = event {
                results[tag] = result
            }
        }

        let placed = try #require(results.first { (try? $0.value.get()) != nil })
        #expect(results.count == 2)
        #expect(results[1 - placed.key] == .failure(.destinationExists))
        let names = Fixtures.names(in: folders.local)
        #expect(names.count == 1)
        #expect(try Data(contentsOf: folders.local.appendingPathComponent(names[0])) == Data(placed.key == 0 ? first : second))
    }

    @Test("Never replaces what appears at the destination of a download, and removes its partial file")
    func neverReplacesWhatAppearsAtADownload() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data(Fixtures.randomBytes(4 << 20)).write(to: folders.remote.appendingPathComponent("data.bin"))
        let destination = folders.local.appendingPathComponent("data.bin")
        var made = false

        let file = copyOne(try .download("data.bin", from: folders.remote, to: folders.local), session: bench.session) { event in
            if case .progress = event, !made {
                made = true
                try? Data("other".utf8).write(to: destination)
            }
        }
        #expect(file == .failure(.destinationExists))
        #expect(try Data(contentsOf: destination) == Data("other".utf8))
        #expect(Fixtures.names(in: folders.local) == ["data.bin"])

        try FileManager.default.removeItem(at: destination)
        made = false
        let folder = copyOne(try .download("data.bin", from: folders.remote, to: folders.local), session: bench.session) { event in
            if case .progress = event, !made {
                made = true
                try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            }
        }
        #expect(folder == .failure(.destinationIsFolder))
        #expect(Fixtures.names(in: folders.local) == ["data.bin"])
    }

    @Test("Does not replace a file that changed after the person chose to replace it")
    func refusesToReplaceAFileThatChanged() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data(Fixtures.randomBytes(4 << 20)).write(to: folders.remote.appendingPathComponent("data.bin"))
        let destination = folders.local.appendingPathComponent("data.bin")
        try Data("old".utf8).write(to: destination)
        let identity = try #require(Fixtures.identity(destination))
        var changed = false

        let result = copyOne(try .download("data.bin", from: folders.remote, to: folders.local, replacing: .local(identity)), session: bench.session) { event in
            if case .progress = event, !changed {
                changed = true
                try? FileManager.default.removeItem(at: destination)
                try? Data("changed".utf8).write(to: destination)
            }
        }

        #expect(result == .failure(.destinationChanged))
        #expect(try Data(contentsOf: destination) == Data("changed".utf8))
        #expect(Fixtures.names(in: folders.local) == ["data.bin"])
    }

    @Test("Never touches a .part file that is not ours, and uses another name")
    func leavesAForeignPartialFileAlone() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(1 << 20)
        try Data(data).write(to: folders.remote.appendingPathComponent("data.bin"))
        let foreign = folders.local.appendingPathComponent("data.bin.part")
        try Data("mine".utf8).write(to: foreign)
        var during: [String] = []

        let result = copyOne(try .download("data.bin", from: folders.remote, to: folders.local, resume: true), session: bench.session) { event in
            if case .progress = event, during.isEmpty {
                during = Fixtures.names(in: folders.local)
            }
        }

        #expect(throws: Never.self) { try result.get() }
        #expect(during == ["data.bin.1.part", "data.bin.part"])
        #expect(try Data(contentsOf: foreign) == Data("mine".utf8))
        #expect(try Data(contentsOf: folders.local.appendingPathComponent("data.bin")) == Data(data))
        #expect(Fixtures.names(in: folders.local) == ["data.bin", "data.bin.part"])
    }

    @Test("Places a private download readable only by its owner, whatever the permissions of the original or of the file it replaces")
    func placesAPrivateDownload() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(100_000)
        let source = folders.remote.appendingPathComponent("run.sh")
        try Data(data).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
        let replaced = folders.local.appendingPathComponent("replaced.sh")
        try Data("old".utf8).write(to: replaced)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: replaced.path)
        var fresh = try CopyRequest.download("run.sh", from: folders.remote, to: folders.local)
        fresh.privateCopy = true
        var replacing = try CopyRequest.download(
            "run.sh", from: folders.remote, to: folders.local, as: "replaced.sh", replacing: .local(try #require(Fixtures.identity(replaced)))
        )
        replacing.privateCopy = true

        let first = copyOne(fresh, session: bench.session)
        let second = copyOne(replacing, session: bench.session)
        let plain = copyOne(try .download("run.sh", from: folders.remote, to: folders.local, as: "plain.sh"), session: bench.session)

        #expect(throws: Never.self) { try first.get() }
        #expect(throws: Never.self) { try second.get() }
        #expect(throws: Never.self) { try plain.get() }
        #expect(Fixtures.permissions(folders.local.appendingPathComponent("run.sh")) == 0o600)
        #expect(Fixtures.permissions(replaced) == 0o600)
        #expect(try Data(contentsOf: replaced) == Data(data))
        #expect(Fixtures.permissions(folders.local.appendingPathComponent("plain.sh")) == (try Fixtures.createdPermissions(0o755)))
    }

    @Test("Tells the size, the date and the permissions the server gave for the original once it was open")
    func tellsWhatTheServerSaidOfADownload() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let source = folders.remote.appendingPathComponent("index.html")
        try Data(Fixtures.randomBytes(100_000)).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: source.path)
        try Fixtures.setModified(source, 1_600_000_000)

        let outcome = try copyOne(try .download("index.html", from: folders.remote, to: folders.local), session: bench.session).get()

        #expect(outcome.remote?.size == 100_000)
        #expect(outcome.remote?.times?.modified == 1_600_000_000)
        #expect(outcome.remote?.permissions == 0o100640)
        #expect(outcome.quarantined)
    }

    @Test("Says when the quarantine could not be set on a download, which still ends in place")
    func saysWhenTheQuarantineWasNotSet() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(100_000)
        try Data(data).write(to: folders.remote.appendingPathComponent("data.bin"))
        let partial = folders.local.appendingPathComponent("data.bin.part")
        var lockedOut = false

        let outcome = try copyOne(try .download("data.bin", from: folders.remote, to: folders.local), session: bench.session) { event in
            if case .progress(_, let confirmed) = event, confirmed == UInt64(data.count), !lockedOut {
                lockedOut = chmod(partial.path, 0o400) == 0
            }
        }.get()

        let destination = folders.local.appendingPathComponent("data.bin")
        #expect(lockedOut)
        #expect(!outcome.quarantined)
        #expect(Fixtures.extendedAttribute("com.apple.quarantine", of: destination) == nil)
        #expect(try Data(contentsOf: destination) == Data(data))
    }

    // MARK: Uploading

    @Test("Uploads a file the same, with its date, its permissions cut by the server's umask, and a private temporary file")
    func uploadsAFile() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench(umask: "027")
        let data = Fixtures.randomBytes(10 << 20)
        let source = folders.local.appendingPathComponent("data.bin")
        try Data(data).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: source.path)
        try Fixtures.setModified(source, 1_600_000_000)
        var during: (names: [String], permissions: UInt32?)?

        let result = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote), session: bench.session) { event in
            if case .progress = event, during == nil {
                let names = temporaries(of: "data.bin", in: folders.remote)
                during = (names, names.first.flatMap { Fixtures.permissions(folders.remote.appendingPathComponent($0)) })
            }
        }

        let destination = folders.remote.appendingPathComponent("data.bin")
        #expect(try result.get() == CopyOutcome(
            bytes: 10 << 20, placed: nil, wroteInPlace: false, withoutAtomicReplace: false, grew: false,
            remote: try result.get().remote, quarantined: false
        ))
        #expect(try Data(contentsOf: destination) == Data(data))
        #expect(Fixtures.permissions(destination) == 0o750)
        #expect(Fixtures.modified(destination) == 1_600_000_000)
        #expect(during?.names.count == 1)
        #expect(during?.permissions == 0o600)
        #expect(Fixtures.names(in: folders.remote) == ["data.bin"])
    }

    @Test("Replaces a file on the server in one step, keeping its permissions, and leaves the old one whole if cut")
    func replacesAFileOnTheServer() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let data = Fixtures.randomBytes(10 << 20)
        try Data(data).write(to: folders.local.appendingPathComponent("data.bin"))
        let destination = folders.remote.appendingPathComponent("data.bin")
        try Data("old".utf8).write(to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: destination.path)

        let cutBench = try SFTPServerBench()
        let cut = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, replacing: .remote), session: cutBench.session) { event in
            if case .progress = event {
                cutBench.kill()
            }
        }
        guard case .failure(.remote) = cut else {
            Issue.record("A cut upload ended with \(cut)")
            return
        }
        #expect(try Data(contentsOf: destination) == Data("old".utf8))

        let bench = try SFTPServerBench()
        #expect(throws: Never.self) {
            try copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, replacing: .remote), session: bench.session).get()
        }
        #expect(try Data(contentsOf: destination) == Data(data))
        #expect(Fixtures.permissions(destination) == 0o640)
    }

    @Test("Gives a new file the permissions asked for, whatever the original's, with no request more")
    func givesANewFileItsPermissions() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        for name in ["plain.txt", "asked.txt"] {
            let source = folders.local.appendingPathComponent(name)
            try Data(Fixtures.randomBytes(100_000)).write(to: source)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        }
        var asked = try CopyRequest.upload("asked.txt", from: folders.local, to: folders.remote)
        asked.newFilePermissions = 0o4644

        let start = bench.recorder.sent.count
        let plain = copyOne(try .upload("plain.txt", from: folders.local, to: folders.remote), session: bench.session)
        let middle = bench.recorder.sent.count
        let given = copyOne(asked, session: bench.session)
        let end = bench.recorder.sent.count

        #expect(throws: Never.self) { try plain.get() }
        #expect(throws: Never.self) { try given.get() }
        #expect(Fixtures.permissions(folders.remote.appendingPathComponent("plain.txt")) == 0o600)
        #expect(Fixtures.permissions(folders.remote.appendingPathComponent("asked.txt")) == 0o644)
        #expect(end - middle == middle - start)
    }

    @Test("Tells the size and the date the server gave for the file it wrote")
    func tellsWhatTheServerSaidOfAnUpload() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let source = folders.local.appendingPathComponent("data.bin")
        try Data(Fixtures.randomBytes(100_000)).write(to: source)
        try Fixtures.setModified(source, 1_600_000_000)

        let outcome = try copyOne(try .upload("data.bin", from: folders.local, to: folders.remote), session: bench.session).get()

        #expect(outcome.remote?.size == 100_000)
        #expect(outcome.remote?.times?.modified == 1_600_000_000)
        #expect(!outcome.quarantined)
    }

    @Test("Never replaces what appears at the destination during an upload, and removes its temporary file")
    func neverReplacesWhatAppears() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data(Fixtures.randomBytes(4 << 20)).write(to: folders.local.appendingPathComponent("data.bin"))
        let destination = folders.remote.appendingPathComponent("data.bin")
        var made = false

        let result = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote), session: bench.session) { event in
            if case .progress = event, !made {
                made = true
                try? Data("other".utf8).write(to: destination)
            }
        }

        #expect(result == .failure(.destinationExists))
        #expect(try Data(contentsOf: destination) == Data("other".utf8))
        #expect(Fixtures.names(in: folders.remote) == ["data.bin"])

        try FileManager.default.removeItem(at: destination)
        made = false
        let folder = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote), session: bench.session) { event in
            if case .progress = event, !made {
                made = true
                try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            }
        }
        #expect(folder == .failure(.destinationIsFolder))
        #expect(Fixtures.names(in: folders.remote) == ["data.bin"])
    }

    @Test("Never replaces a symbolic link or a folder on the server")
    func neverReplacesALinkOnTheServer() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data("new".utf8).write(to: folders.local.appendingPathComponent("data.bin"))
        try Data("new".utf8).write(to: folders.local.appendingPathComponent("folder"))
        try Data("new".utf8).write(to: folders.local.appendingPathComponent("plain"))
        try Data("plain".utf8).write(to: folders.remote.appendingPathComponent("plain"))
        let target = folders.remote.appendingPathComponent("target")
        try Data("target".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: folders.remote.appendingPathComponent("data.bin").path, withDestinationPath: "target")
        try FileManager.default.createDirectory(at: folders.remote.appendingPathComponent("folder"), withIntermediateDirectories: false)

        let link = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, replacing: .remote), session: bench.session)
        let folder = copyOne(try .upload("folder", from: folders.local, to: folders.remote, replacing: .remote), session: bench.session)
        let plain = copyOne(try .upload("plain", from: folders.local, to: folders.remote), session: bench.session)

        #expect(link == .failure(.destinationIsLink))
        #expect(folder == .failure(.destinationIsFolder))
        #expect(plain == .failure(.destinationExists))
        #expect(try Data(contentsOf: folders.remote.appendingPathComponent("plain")) == Data("plain".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folders.remote.appendingPathComponent("data.bin").path) == "target")
        #expect(try Data(contentsOf: target) == Data("target".utf8))
        #expect(Fixtures.names(in: folders.remote) == ["data.bin", "folder", "plain", "target"])
    }

    @Test("Copies an empty file both ways without a single read or write")
    func copiesAnEmptyFile() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        try Data().write(to: folders.remote.appendingPathComponent(".gitkeep"))
        try Data().write(to: folders.local.appendingPathComponent("__init__.py"))

        let down = copyOne(try .download(".gitkeep", from: folders.remote, to: folders.local), session: bench.session)
        let up = copyOne(try .upload("__init__.py", from: folders.local, to: folders.remote), session: bench.session)

        #expect(try down.get().bytes == 0)
        #expect(try up.get().bytes == 0)
        #expect(try Data(contentsOf: folders.local.appendingPathComponent(".gitkeep")).isEmpty)
        #expect(try Data(contentsOf: folders.remote.appendingPathComponent("__init__.py")).isEmpty)
        #expect(bench.recorder.reads.isEmpty)
        #expect(bench.recorder.writes.isEmpty)
    }

    @Test("Fails an upload whose original changes while it is read, and leaves the destination as it was")
    func failsWhenTheOriginalChanges() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let source = folders.local.appendingPathComponent("app.log")
        try Data(Fixtures.randomBytes(4 << 20)).write(to: source)
        var written = false

        let result = copyOne(try .upload("app.log", from: folders.local, to: folders.remote), session: bench.session) { event in
            if case .progress = event, !written {
                written = true
                try? Fixtures.appendBytes(10, to: source)
            }
        }

        #expect(result == .failure(.sourceChanged))
        #expect(Fixtures.names(in: folders.remote).isEmpty)

        written = false
        let overwritten = copyOne(try .upload("app.log", from: folders.local, to: folders.remote), session: bench.session) { event in
            if case .progress = event, !written {
                written = true
                if let handle = try? FileHandle(forUpdating: source) {
                    try? handle.write(contentsOf: Data([0]))
                    try? handle.close()
                }
            }
        }
        #expect(overwritten == .failure(.sourceChanged))
        #expect(Fixtures.names(in: folders.remote).isEmpty)
    }

    @Test("Gives the partial and temporary files of a name of 251 bytes a short name, and the copy the whole one")
    func shortensTheNamesOfLongFiles() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let long = String(repeating: "n", count: 247) + ".txt"
        let data = Fixtures.randomBytes(1 << 20)
        try Data(data).write(to: folders.remote.appendingPathComponent(long))
        try Data(data).write(to: folders.local.appendingPathComponent(long))
        var downloading: [String] = []
        var uploading: [String] = []

        let down = copyOne(try .download(long, from: folders.remote, to: folders.local, as: "copy-" + long.dropFirst(5)), session: bench.session) { event in
            if case .progress = event, downloading.isEmpty {
                downloading = Fixtures.names(in: folders.local)
            }
        }
        let up = copyOne(try .upload(long, from: folders.local, to: folders.remote, as: "copy-" + long.dropFirst(5)), session: bench.session) { event in
            if case .progress = event, uploading.isEmpty {
                uploading = Fixtures.names(in: folders.remote)
            }
        }

        let copy = "copy-" + long.dropFirst(5)
        #expect(throws: Never.self) { try down.get() }
        #expect(throws: Never.self) { try up.get() }
        #expect(downloading.contains { $0.hasPrefix(".sftp-") && $0.hasSuffix(".part") })
        #expect(uploading.contains { $0.hasPrefix(".sftp-") && $0.hasSuffix(".part") })
        #expect(try Data(contentsOf: folders.local.appendingPathComponent(copy)) == Data(data))
        #expect(try Data(contentsOf: folders.remote.appendingPathComponent(copy)) == Data(data))
        #expect(Fixtures.names(in: folders.local) == [copy, long].sorted())
        #expect(Fixtures.names(in: folders.remote) == [copy, long].sorted())
    }

    @Test("Resumes a paused upload checking only the last 64 KiB, and ends the same with the server's permissions")
    func resumesAPausedUpload() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench(umask: "027")
        let data = Fixtures.randomBytes(20 << 20)
        let source = folders.local.appendingPathComponent("data.bin")
        try Data(data).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: source.path)

        try pause(try .upload("data.bin", from: folders.local, to: folders.remote), at: 10 << 20, on: bench)
        let temporary = try #require(temporaries(of: "data.bin", in: folders.remote).first)
        #expect(Fixtures.permissions(folders.remote.appendingPathComponent(temporary)) == 0o600)
        // Its size from stat, not by reading it: reading it would change its date of access, which marks it as paused.
        let paused = Int(try #require(try FileManager.default.attributesOfItem(atPath: folders.remote.appendingPathComponent(temporary).path)[.size] as? UInt64))
        let before = bench.recorder.sent.count

        let resumed = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, resume: true), session: bench.session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(bench.readBytes(after: before) <= 65_536)
        #expect(bench.writtenBytes(after: before) == (20 << 20) - (paused - (4 << 20)))
        let destination = folders.remote.appendingPathComponent("data.bin")
        #expect(try Data(contentsOf: destination) == Data(data))
        #expect(Fixtures.permissions(destination) == 0o750)
        #expect(Fixtures.names(in: folders.remote) == ["data.bin"])
    }

    @Test("Resumes an upload cut short by reading back what was sent, from the first byte")
    func resumesACutUpload() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let data = Fixtures.randomBytes(20 << 20)
        try Data(data).write(to: folders.local.appendingPathComponent("data.bin"))

        try cut(try .upload("data.bin", from: folders.local, to: folders.remote), at: 10 << 20)
        let temporary = folders.remote.appendingPathComponent(try #require(temporaries(of: "data.bin", in: folders.remote).first))
        let sent = try Data(contentsOf: temporary).count
        let bench = try SFTPServerBench()

        let resumed = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, resume: true), session: bench.session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(bench.recorder.reads.map(\.offset).min() == 0)
        #expect(bench.readBytes() >= sent)
        #expect(bench.writtenBytes() <= (20 << 20) - sent)
        #expect(try Data(contentsOf: folders.remote.appendingPathComponent("data.bin")) == Data(data))
        #expect(Fixtures.names(in: folders.remote) == ["data.bin"])
    }

    @Test("Still knows a paused upload when something reads its temporary file, as an indexer does, and checks only its end")
    func knowsAPausedUploadThatWasRead() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(20 << 20)
        try Data(data).write(to: folders.local.appendingPathComponent("data.bin"))

        try pause(try .upload("data.bin", from: folders.local, to: folders.remote), at: 10 << 20, on: bench)
        let temporary = folders.remote.appendingPathComponent(try #require(temporaries(of: "data.bin", in: folders.remote).first))
        var info = stat()
        #expect(lstat(temporary.path, &info) == 0)
        // What a read does to a file whose date of access is earlier than its date of change: the access becomes now.
        var dates = [
            timeval(tv_sec: Int(Date().timeIntervalSince1970), tv_usec: 0),
            timeval(tv_sec: info.st_mtimespec.tv_sec, tv_usec: 0),
        ]
        #expect(utimes(temporary.path, &dates) == 0)
        let before = bench.recorder.sent.count

        let resumed = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, resume: true), session: bench.session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(bench.readBytes(after: before) <= 65_536)
        #expect(try Data(contentsOf: folders.remote.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Starts a paused upload over when the end of its temporary file does not match the original")
    func startsOverWhenAPausedTemporaryFileDoesNotMatch() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        let data = Fixtures.randomBytes(20 << 20)
        try Data(data).write(to: folders.local.appendingPathComponent("data.bin"))

        try pause(try .upload("data.bin", from: folders.local, to: folders.remote), at: 10 << 20, on: bench)
        let temporary = folders.remote.appendingPathComponent(try #require(temporaries(of: "data.bin", in: folders.remote).first))
        var info = stat()
        #expect(lstat(temporary.path, &info) == 0)
        let point = UInt64(info.st_size) - (4 << 20)
        let handle = try FileHandle(forUpdating: temporary)
        try handle.seek(toOffset: point - 100)
        try handle.write(contentsOf: Data([data[Int(point) - 100] ^ 0xFF]))
        try handle.close()
        // Puts back the dates that mark it as paused, which writing to it changed.
        var dates = [
            timeval(tv_sec: info.st_atimespec.tv_sec, tv_usec: 0),
            timeval(tv_sec: info.st_mtimespec.tv_sec, tv_usec: 0),
        ]
        #expect(utimes(temporary.path, &dates) == 0)
        let before = bench.recorder.sent.count

        let resumed = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, resume: true), session: bench.session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(bench.readBytes(after: before) <= 65_536)
        #expect(bench.writtenBytes(after: before) == 20 << 20)
        #expect(try Data(contentsOf: folders.remote.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Never goes on from the temporary file of an original that changed since")
    func neverResumesFromAnOriginalThatChanged() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let bench = try SFTPServerBench()
        var data = Fixtures.randomBytes(20 << 20)
        let source = folders.local.appendingPathComponent("data.bin")
        try Data(data).write(to: source)

        try pause(try .upload("data.bin", from: folders.local, to: folders.remote), at: 10 << 20, on: bench)
        let identity = Fixtures.identity(source)
        data[0] ^= 0xFF
        let handle = try FileHandle(forUpdating: source)
        try handle.write(contentsOf: Data([data[0]]))
        try handle.close()
        try Fixtures.setModified(source, 1_600_000_000)
        #expect(Fixtures.identity(source) == identity)

        let resumed = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, resume: true), session: bench.session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(try Data(contentsOf: folders.remote.appendingPathComponent("data.bin")) == Data(data))
    }

    @Test("Starts over from a temporary file longer than the original")
    func startsOverFromALongerTemporaryFile() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let data = Fixtures.randomBytes(20 << 20)
        try Data(data).write(to: folders.local.appendingPathComponent("data.bin"))

        try cut(try .upload("data.bin", from: folders.local, to: folders.remote), at: 10 << 20)
        let temporary = folders.remote.appendingPathComponent(try #require(temporaries(of: "data.bin", in: folders.remote).first))
        let handle = try FileHandle(forUpdating: temporary)
        try handle.truncate(atOffset: 30 << 20)
        try handle.close()
        let bench = try SFTPServerBench()

        let resumed = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, resume: true), session: bench.session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(try Data(contentsOf: folders.remote.appendingPathComponent("data.bin")) == Data(data))
        #expect(Fixtures.names(in: folders.remote) == ["data.bin"])
    }

    @Test("Finds a run of zeros in an upload cut short when it reads it back, and sends again from there")
    func findsZerosInACutUpload() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let data = Fixtures.randomBytes(20 << 20)
        try Data(data).write(to: folders.local.appendingPathComponent("data.bin"))

        try cut(try .upload("data.bin", from: folders.local, to: folders.remote), at: 10 << 20)
        let temporary = folders.remote.appendingPathComponent(try #require(temporaries(of: "data.bin", in: folders.remote).first))
        let handle = try FileHandle(forUpdating: temporary)
        try handle.seek(toOffset: 2 << 20)
        try handle.write(contentsOf: Data(count: 65_536))
        try handle.close()
        let bench = try SFTPServerBench()

        let resumed = copyOne(try .upload("data.bin", from: folders.local, to: folders.remote, resume: true), session: bench.session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(bench.recorder.writes.map(\.offset).min() == 2 << 20)
        #expect(try Data(contentsOf: folders.remote.appendingPathComponent("data.bin")) == Data(data))
    }

    // MARK: Helpers

    // Copies until a number of bytes is confirmed, then pauses; the copy has to end as stopped.
    private func pause(_ request: CopyRequest, at bytes: UInt64, on bench: SFTPServerBench) throws {
        let control = CopyControl()
        let result = copyOne(request, session: bench.session, control: control) { event in
            if case .progress(_, let confirmed) = event, confirmed >= bytes {
                control.pause()
            }
        }
        #expect(result == .failure(.stopped))
    }

    // Copies with a server of its own until a number of bytes is confirmed, then kills the server.
    private func cut(_ request: CopyRequest, at bytes: UInt64) throws {
        let bench = try SFTPServerBench()
        let result = copyOne(request, session: bench.session) { event in
            if case .progress(_, let confirmed) = event, confirmed >= bytes {
                bench.kill()
            }
        }
        guard case .failure(.remote) = result else {
            Issue.record("A cut copy ended with \(result)")
            return
        }
        bench.transport.process.waitUntilExit()
    }

    private static func hdiutil(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        do {
            try process.run()
        } catch {
            return false
        }
        endIfStuck(process, after: 60)
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
