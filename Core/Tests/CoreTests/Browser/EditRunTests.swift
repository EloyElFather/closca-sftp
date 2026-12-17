// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import os
import Testing
@testable import Browser
@testable import Core

extension EditRun.Opened {
    var copy: EditCopy? {
        if case .opened(let copy, _) = self {
            return copy
        }
        return nil
    }
}

@Suite("Editing lane: a file of the server downloaded to a copy and uploaded back", .timeLimit(.minutes(2)), .onOwnThreads)
struct EditRunTests {
    /// A server in memory with `/srv`, a folder of copies, and a session to the server.
    final class Bench: @unchecked Sendable {
        let server = MemorySFTPServer()
        let parent: URL
        let store: EditStore
        let identity: ServerIdentity
        private(set) var transport: ScriptedTransport
        private(set) var session: SFTPSession

        init() throws {
            server.put(.folder, at: "/srv")
            parent = try EditFixtures.parent("edit-run")
            store = try EditFixtures.store(parent)
            identity = try EditFixtures.identity()
            transport = server.transport()
            session = try SFTPSession(transport: transport)
        }

        /// Connects again to the same server, as after a connection lost.
        func connectAgain() throws {
            transport = server.transport()
            session = try SFTPSession(transport: transport)
        }

        func clean() {
            try? FileManager.default.removeItem(at: parent)
        }

        func put(_ name: String, _ bytes: [UInt8], permissions: UInt32 = 0o640, modified: UInt32 = 1_700_000_000, in folder: String = "/srv") {
            server.put(.file(.init(data: bytes, permissions: permissions, owner: .init(userID: 33, groupID: 33), modified: modified)), at: "\(folder)/\(name)")
        }

        func file(_ path: String) -> MemorySFTPServer.File? {
            guard case .file(let file)? = server.node(at: path) else {
                return nil
            }
            return file
        }

        func open(_ name: String, in folder: String = "/srv", limit: UInt64 = 1 << 20, control: CopyControl = CopyControl()) -> EditRun.Opened {
            EditRun.download(
                name: Fixtures.name(name), in: FilePath(absolute: Array(folder.utf8))!, session: session, server: identity,
                store: store, byteLimit: limit, control: control, progress: { _ in }
            )
        }

        func upload(_ copy: EditCopy, how: EditRun.How = .asRecorded, allowEmpty: Bool = false, control: CopyControl = CopyControl()) -> EditRun.Uploaded {
            EditRun.upload(copy, session: session, how: how, allowEmpty: allowEmpty, control: control)
        }

        var writes: Int {
            server.requests.count { if case .write = $0 { true } else { false } }
        }
    }

    enum Kind: CaseIterable, Sendable {
        case link, folder
    }

    enum Change: CaseIterable, Sendable {
        case size, date
    }

    enum Meanwhile: CaseIterable, Sendable {
        case rewritten, removed
    }

    static let old = Array("old contents\n".utf8)
    static let saved = Array("new contents, saved\n".utf8)

    // Writes a file as an editor saves it, and takes the snapshot of it.
    static func save(_ bytes: [UInt8], in copy: EditCopy) throws {
        try Data(bytes).write(to: EditFixtures.file(of: copy))
        #expect(try copy.snapshot() == .taken(size: UInt64(bytes.count)))
    }

    // What the server says of one of its files.
    static func attributes(_ file: MemorySFTPServer.File) -> FileAttributes {
        FileAttributes(
            size: UInt64(file.data.count), owner: file.owner, permissions: 0o100000 | file.permissions,
            times: .init(accessed: file.accessed ?? file.modified, modified: file.modified)
        )
    }

    static func outgoing(of copy: EditCopy) -> URL {
        EditFixtures.folder(of: copy).appendingPathComponent("outgoing")
    }

    static func base(of copy: EditCopy) -> URL {
        EditFixtures.folder(of: copy).appendingPathComponent("base")
    }

    // How the file of the server will be once the snapshot is uploaded: its size and its date of change.
    static func after(_ copy: EditCopy) throws -> FileAttributes {
        var info = stat()
        try #require(lstat(outgoing(of: copy).path, &info) == 0)
        let modified = UInt32(info.st_mtimespec.tv_sec)
        return FileAttributes(size: UInt64(info.st_size), times: .init(accessed: modified, modified: modified))
    }

    // The path on the server of the temporary file an upload of the snapshot makes.
    static func temporary(of copy: EditCopy, at folder: String, _ name: String) throws -> String {
        var info = stat()
        try #require(lstat(outgoing(of: copy).path, &info) == 0)
        let temporary = PartialName.remote(for: Fixtures.name(name), marker: FileUpload.marker(of: info))
        return "\(folder)/\(String(decoding: temporary.bytes, as: UTF8.self))"
    }

    static func onThread<Value: Sendable>(_ body: @escaping @Sendable () -> Value) -> Latch<Value> {
        let done = Latch<Value>()
        Thread.detachNewThread { done.set(body()) }
        return done
    }

    // Starts an upload that the server never answers past its first WRITE, and cuts the connection there.
    static func cutUpload(_ copy: EditCopy, on bench: Bench) -> EditRun.Uploaded? {
        bench.server.holdsWrites = { _ in true }
        let run = onThread { bench.upload(copy) }
        #expect(EditFixtures.eventually { bench.server.heldCount == 1 })
        bench.transport.close()
        bench.server.holdsWrites = nil
        return run.wait(until: Date().addingTimeInterval(30))
    }

    // MARK: Downloading

    @Test("Opens a text file in a new copy: its bytes in 600 with the quarantine, the same base, and its record open with what FSTAT said")
    func opensATextFile() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old, permissions: 0o644)
        let told = OSAllocatedUnfairLock(initialState: [UInt64]())

        let opened = EditRun.download(
            name: Fixtures.name("nginx.conf"), in: FilePath(absolute: Array("/srv".utf8))!, session: bench.session,
            server: bench.identity, store: bench.store, byteLimit: 1 << 20, control: CopyControl(),
            progress: { confirmed in told.withLock { $0.append(confirmed) } }
        )

        let copy = try #require(opened.copy)
        #expect(opened == .opened(copy, viewer: nil))
        let file = EditFixtures.file(of: copy)
        #expect(EditFixtures.bytes(file) == Self.old)
        #expect(Fixtures.permissions(file) == 0o600)
        #expect(Fixtures.extendedAttribute("com.apple.quarantine", of: file) != nil)
        #expect(EditFixtures.bytes(Self.base(of: copy)) == Self.old)
        #expect(copy.record.state == .open)
        #expect(copy.record.remote == FileAttributes(
            size: UInt64(Self.old.count), owner: .init(userID: 33, groupID: 33), permissions: 0o100644,
            times: .init(accessed: 1_700_000_000, modified: 1_700_000_000)
        ))
        #expect(copy.record.remotePath == Array("/srv/nginx.conf".utf8))
        #expect(copy.record.name == Fixtures.name("nginx.conf"))
        #expect(copy.record.server == bench.identity)
        #expect(copy.record.uploadsOnSave)
        #expect(told.withLock { $0 }.last == UInt64(Self.old.count))
        #expect(EditFixtures.entries(bench.store) == [copy.id])
    }

    @Test("Opens a picture with its viewer, without reading its start first")
    func opensAPictureWithItsViewer() throws {
        let bench = try Bench()
        defer { bench.clean() }
        let picture: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D]
        bench.put("logo.png", picture)

        let opened = bench.open("logo.png")

        let copy = try #require(opened.copy)
        #expect(opened == .opened(copy, viewer: .preview))
        #expect(EditFixtures.bytes(EditFixtures.file(of: copy)) == picture)
        #expect(bench.server.requests.count { if case .open = $0 { true } else { false } } == 1)
    }

    @Test("Refuses a file whose start is not text, reading nothing but its start and making no copy")
    func refusesABinaryFile() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("program", [0x7F, 0x45, 0x4C, 0x46, 0x02, 0x01, 0x01, 0x00] + Array(repeating: 0x41, count: 100_000))

        #expect(bench.open("program") == .refused(.notText))

        let reads = bench.server.requests.compactMap { request -> UInt32? in
            if case .read(_, _, _, let length) = request { length } else { nil }
        }
        #expect(reads == [UInt32(OpenRule.sniffLength)])
        #expect(EditFixtures.entries(bench.store).isEmpty)
        #expect(bench.server.openHandles == 0)
    }

    @Test("Opens a text file that has a zero byte only past its first 8 KiB")
    func opensWithAZeroPastTheStart() throws {
        let bench = try Bench()
        defer { bench.clean() }
        let text = Array(repeating: UInt8(0x41), count: OpenRule.sniffLength) + [0] + Array(repeating: 0x42, count: 100)
        bench.put("big.log", text)

        let copy = try #require(bench.open("big.log").copy)

        #expect(EditFixtures.bytes(EditFixtures.file(of: copy)) == text)
    }

    @Test("Refuses a file that is no longer text when it is downloaded, and removes its copy")
    func refusesAFileThatChangesBeforeTheDownload() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("notes.txt", Array("plain text".utf8))
        bench.server.beforeLinkStat = { path, count in
            path == Array("/srv/notes.txt".utf8) && count == 1 ? .file(.init(data: [0x41, 0x00, 0x42])) : nil
        }

        #expect(bench.open("notes.txt") == .refused(.notText))

        #expect(EditFixtures.entries(bench.store).isEmpty)
        #expect(bench.server.requests.count { if case .read = $0 { true } else { false } } >= 2)
    }

    @Test("Records the file of the server as the download opened it, not as it was before")
    func recordsTheFileAsOpened() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("notes.txt", Array("plain text".utf8))
        let newer = MemorySFTPServer.File(data: Array("newer, longer text\n".utf8), permissions: 0o600, owner: .init(userID: 33, groupID: 33), modified: 1_700_000_300)
        bench.server.beforeLinkStat = { path, count in
            path == Array("/srv/notes.txt".utf8) && count == 1 ? .file(newer) : nil
        }

        let copy = try #require(bench.open("notes.txt").copy)

        #expect(EditFixtures.bytes(EditFixtures.file(of: copy)) == newer.data)
        #expect(copy.record.remote.size == UInt64(newer.data.count))
        #expect(copy.record.remote.times?.modified == 1_700_000_300)
        #expect(copy.record.remote.permissions == 0o100600)
    }

    @Test("Opens a link under the name of its row, with the real path of what it leads to")
    func opensALink() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.server.put(.folder, at: "/etc")
        bench.put("real.conf", Self.old, in: "/etc")
        bench.server.put(.link(Array("/etc/real.conf".utf8)), at: "/srv/site.conf")

        let copy = try #require(bench.open("site.conf").copy)

        #expect(copy.record.remotePath == Array("/etc/real.conf".utf8))
        #expect(copy.record.name == Fixtures.name("site.conf"))
        #expect(EditFixtures.file(of: copy).lastPathComponent == "site.conf")
        #expect(EditFixtures.bytes(EditFixtures.file(of: copy)) == Self.old)
    }

    @Test("Takes the folder REALPATH gives, even another one than the row's")
    func takesTheFolderOfTheRealPath() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.server.put(.folder, at: "/var/www")
        bench.put("index.html", Self.old, in: "/var/www")
        bench.server.realPaths[Array("/srv/index.html".utf8)] = Array("/var/www/index.html".utf8)

        let copy = try #require(bench.open("index.html").copy)

        #expect(copy.record.remotePath == Array("/var/www/index.html".utf8))
        #expect(EditFixtures.bytes(EditFixtures.file(of: copy)) == Self.old)
    }

    @Test("Refuses a folder, a name this Mac cannot have and a real path that is a link, keeping no copy")
    func refusesWhatIsNotAFileToOpen() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.server.put(.folder, at: "/srv/conf.d")
        let long = String(repeating: "a", count: 256)
        bench.put(long, Self.old)
        bench.put("target.conf", Self.old)
        bench.server.put(.link(Array("/srv/target.conf".utf8)), at: "/srv/sneaky.conf")
        bench.server.realPaths[Array("/srv/sneaky.conf".utf8)] = Array("/srv/sneaky.conf".utf8)

        #expect(bench.open("conf.d") == .refused(.notRegularFile))
        #expect(bench.open(long) == .refused(.name(.notAllowedOnMac)))
        #expect(bench.open("sneaky.conf") == .refused(.notRegularFile))

        #expect(EditFixtures.entries(bench.store).isEmpty)
    }

    @Test("Refuses a REALPATH that is not the path of a file, and says a missing file is not found, keeping no copy")
    func refusesABadRealPath() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)

        for answer in ["srv/nginx.conf", "/srv/..", "/srv/.", "/"] {
            bench.server.realPaths[Array("/srv/nginx.conf".utf8)] = Array(answer.utf8)
            #expect(bench.open("nginx.conf") == .failed(.browse(.invalidPath)), "\(answer)")
        }
        #expect(bench.open("missing.conf") == .failed(.browse(.notFound)))

        #expect(EditFixtures.entries(bench.store).isEmpty)
    }

    @Test("Stops a download past its limit and keeps no copy, with the size the server gave or without one")
    func stopsPastTheLimit() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("huge.log", Array(repeating: 0x41, count: 100_000))

        #expect(bench.open("huge.log", limit: 50_000) == .tooLarge(100_000))

        bench.server.reportsSize = false
        bench.put("unsized.log", Array(repeating: 0x41, count: 100_000))
        #expect(bench.open("unsized.log", limit: 50_000) == .tooLarge(nil))
        #expect(EditFixtures.entries(bench.store).isEmpty)
    }

    @Test("Keeps no copy that could not be quarantined")
    func keepsNoCopyWithoutTheQuarantine() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)

        let opened = EditRun.download(
            name: Fixtures.name("nginx.conf"), in: FilePath(absolute: Array("/srv".utf8))!, session: bench.session,
            server: bench.identity, store: bench.store, byteLimit: 1 << 20, control: CopyControl(), progress: { _ in },
            quarantined: { _ in false }
        )

        #expect(opened == .notQuarantined)
        #expect(EditFixtures.entries(bench.store).isEmpty)
    }

    @Test("Keeps no copy when the connection is cut halfway through a download")
    func keepsNoCopyOfACutDownload() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("photo.jpg", Fixtures.randomBytes(200_000))
        bench.server.holdsFirstRead = true

        let run = Self.onThread { bench.open("photo.jpg") }
        #expect(EditFixtures.eventually { bench.server.heldCount == 1 })
        bench.transport.close()

        #expect(run.wait(until: Date().addingTimeInterval(30)) == .failed(.browse(.connectionLost)))
        #expect(EditFixtures.entries(bench.store).isEmpty)
    }

    // MARK: Uploading

    @Test("Uploads a save over the file of the server with its permissions and owner, makes it the base and records what the upload said")
    func uploadsASave() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old, permissions: 0o640)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        let after = try Self.after(copy)

        let uploaded = bench.upload(copy)

        #expect(uploaded == .uploaded(copy.record.remote, placed: .replaced))
        let file = try #require(bench.file("/srv/nginx.conf"))
        #expect(file.data == Self.saved)
        #expect(file.permissions == 0o640)
        #expect(file.owner == .init(userID: 33, groupID: 33))
        #expect(EditFixtures.bytes(Self.base(of: copy)) == Self.saved)
        #expect(!FileManager.default.fileExists(atPath: Self.outgoing(of: copy).path))
        #expect(copy.record.state == .open)
        #expect(copy.record.remote.size == UInt64(Self.saved.count))
        #expect(copy.record.remote.times?.modified == after.times?.modified)
        #expect(copy.record.remote.permissions == 0o100640)
        #expect(copy.record.remote.owner == .init(userID: 33, groupID: 33))
        #expect(copy.record.uploaded != nil)
        #expect(bench.server.paths == ["/srv", "/srv/nginx.conf"])
    }

    @Test("Says a save was written over the file of the server when its temporary file could not take the owner, keeping the owner")
    func saysWrittenInPlace() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old, permissions: 0o640)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        bench.server.keepsOwners = true

        let uploaded = bench.upload(copy)

        #expect(uploaded == .uploaded(copy.record.remote, placed: .wroteInPlace))
        let file = try #require(bench.file("/srv/nginx.conf"))
        #expect(file.data == Self.saved)
        #expect(file.owner == .init(userID: 33, groupID: 33))
        #expect(bench.server.paths == ["/srv", "/srv/nginx.conf"])
    }

    @Test("Says a save replaced the file of the server in two steps when the server has no posix-rename")
    func saysReplacedInTwoSteps() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.server.extensions = [("fsync@openssh.com", "1")]
        try bench.connectAgain()
        bench.put("nginx.conf", Self.old, permissions: 0o640)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)

        let uploaded = bench.upload(copy)

        #expect(uploaded == .uploaded(copy.record.remote, placed: .replacedInTwoSteps))
        #expect(bench.file("/srv/nginx.conf")?.data == Self.saved)
        #expect(bench.server.paths == ["/srv", "/srv/nginx.conf"])
    }

    @Test("Leaves alone a file of the server that changed size or date, keeps the record open, and replaces it when asked", arguments: Change.allCases)
    func leavesAChangedFileAlone(_ change: Change) throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        switch change {
        case .size:
            bench.put("nginx.conf", Array("theirs, a longer line\n".utf8))
        case .date:
            bench.put("nginx.conf", Self.old, modified: 1_700_000_100)
        }
        let theirs = try #require(bench.file("/srv/nginx.conf"))

        guard case .changedOnServer(let found) = bench.upload(copy) else {
            Issue.record("Not told it changed on the server")
            return
        }

        #expect(found.size == UInt64(theirs.data.count))
        #expect(found.times?.modified == theirs.modified)
        #expect(bench.file("/srv/nginx.conf") == theirs)
        #expect(bench.server.paths == ["/srv", "/srv/nginx.conf"])
        #expect(copy.record.state == .open)
        #expect(FileManager.default.fileExists(atPath: Self.outgoing(of: copy).path))
        #expect(bench.upload(copy, how: .replaceAnyway(found)) == .uploaded(copy.record.remote, placed: .replaced))
        #expect(bench.file("/srv/nginx.conf")?.data == Self.saved)
    }

    @Test("Replaces only what the person saw: a file that changed or left after the question is left alone")
    func leavesAloneAChangeAfterTheAnswer() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        bench.put("nginx.conf", Array("theirs\n".utf8), modified: 1_700_000_100)
        guard case .changedOnServer(let shown) = bench.upload(copy) else {
            Issue.record("Not told it changed on the server")
            return
        }
        let third = MemorySFTPServer.File(data: Array("a third one\n".utf8), permissions: 0o640, owner: .init(userID: 33, groupID: 33), modified: 1_700_000_200)
        bench.server.put(.file(third), at: "/srv/nginx.conf")

        #expect(bench.upload(copy, how: .replaceAnyway(shown)) == .changedOnServer(found: Self.attributes(third)))

        #expect(bench.file("/srv/nginx.conf") == third)
        #expect(bench.server.paths == ["/srv", "/srv/nginx.conf"])
        #expect(copy.record.state == .open)
        bench.server.remove(at: "/srv/nginx.conf")
        #expect(bench.upload(copy, how: .replaceAnyway(Self.attributes(third))) == .goneFromServer)
        #expect(bench.server.paths == ["/srv"])
    }

    @Test("Says a file is gone from the server, and makes it again with the permissions recorded when asked")
    func makesAGoneFileAgain() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old, permissions: 0o640)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        bench.server.remove(at: "/srv/nginx.conf")

        #expect(bench.upload(copy) == .goneFromServer)
        #expect(bench.upload(copy, how: .replaceAnyway(copy.record.remote)) == .goneFromServer)
        #expect(copy.record.state == .open)
        #expect(bench.server.paths == ["/srv"])

        #expect(bench.upload(copy, how: .createAgain) == .uploaded(copy.record.remote, placed: .replaced))
        let file = try #require(bench.file("/srv/nginx.conf"))
        #expect(file.data == Self.saved)
        #expect(file.permissions == 0o640)
        #expect(bench.server.paths == ["/srv", "/srv/nginx.conf"])
    }

    @Test("Never uploads over a link or a folder, whatever the answer", arguments: Kind.allCases, [EditRun.How.asRecorded, .replaceAnyway(FileAttributes(size: 13)), .createAgain])
    func neverUploadsOverALinkOrAFolder(_ kind: Kind, _ how: EditRun.How) throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        let node: MemorySFTPServer.Node = kind == .link ? .link(Array("/srv/elsewhere".utf8)) : .folder
        bench.server.put(node, at: "/srv/nginx.conf")

        #expect(bench.upload(copy, how: how) == .notAFile)

        #expect(bench.server.node(at: "/srv/nginx.conf") == node)
        #expect(bench.server.paths == ["/srv", "/srv/nginx.conf"])
        #expect(bench.writes == 0)
    }

    @Test("Asks before uploading an empty snapshot over a file that is not empty, and uploads it when allowed")
    func asksBeforeEmptying() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save([], in: copy)
        let asked = bench.server.requests.count

        #expect(bench.upload(copy) == .emptied)
        #expect(bench.server.requests.count == asked)
        #expect(copy.record.state == .open)

        #expect(bench.upload(copy, allowEmpty: true) == .uploaded(copy.record.remote, placed: .replaced))
        #expect(bench.file("/srv/nginx.conf")?.data == [])
    }

    @Test("Says there is nothing to upload without a snapshot or with one that is its base, asking the server nothing")
    func saysNothingToUpload() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        let asked = bench.server.requests.count

        #expect(bench.upload(copy) == .nothingToUpload)
        #expect(try copy.snapshot() == .taken(size: UInt64(Self.old.count)))
        #expect(bench.upload(copy) == .nothingToUpload)

        #expect(!FileManager.default.fileExists(atPath: Self.outgoing(of: copy).path))
        #expect(bench.server.requests.count == asked)
        #expect(copy.record.state == .open)
    }

    @Test("Keeps the snapshot and the record of an upload in progress when the connection is cut, and leaves the file of the server as it was")
    func keepsWhatACutUploadLeaves() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        let recorded = copy.record.remote
        try Self.save(Self.saved, in: copy)
        let after = try Self.after(copy)
        bench.server.holdsWrites = { _ in true }

        let run = Self.onThread { bench.upload(copy) }
        #expect(EditFixtures.eventually { bench.server.heldCount == 1 })
        #expect(copy.record.state == .uploading(before: recorded, after: after))
        bench.transport.close()

        #expect(run.wait(until: Date().addingTimeInterval(30)) == .failed(.browse(.connectionLost)))
        #expect(copy.record.state == .uploading(before: recorded, after: after))
        #expect(EditFixtures.bytes(Self.outgoing(of: copy)) == Self.saved)
        #expect(EditFixtures.bytes(Self.base(of: copy)) == Self.old)
        #expect(bench.file("/srv/nginx.conf")?.data == Self.old)
    }

    @Test("Removes the temporary file an upload that was cut left before uploading again, without asking, when the server is as before")
    func uploadsAgainAfterACut() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        _ = Self.cutUpload(copy, on: bench)
        let temporary = try Self.temporary(of: copy, at: "/srv", "nginx.conf")
        #expect(bench.server.node(at: temporary) != nil)
        try bench.connectAgain()
        let asked = bench.server.requests.count

        #expect(bench.upload(copy) == .uploaded(copy.record.remote, placed: .replaced))

        let requests = Array(bench.server.requests.dropFirst(asked))
        let removed = requests.firstIndex { if case .remove(_, let path) = $0 { path == Array(temporary.utf8) } else { false } }
        let opened = requests.firstIndex { if case .open(_, let path, _, _) = $0 { path == Array(temporary.utf8) } else { false } }
        let removedAt = try #require(removed)
        let openedAt = try #require(opened)
        #expect(removedAt < openedAt)
        #expect(bench.file("/srv/nginx.conf")?.data == Self.saved)
        #expect(bench.server.paths == ["/srv", "/srv/nginx.conf"])
        #expect(copy.record.state == .open)
    }

    @Test("Takes an upload that was cut as done when the server is as after, without writing")
    func takesACutUploadAsDone() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        let after = try Self.after(copy)
        var record = copy.record
        record.state = .uploading(before: record.remote, after: after)
        try copy.save(record)
        bench.put("nginx.conf", Self.saved, modified: try #require(after.times?.modified))

        #expect(bench.upload(copy) == .uploaded(copy.record.remote, placed: nil))

        #expect(bench.writes == 0)
        #expect(copy.record.state == .open)
        #expect(copy.record.remote.size == UInt64(Self.saved.count))
        #expect(EditFixtures.bytes(Self.base(of: copy)) == Self.saved)
        #expect(!FileManager.default.fileExists(atPath: Self.outgoing(of: copy).path))
    }

    @Test("Uploads a snapshot that is not the one a cut upload sent over the file that upload left, without taking it as done")
    func uploadsANewerSnapshotAfterACut() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        let first = Array("first save\n".utf8)
        try Self.save(first, in: copy)
        let after = try Self.after(copy)
        var record = copy.record
        record.state = .uploading(before: record.remote, after: after)
        try copy.save(record)
        bench.put("nginx.conf", first, modified: try #require(after.times?.modified))
        let cut = record
        record.state = .open
        try copy.save(record)
        try Self.save(Self.saved, in: copy)
        try copy.save(cut)

        #expect(bench.upload(copy) == .uploaded(copy.record.remote, placed: .replaced))

        #expect(bench.writes == 1)
        #expect(bench.file("/srv/nginx.conf")?.data == Self.saved)
        #expect(EditFixtures.bytes(Self.base(of: copy)) == Self.saved)
    }

    @Test("Says an upload that was cut may have left the file of the server incomplete when it is neither as before nor as after, and removes its temporary file", arguments: Meanwhile.allCases)
    func saysACutUploadWasCutShort(_ meanwhile: Meanwhile) throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        _ = Self.cutUpload(copy, on: bench)
        let temporary = try Self.temporary(of: copy, at: "/srv", "nginx.conf")
        let uploading = copy.record.state
        switch meanwhile {
        case .rewritten:
            bench.put("nginx.conf", Array("new con".utf8))
        case .removed:
            bench.server.remove(at: "/srv/nginx.conf")
        }
        let left = bench.server.node(at: "/srv/nginx.conf")
        try bench.connectAgain()

        guard case .cutShort(let found) = bench.upload(copy) else {
            Issue.record("Not told the upload was cut short")
            return
        }

        #expect(found == bench.file("/srv/nginx.conf").map(Self.attributes))
        #expect(bench.server.node(at: temporary) == nil)
        #expect(bench.server.node(at: "/srv/nginx.conf") == left)
        #expect(copy.record.state == uploading)
        let answer: EditRun.How = found.map { .replaceAnyway($0) } ?? .createAgain
        #expect(bench.upload(copy, how: answer) == .uploaded(copy.record.remote, placed: .replaced))
        #expect(bench.file("/srv/nginx.conf")?.data == Self.saved)
    }

    @Test("Uploads again after a cut when the snapshot has the size and date of the file it replaces, since before and after look the same")
    func uploadsAgainWhenBeforeIsAfter() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Array("abc\n".utf8))
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Array("xyz\n".utf8), in: copy)
        var times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 0), timespec(tv_sec: 1_700_000_000, tv_nsec: 0)]
        try #require(utimensat(AT_FDCWD, Self.outgoing(of: copy).path, &times, AT_SYMLINK_NOFOLLOW) == 0)
        var record = copy.record
        let after = try Self.after(copy)
        #expect(after == FileAttributes(size: record.remote.size, times: record.remote.times))
        record.state = .uploading(before: record.remote, after: after)
        try copy.save(record)

        #expect(bench.upload(copy) == .uploaded(copy.record.remote, placed: .replaced))

        #expect(bench.writes == 1)
        #expect(bench.file("/srv/nginx.conf")?.data == Array("xyz\n".utf8))
    }

    @Test("Uploads to the real path of a link, and leaves the link a link")
    func uploadsThroughALink() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.server.put(.folder, at: "/etc")
        bench.put("real.conf", Self.old, in: "/etc")
        let link = MemorySFTPServer.Node.link(Array("/etc/real.conf".utf8))
        bench.server.put(link, at: "/srv/site.conf")
        let copy = try #require(bench.open("site.conf").copy)
        try Self.save(Self.saved, in: copy)

        #expect(bench.upload(copy) == .uploaded(copy.record.remote, placed: .replaced))

        #expect(bench.server.node(at: "/srv/site.conf") == link)
        #expect(bench.file("/etc/real.conf")?.data == Self.saved)
    }

    @Test("Refuses a recorded path that is not the path of a file, asking the server nothing", arguments: ["/", "/srv/..", "/srv/."])
    func refusesABadRecordedPath(_ path: String) throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        var record = copy.record
        record.remotePath = Array(path.utf8)
        try copy.save(record)
        let asked = bench.server.requests.count

        #expect(bench.upload(copy) == .failed(.browse(.invalidPath)))
        #expect(bench.server.requests.count == asked)
    }

    @Test("Fails without replacing anything when the server loses what is written, and puts the record back as it was, keeping the snapshot")
    func failsWhenTheServerLosesWrites() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        bench.server.losesWrites = true

        guard case .failed = bench.upload(copy) else {
            Issue.record("The upload did not fail")
            return
        }

        #expect(bench.file("/srv/nginx.conf")?.data == Self.old)
        #expect(bench.server.paths == ["/srv", "/srv/nginx.conf"])
        #expect(copy.record.state == .open)
        #expect(EditFixtures.bytes(Self.outgoing(of: copy)) == Self.saved)
    }

    @Test("Keeps the upload recorded as cut when it fails after writing over the file of the server in place")
    func keepsAFailureInPlaceRecorded() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        bench.server.keepsOwners = true
        bench.server.losesWrites = true

        guard case .failed = bench.upload(copy) else {
            Issue.record("The upload did not fail")
            return
        }

        #expect(bench.file("/srv/nginx.conf")?.data == [])
        guard case .uploading = copy.record.state else {
            Issue.record("The upload is not recorded")
            return
        }
        #expect(EditFixtures.bytes(Self.outgoing(of: copy)) == Self.saved)
    }

    @Test("Leaves the base as it was when a snapshot is taken between the upload and making it the base, and uploads that one next")
    func keepsASnapshotTakenBeforeItBecomesTheBase() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        try Self.save(Self.saved, in: copy)
        let newer = Array("newer still, saved meanwhile\n".utf8)
        copy.beforePromoting = { [unowned copy] in
            try? Data(newer).write(to: EditFixtures.file(of: copy))
            _ = try? copy.snapshot()
        }

        #expect(bench.upload(copy) == .uploaded(copy.record.remote, placed: .replaced))
        copy.beforePromoting = {}

        #expect(bench.file("/srv/nginx.conf")?.data == Self.saved)
        #expect(EditFixtures.bytes(Self.base(of: copy)) == Self.old)
        #expect(EditFixtures.bytes(Self.outgoing(of: copy)) == newer)
        #expect(bench.upload(copy) == .uploaded(copy.record.remote, placed: .replaced))
        #expect(bench.file("/srv/nginx.conf")?.data == newer)
        #expect(EditFixtures.bytes(Self.base(of: copy)) == newer)
    }

    // MARK: Stopping

    @Test("Stops a download halfway and keeps no copy")
    func stopsADownload() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("photo.jpg", Fixtures.randomBytes(200_000))
        bench.server.holdsFirstRead = true
        let control = CopyControl()

        let run = Self.onThread { bench.open("photo.jpg", control: control) }
        #expect(EditFixtures.eventually { bench.server.heldCount == 1 })
        control.stop()

        #expect(run.wait(until: Date().addingTimeInterval(30)) == .stopped)
        #expect(EditFixtures.entries(bench.store).isEmpty)
    }

    @Test("Stops an upload halfway and keeps it recorded with its snapshot, and the next one goes on as before")
    func stopsAnUpload() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("nginx.conf", Self.old)
        let copy = try #require(bench.open("nginx.conf").copy)
        let recorded = copy.record.remote
        try Self.save(Self.saved, in: copy)
        let after = try Self.after(copy)
        bench.server.holdsWrites = { _ in true }
        let control = CopyControl()

        let run = Self.onThread { bench.upload(copy, control: control) }
        #expect(EditFixtures.eventually { bench.server.heldCount == 1 })
        control.stop()

        #expect(run.wait(until: Date().addingTimeInterval(30)) == .stopped)
        #expect(copy.record.state == .uploading(before: recorded, after: after))
        #expect(EditFixtures.bytes(Self.outgoing(of: copy)) == Self.saved)
        #expect(bench.file("/srv/nginx.conf")?.data == Self.old)
        bench.server.holdsWrites = nil
        #expect(bench.upload(copy) == .uploaded(copy.record.remote, placed: .replaced))
        #expect(bench.file("/srv/nginx.conf")?.data == Self.saved)
    }

    @Test("Gives up waiting for room when stopped, at once and without taking any")
    func stopsWhileWaitingForRoom() throws {
        let bench = try Bench()
        defer { bench.clean() }
        var copies: [EditCopy] = []
        for index in 0..<5 {
            bench.put("f\(index).conf", Self.old)
            let copy = try #require(bench.open("f\(index).conf").copy)
            try Self.save(Array("saved \(index)\n".utf8), in: copy)
            copies.append(copy)
        }
        bench.server.holdsWrites = { _ in true }
        let runs = copies.prefix(4).map { copy in Self.onThread { bench.upload(copy) } }
        #expect(EditFixtures.eventually { bench.server.heldCount == 4 && EditingSlots.shared.running(on: bench.session) == 4 })
        let control = CopyControl()
        let last = copies[4]
        let waiting = Self.onThread { bench.upload(last, control: control) }
        #expect(EditFixtures.eventually { bench.server.heldCount == 4 && EditingSlots.shared.waiting(on: bench.session) == 1 })

        control.stop()

        #expect(waiting.wait(until: Date().addingTimeInterval(10)) == .stopped)
        #expect(EditingSlots.shared.waiting(on: bench.session) == 0)
        #expect(EditingSlots.shared.running(on: bench.session) == 4)
        #expect(copies[4].record.state == .open)
        bench.server.holdsWrites = nil
        bench.transport.release(bench.server.takeHeld())
        for (index, run) in runs.enumerated() {
            #expect(run.wait(until: Date().addingTimeInterval(30)) == .uploaded(copies[index].record.remote, placed: .replaced))
        }
        #expect(EditingSlots.shared.running(on: bench.session) == 0)
        #expect(bench.file("/srv/f4.conf")?.data == Self.old)
    }

    // MARK: How many at once

    @Test("Lets downloads take one room fewer than the four of the editing lane, so a save uploads without waiting for any of them")
    func leavesRoomForAnUpload() throws {
        let bench = try Bench()
        defer { bench.clean() }
        bench.put("saved.conf", Self.old)
        let copy = try #require(bench.open("saved.conf").copy)
        try Self.save(Self.saved, in: copy)
        let names = (0..<4).map { "d\($0).conf" }
        names.forEach { bench.put($0, Self.old) }
        let held = Set(names.map { Array("/srv/\($0)".utf8) })
        bench.server.holdsReads = { held.contains($0) }

        let downloads = names.map { name in Self.onThread { bench.open(name) } }
        #expect(EditFixtures.eventually { bench.server.heldCount == 3 && EditingSlots.shared.waiting(on: bench.session) == 1 })
        #expect(EditingSlots.shared.running(on: bench.session) == 3)
        let upload = Self.onThread { bench.upload(copy) }

        #expect(upload.wait(until: Date().addingTimeInterval(30)) == .uploaded(copy.record.remote, placed: .replaced))
        #expect(bench.server.heldCount == 3)
        bench.server.holdsReads = nil
        bench.transport.release(bench.server.takeHeld())
        for download in downloads {
            #expect(download.wait(until: Date().addingTimeInterval(30))?.copy != nil)
        }
        #expect(bench.file("/srv/saved.conf")?.data == Self.saved)
    }

    @Test("Keeps no more than four files of the editing lane open on a session, however many uploads run at once, and none of another session waits")
    func keepsFourFilesOpenOnASession() throws {
        let bench = try Bench()
        let other = try Bench()
        defer { [bench, other].forEach { $0.clean() } }
        var copies: [EditCopy] = []
        for index in 0..<6 {
            bench.put("f\(index).conf", Self.old)
            let copy = try #require(bench.open("f\(index).conf").copy)
            try Self.save(Array("saved \(index)\n".utf8), in: copy)
            copies.append(copy)
        }
        other.put("nginx.conf", Self.old)
        let elsewhere = try #require(other.open("nginx.conf").copy)
        try Self.save(Self.saved, in: elsewhere)
        bench.server.holdsWrites = { _ in true }

        let runs = copies.map { copy in Self.onThread { bench.upload(copy) } }
        #expect(EditFixtures.eventually { bench.server.heldCount == 4 && EditingSlots.shared.waiting(on: bench.session) == 2 })
        #expect(bench.server.openHandles == 4)
        #expect(Self.onThread { other.upload(elsewhere) }.wait(until: Date().addingTimeInterval(30)) == .uploaded(elsewhere.record.remote, placed: .replaced))
        bench.server.holdsWrites = nil
        bench.transport.release(bench.server.takeHeld())

        for (index, run) in runs.enumerated() {
            let uploaded = run.wait(until: Date().addingTimeInterval(30))
            #expect(uploaded == .uploaded(copies[index].record.remote, placed: .replaced))
            #expect(bench.file("/srv/f\(index).conf")?.data == Array("saved \(index)\n".utf8))
        }
        #expect(bench.server.mostOpenHandles == 4)
        #expect(EditingSlots.shared.waiting(on: bench.session) == 0)
    }
}
