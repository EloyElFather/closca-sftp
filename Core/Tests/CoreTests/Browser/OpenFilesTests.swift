// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Files of the server open for editing in a window", .timeLimit(.minutes(2)))
@MainActor
struct OpenFilesTests {
    /// A server in memory, a folder of copies, a session, and the list of a window with an app that writes down what it is asked.
    @MainActor
    final class Bench {
        let server = MemorySFTPServer()
        let parent: URL
        let store: EditStore
        let identity: ServerIdentity
        private(set) var transport: ScriptedTransport
        private(set) var session: SFTPSession
        var opened: [Opening] = []
        var opens = true
        var lines: [String] = []
        var downloads: [(names: Set<FileName>, folder: FilePath)] = []
        var copiesChanged = 0
        /// Each state a row showed, in order.
        var states: [OpenFiles.State] = []
        private(set) var files: OpenFiles!

        init(withStore: Bool = true, makeWatch: OpenFiles.WatchMaker? = nil) throws {
            for folder in ["/srv", "/etc", "/etc/nginx"] {
                server.put(.folder, at: folder)
            }
            parent = try EditFixtures.parent("open-files")
            store = try EditFixtures.store(parent)
            identity = try EditFixtures.identity()
            transport = server.transport()
            session = try SFTPSession(transport: transport)
            files = make(store: withStore ? store : nil, makeWatch: makeWatch)
        }

        func make(store: EditStore?, makeWatch: OpenFiles.WatchMaker? = nil) -> OpenFiles {
            let open: @MainActor (Opening) async -> Bool = { [weak self] opening in
                self?.opened.append(opening)
                return self?.opens ?? false
            }
            let log: @MainActor (String) -> Void = { [weak self] line in
                self?.lines.append(line)
            }
            let download: @MainActor (Set<FileName>, FilePath) -> Void = { [weak self] names, folder in
                self?.downloads.append((names, folder))
            }
            let files = makeWatch.map { OpenFiles(store: store, open: open, log: log, download: download, makeWatch: $0) }
                ?? OpenFiles(store: store, open: open, log: log, download: download)
            files.onCopiesChanged = { [weak self] in
                self?.copiesChanged += 1
            }
            files.onRowChange = { [weak self] row in
                self?.states.append(row.state)
            }
            return files
        }

        func connect(as other: ServerIdentity? = nil) {
            files.connected(session, server: other ?? identity)
        }

        /// The connection ends: the list is told, and the transport closes.
        func lose() {
            files.connectionLost()
            transport.close()
        }

        func connectAgain(as other: ServerIdentity? = nil) throws {
            transport = server.transport()
            session = try SFTPSession(transport: transport)
            connect(as: other)
        }

        func put(_ name: String, _ text: String, in folder: String = "/srv", permissions: UInt32 = 0o640, modified: UInt32 = 1_700_000_000) {
            put(name, bytes: Array(text.utf8), in: folder, permissions: permissions, modified: modified)
        }

        func put(_ name: String, bytes: [UInt8], in folder: String = "/srv", permissions: UInt32 = 0o640, modified: UInt32 = 1_700_000_000) {
            server.put(
                .file(.init(data: bytes, permissions: permissions, owner: .init(userID: 33, groupID: 33), modified: modified)),
                at: "\(folder)/\(name)"
            )
        }

        func file(_ path: String) -> MemorySFTPServer.File? {
            guard case .file(let file)? = server.node(at: path) else {
                return nil
            }
            return file
        }

        func text(_ path: String) -> String? {
            file(path).map { String(decoding: $0.data, as: UTF8.self) }
        }

        /// Opens files of a folder, with the sizes given, or else with the sizes the server has.
        func open(_ names: [String], in folder: String = "/srv", sizes: [String: UInt64?]? = nil, with app: URL? = nil) async {
            var shown: [FileName: UInt64?] = [:]
            for name in names {
                shown[Fixtures.name(name)] = sizes.map { $0[name] ?? nil } ?? file("\(folder)/\(name)").map { UInt64($0.data.count) }
            }
            await files.open(Set(names.map(Fixtures.name)), in: FilePath(absolute: Array(folder.utf8))!, sizes: shown, with: app)
        }

        func row(_ name: String) -> OpenFiles.Row? {
            files.rows.first { $0.name == Fixtures.name(name) }
        }

        func id(_ name: String) throws -> OpenFiles.Row.ID {
            try #require(row(name)).id
        }

        func copyPath(_ name: String) throws -> [UInt8] {
            try #require(files.path(of: try id(name)))
        }

        func copyFolder(_ name: String) throws -> URL {
            EditFixtures.url(try copyPath(name)).deletingLastPathComponent().deletingLastPathComponent()
        }

        func record(_ name: String) throws -> EditRecord {
            try EditRecord(decoding: Array(try Data(contentsOf: try copyFolder(name).appendingPathComponent("record.json"))))
        }

        /// Saves a copy as an editor that writes over its file does.
        func save(_ text: String, to name: String) throws {
            try FakeEditor.inPlace.save(Array(text.utf8), to: try copyPath(name))
        }

        func count(_ isWanted: (Request) -> Bool) -> Int {
            server.requests.count(where: isWanted)
        }

        var writes: Int {
            count { if case .write = $0 { true } else { false } }
        }

        var openings: Int {
            count { if case .open = $0 { true } else { false } }
        }

        func clean() async {
            await files.close()
            session.close()
            try? FileManager.default.removeItem(at: parent)
        }
    }

    static func eventually(seconds: TimeInterval = 30, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    static func isUploading(_ row: OpenFiles.Row?) -> Bool {
        if case .uploading? = row?.state {
            return true
        }
        return false
    }

    static func isUploaded(_ row: OpenFiles.Row?) -> Bool {
        if case .open(let uploaded)? = row?.state {
            return uploaded != nil
        }
        return false
    }

    static func path(_ text: String) -> FilePath {
        FilePath(absolute: Array(text.utf8))!
    }

    static func isFailed(_ row: OpenFiles.Row?) -> Bool {
        if case .unsent(.failed)? = row?.state {
            return true
        }
        return false
    }

    // Tells whether a request would change something on the server.
    static func changes(_ request: Request) -> Bool {
        switch request {
        case .write, .rename, .remove, .extended, .setStat, .fileSetStat, .makeDirectory, .removeDirectory:
            true
        case .open(_, _, let flags, _):
            flags.contains(.write) || flags.contains(.create)
        default:
            false
        }
    }

    /// Another server in memory with the file of the bench as another one changed it, and a session to it.
    static func otherServer() throws -> (server: MemorySFTPServer, session: SFTPSession) {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(
            .file(.init(data: Array("theirs\n".utf8), permissions: 0o640, owner: .init(userID: 33, groupID: 33), modified: 1_700_000_100)),
            at: "/srv/nginx.conf"
        )
        return (server, try SFTPSession(transport: server.transport()))
    }

    /// Holds a look of a copy while it clones, once armed, until opened.
    final class Hold: Sendable {
        private let armed = OSAllocatedUnfairLock(initialState: false)
        private let entered = Latch<Bool>()
        private let released = Latch<Bool>()

        func arm() {
            armed.withLock { $0 = true }
        }

        /// Called while the copy clones: waits there, once, if armed.
        func pass() {
            guard armed.withLock({ was in defer { was = false }; return was }) else {
                return
            }
            entered.set(true)
            _ = released.wait(until: Date().addingTimeInterval(30))
        }

        var isEntered: Bool {
            entered.wait(until: Date()) == true
        }

        func open() {
            released.set(true)
        }
    }

    // Waits until nothing holds the lock of a copy, as a process another test forks may for a moment.
    static func waitUntilLoose(_ copy: URL) -> Bool {
        EditFixtures.eventually {
            let lock = open(copy.appendingPathComponent("lock").path, O_RDWR | O_CLOEXEC)
            guard lock >= 0 else {
                return false
            }
            defer { close(lock) }
            return flock(lock, LOCK_EX | LOCK_NB) == 0
        }
    }

    // MARK: - Opening

    @Test("Opens a text file of the server: its row downloads, then is open, and the editor is asked to open its copy, which holds the file")
    func opensTextFile() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "server {}\n")
        bench.server.holdsFirstRead = true

        let opening = Task { await bench.open(["nginx.conf"]) }

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .downloading(0, of: 10) && bench.server.heldCount == 1 })
        bench.transport.release(bench.server.takeHeld())
        await opening.value
        let row = try #require(bench.row("nginx.conf"))
        #expect(row.state == .open(uploaded: nil))
        #expect(row.uploadsOnSave)
        #expect(!row.hasChanges)
        #expect(row.folder == Self.path("/srv"))
        let path = try bench.copyPath("nginx.conf")
        #expect(bench.opened == [.editor(path: path)])
        #expect(EditFixtures.bytes(EditFixtures.url(path)) == Array("server {}\n".utf8))
        #expect(bench.lines.contains(#"Downloaded "/srv/nginx.conf" to a private copy (10 bytes)"#))
        #expect(bench.lines.contains(#"Opened "nginx.conf" in the editor"#))
        #expect(bench.files.unsentCount == 0)
        #expect(bench.copiesChanged > 0)
        await bench.clean()
    }

    @Test("Opens an image with Preview without looking at its bytes, and a file with the app chosen by hand, which the log names")
    func opensWithViewerOrApp() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("logo.png", bytes: [0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 0])
        bench.put("notes.txt", "notes\n")
        let app = URL(fileURLWithPath: "/Applications/Some Editor.app")

        await bench.open(["logo.png"])
        await bench.open(["notes.txt"], with: app)

        #expect(bench.opened == [.viewer(.preview, path: try bench.copyPath("logo.png")), .app(app, path: try bench.copyPath("notes.txt"))])
        #expect(bench.lines.contains(#"Opened "logo.png" with Preview"#))
        #expect(bench.lines.contains(#"Opened "notes.txt" with "/Applications/Some Editor.app""#))
        await bench.clean()
    }

    enum Many: CaseIterable, Sendable {
        case eleven, large, unknownSize
    }

    @Test("Asks before downloading eleven files at once, two that add up to more than 100 MiB, or one whose size is not known; keep downloads nothing, go downloads", arguments: Many.allCases)
    func asksBeforeOpeningMany(_ many: Many) async throws {
        let bench = try Bench()
        bench.connect()
        let names: [String]
        var sizes: [String: UInt64?]?
        let asked: OpenFiles.Question
        switch many {
        case .eleven:
            names = (0...10).map { "f\($0).txt" }
            names.forEach { bench.put($0, "x") }
            asked = .confirmOpen(count: 11, bytes: 11)
        case .large:
            names = ["a.txt", "b.txt"]
            names.forEach { bench.put($0, "x") }
            sizes = ["a.txt": 60 << 20, "b.txt": 60 << 20]
            asked = .confirmOpen(count: 2, bytes: 120 << 20)
        case .unknownSize:
            names = ["a.txt"]
            bench.put("a.txt", "x")
            sizes = ["a.txt": nil]
            asked = .confirmOpen(count: 1, bytes: nil)
        }

        await bench.open(names, sizes: sizes)
        #expect(bench.files.question == asked)
        bench.files.answer(.keep)

        #expect(bench.files.question == nil)
        #expect(bench.files.rows.isEmpty)
        #expect(bench.server.requests.isEmpty)
        await bench.open(names, sizes: sizes)
        #expect(bench.files.question == asked)
        bench.files.answer(.go)
        #expect(await Self.eventually {
            bench.files.rows.count == names.count && bench.files.rows.allSatisfy { $0.state == .open(uploaded: nil) }
        })
        #expect(await Self.eventually { bench.opened.count == names.count })
        await bench.clean()
    }

    @Test("Says a binary file cannot be opened, downloading only its start, and has it downloaded to this Mac when asked")
    func refusesBinaryFile() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("setup.pkg", bytes: [0x78, 0x61, 0x72, 0x21, 0, 1, 2])

        await bench.open(["setup.pkg"])

        #expect(bench.files.question == .cannotOpen(Fixtures.name("setup.pkg"), .notText))
        #expect(bench.files.rows.isEmpty)
        #expect(EditFixtures.entries(bench.store).isEmpty)
        #expect(bench.count { if case .read = $0 { true } else { false } } == 1)
        #expect(bench.lines.contains(#"Did not open "setup.pkg": not text"#))
        bench.files.answer(.downloadToMac)
        #expect(bench.files.question == nil)
        #expect(bench.downloads.map(\.names) == [[Fixtures.name("setup.pkg")]])
        #expect(bench.downloads.map(\.folder) == [Self.path("/srv")])
        await bench.clean()
    }

    @Test("Decides by what STAT says, whatever kind the row showed: a file with no extension opens, and a folder is refused")
    func decidesByStat() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("plain", "text\n")
        bench.server.put(.folder, at: "/srv/conf.d")

        await bench.open(["plain"], sizes: ["plain": nil, "conf.d": nil])
        #expect(bench.files.question == .confirmOpen(count: 1, bytes: nil))
        #expect(bench.files.questionRow == nil)
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.row("plain")?.state == .open(uploaded: nil) })
        await bench.open(["conf.d"], sizes: ["conf.d": 0])

        #expect(bench.files.question == .cannotOpen(Fixtures.name("conf.d"), .notRegularFile))
        #expect(bench.row("conf.d") == nil)
        await bench.clean()
    }

    @Test("Opens no more than 50 files in a window, and says how many were left out")
    func opensFiftyAtMost() async throws {
        let bench = try Bench()
        bench.connect()
        let names = (0...50).map { String(format: "f%02d.txt", $0) }
        names.forEach { bench.put($0, "x") }
        bench.put("x.txt", "x")

        await bench.open(names)
        #expect(bench.files.question == .tooMany(notOpened: 1))
        bench.files.answer(.keep)
        #expect(bench.files.question == .confirmOpen(count: 50, bytes: 50))
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.files.rows.count == 50 && bench.files.rows.allSatisfy { $0.state == .open(uploaded: nil) } })
        await bench.open(["x.txt"])

        #expect(bench.files.question == .tooMany(notOpened: 1))
        #expect(bench.files.rows.count == 50)
        #expect(bench.row("x.txt") == nil)
        #expect(bench.row("f50.txt") == nil)
        #expect(bench.lines.contains("Did not open 1 file: 50 files are open in this window"))
        await bench.clean()
    }

    @Test("Opens the copy there is for a file opened again, without downloading it; when the file changed on the server it asks: keep opens the copy, go downloads the new file in its place")
    func opensSameFileAgain() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let first = try bench.copyPath("nginx.conf")
        let openings = bench.openings

        await bench.open(["nginx.conf"])
        #expect(bench.opened == [.editor(path: first), .editor(path: first)])
        #expect(bench.openings == openings)
        #expect(bench.files.question == nil)
        bench.put("nginx.conf", "two, longer\n", modified: 1_700_000_100)
        await bench.open(["nginx.conf"])
        #expect(bench.files.question == .newerOnServer(Fixtures.name("nginx.conf"), unsent: false, size: 12))
        #expect(bench.opened.count == 2)
        bench.files.answer(.keep)
        #expect(await Self.eventually { bench.opened.count == 3 })
        #expect(bench.opened.last == .editor(path: first))
        await bench.open(["nginx.conf"])
        bench.files.answer(.go)

        #expect(await Self.eventually { bench.opened.count == 4 })
        let second = try bench.copyPath("nginx.conf")
        #expect(second != first)
        #expect(bench.opened.last == .editor(path: second))
        #expect(EditFixtures.bytes(EditFixtures.url(second)) == Array("two, longer\n".utf8))
        #expect(bench.files.rows.count == 1)
        #expect(EditFixtures.entries(bench.store).count == 1)
        #expect(!FileManager.default.fileExists(atPath: String(decoding: first, as: UTF8.self)))
        await bench.clean()
    }

    @Test("Never downloads the new file over a copy with changes, also one of the same size and another date: the question says so, and go opens the copy, downloading nothing")
    func keepsCopyWithChangesOverNewerFile() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.files.setUploadsOnSave(false, row: try bench.id("nginx.conf"))
        try bench.save("mine\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.uploadOff) })
        bench.put("nginx.conf", "two\n", modified: 1_700_000_100)

        await bench.open(["nginx.conf"])
        #expect(bench.files.question == .newerOnServer(Fixtures.name("nginx.conf"), unsent: true, size: 4))
        let openings = bench.openings
        bench.files.answer(.go)

        let path = try bench.copyPath("nginx.conf")
        #expect(await Self.eventually { bench.opened.count == 2 })
        #expect(bench.openings == openings)
        #expect(bench.opened.last == .editor(path: path))
        #expect(EditFixtures.bytes(EditFixtures.url(path)) == Array("mine\n".utf8))
        #expect(bench.text("/srv/nginx.conf") == "two\n")
        await bench.clean()
    }

    @Test("Says a file open in another window is open there, and keeps no second copy of it; once that window takes its row away or closes, it opens")
    func refusesFileOpenElsewhere() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        let other = bench.make(store: bench.store)
        other.connected(bench.session, server: bench.identity)
        await bench.open(["nginx.conf"])

        await other.open([Fixtures.name("nginx.conf")], in: Self.path("/srv"), sizes: [Fixtures.name("nginx.conf"): 4], with: nil)

        #expect(other.question == .openElsewhere(Fixtures.name("nginx.conf")))
        #expect(other.rows.isEmpty)
        #expect(bench.files.rows.count == 1)
        #expect(EditFixtures.entries(bench.store).count == 1)
        bench.files.remove(try bench.id("nginx.conf"))
        #expect(await Self.eventually { bench.files.rows.isEmpty })
        await other.open([Fixtures.name("nginx.conf")], in: Self.path("/srv"), sizes: [Fixtures.name("nginx.conf"): 4], with: nil)
        #expect(other.rows.map(\.state) == [.open(uploaded: nil)])
        await other.close()
        await bench.open(["nginx.conf"])
        #expect(bench.files.rows.map(\.state) == [.open(uploaded: nil)])
        await bench.clean()
    }

    @Test("Keeps the row, and says so in the log, when its app does not open the copy")
    func keepsRowWhenAppDoesNotOpen() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        bench.opens = false

        await bench.open(["nginx.conf"])

        #expect(bench.row("nginx.conf")?.state == .open(uploaded: nil))
        #expect(bench.lines.contains(#"Could not open "nginx.conf" in the editor"#))
        await bench.clean()
    }

    @Test("Says in the log when REALPATH took a file to another folder, uploads to the real file, and leaves the link a link")
    func followsRealPath() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n", in: "/etc/nginx")
        bench.server.put(.link(Array("/etc/nginx/nginx.conf".utf8)), at: "/srv/nginx.conf")

        await bench.open(["nginx.conf"], sizes: ["nginx.conf": 4])
        #expect(bench.lines.contains(#"REALPATH took "/srv/nginx.conf" to "/etc/nginx/nginx.conf""#))
        #expect(bench.row("nginx.conf")?.folder == Self.path("/srv"))
        try bench.save("two\n", to: "nginx.conf")

        #expect(await Self.eventually { bench.lines.contains(#"Uploaded "nginx.conf" to "/etc/nginx/nginx.conf" (4 bytes, replaced)"#) })
        #expect(bench.text("/etc/nginx/nginx.conf") == "two\n")
        #expect(bench.server.node(at: "/srv/nginx.conf") == .link(Array("/etc/nginx/nginx.conf".utf8)))
        await bench.clean()
    }

    @Test("Opens nothing without a folder of copies, says why, and has the files downloaded to this Mac when asked")
    func opensNothingWithoutStore() async throws {
        let bench = try Bench(withStore: false)
        bench.connect()
        bench.put("nginx.conf", "one\n")
        #expect(!bench.files.isAvailable)

        await bench.open(["nginx.conf"])

        #expect(bench.files.question == .editingUnavailable(count: 1))
        #expect(bench.server.requests.isEmpty)
        bench.files.answer(.downloadToMac)
        #expect(bench.downloads.map(\.names) == [[Fixtures.name("nginx.conf")]])
        await bench.clean()
    }

    @Test("Asks before opening a file larger than its row showed, with the size the server gives, and opens it when asked")
    func asksAboutLargerFile() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("big.txt", String(repeating: "a", count: 100))

        await bench.open(["big.txt"], sizes: ["big.txt": 4])

        #expect(bench.files.question == .tooLarge(Fixtures.name("big.txt"), size: 100))
        #expect(bench.files.rows.isEmpty)
        #expect(EditFixtures.entries(bench.store).isEmpty)
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.row("big.txt")?.state == .open(uploaded: nil) })
        #expect(EditFixtures.bytes(EditFixtures.url(try bench.copyPath("big.txt")))?.count == 100)
        await bench.clean()
    }

    // MARK: - Saving and uploading

    @Test("Uploads each save with Upload on Save on: the row uploads, then is open with the time of the upload, and the server has the new bytes with its permissions")
    func uploadsOnSave() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.server.holdsWrites = { _ in true }

        try bench.save("two\n", to: "nginx.conf")

        #expect(await Self.eventually { Self.isUploading(bench.row("nginx.conf")) && bench.server.heldCount == 1 })
        #expect(bench.row("nginx.conf")?.hasChanges == true)
        #expect(bench.files.unsentCount == 1)
        bench.server.holdsWrites = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await Self.eventually { Self.isUploaded(bench.row("nginx.conf")) })
        #expect(bench.text("/srv/nginx.conf") == "two\n")
        #expect(bench.file("/srv/nginx.conf")?.permissions == 0o640)
        #expect(bench.files.unsentCount == 0)
        #expect(bench.lines.contains(#"Uploaded "nginx.conf" to "/srv/nginx.conf" (4 bytes, replaced)"#))
        await bench.clean()
    }

    @Test("Tells how far an upload has gone: the bytes the server confirmed, of the size of the snapshot")
    func tellsUploadProgress() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("data.txt", "one\n")
        await bench.open(["data.txt"])
        bench.server.holdsWrites = { _ in true }
        let size = 3 * 32_768

        try FakeEditor.inPlace.save([UInt8](repeating: 0x61, count: size), to: try bench.copyPath("data.txt"))

        #expect(await Self.eventually { bench.server.heldCount == 3 })
        #expect(await Self.eventually { bench.row("data.txt")?.state == .uploading(0, of: UInt64(size)) })
        bench.server.holdsWrites = nil
        var held = bench.server.takeHeld()
        bench.transport.release([held.removeFirst()])
        #expect(await Self.eventually { bench.row("data.txt")?.state == .uploading(32_768, of: UInt64(size)) })
        bench.transport.release(held)
        #expect(await Self.eventually { Self.isUploaded(bench.row("data.txt")) })
        #expect(bench.file("/srv/data.txt")?.data.count == size)
        await bench.clean()
    }

    @Test("Says in the log when a save was written over the file of the server in place, the one way a cut leaves it halfway")
    func logsWrittenInPlace() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.server.keepsOwners = true

        try bench.save("two\n", to: "nginx.conf")

        #expect(await Self.eventually { Self.isUploaded(bench.row("nginx.conf")) })
        #expect(bench.text("/srv/nginx.conf") == "two\n")
        #expect(bench.lines.contains(
            #"Uploaded "nginx.conf" to "/srv/nginx.conf" (4 bytes, written over in place: the temporary file could not be used)"#
        ))
        await bench.clean()
    }

    @Test("Says a file is still being saved when its watch tells the editor has been writing without a pause, and uploads once it is quiet")
    func tellsStillSaving() async throws {
        let busy = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let bench = try Bench(makeWatch: { copy, onChange, onQuiet, onBusy in
            busy.withLock { $0 = onBusy }
            return EditWatch(copy, onChange: onChange, onQuiet: onQuiet, onBusy: onBusy)
        })
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let tell = try #require(busy.withLock { $0 })

        tell()

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .saving })
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { Self.isUploaded(bench.row("nginx.conf")) })
        #expect(bench.text("/srv/nginx.conf") == "two\n")
        await bench.clean()
    }

    @Test("Holds a save with Upload on Save off, keeps the switch in the record of its copy, and uploads the save when asked to upload now")
    func uploadsNowWithUploadOff() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let id = try bench.id("nginx.conf")

        bench.files.setUploadsOnSave(false, row: id)
        try bench.save("two\n", to: "nginx.conf")

        #expect(bench.row("nginx.conf")?.uploadsOnSave == false)
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.uploadOff) })
        #expect(try bench.record("nginx.conf").uploadsOnSave == false)
        #expect(bench.row("nginx.conf")?.hasChanges == true)
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        bench.files.uploadNow(id)
        #expect(await Self.eventually { Self.isUploaded(bench.row("nginx.conf")) })
        #expect(bench.text("/srv/nginx.conf") == "two\n")
        #expect(bench.row("nginx.conf")?.uploadsOnSave == false)
        await bench.clean()
    }

    @Test("Tells when a save gives a copy changes, and when another takes it back to the file as it was, with nothing uploaded")
    func tellsWhenChangesComeAndGo() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.files.setUploadsOnSave(false, row: try bench.id("nginx.conf"))
        let before = bench.copiesChanged

        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.row("nginx.conf")?.hasChanges == true })
        #expect(bench.copiesChanged == before + 1)
        try bench.save("one\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.row("nginx.conf")?.hasChanges == false })
        #expect(bench.copiesChanged == before + 2)
        #expect(bench.writes == 0)
        await bench.clean()
    }

    @Test("Asks before uploading over a file that changed on the server: keep leaves the changes waiting and turns the upload of the file off, go replaces it")
    func asksAboutChangedFile() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.put("nginx.conf", "theirs\n", modified: 1_700_000_100)

        try bench.save("mine\n", to: "nginx.conf")

        #expect(await Self.eventually { bench.files.question != nil })
        guard case .changedOnServer(let name, let mine, let theirs)? = bench.files.question else {
            Issue.record("not asked about the changed file: \(String(describing: bench.files.question))")
            await bench.clean()
            return
        }
        #expect(name == Fixtures.name("nginx.conf"))
        #expect(mine.size == 4 && mine.times?.modified == 1_700_000_000)
        #expect(theirs.size == 7 && theirs.times?.modified == 1_700_000_100)
        #expect(bench.row("nginx.conf")?.state == .unsent(.waitingAnswer))
        try bench.save("mine\n\n", to: "nginx.conf")
        try? await Task.sleep(for: .milliseconds(700))
        #expect(bench.lines.count { $0.hasPrefix(#"Did not upload "nginx.conf": it changed"#) } == 1)
        try bench.save("mine\n", to: "nginx.conf")
        bench.files.answer(.keep)
        #expect(await Self.eventually { (try? bench.record("nginx.conf").uploadsOnSave) == false })
        #expect(bench.row("nginx.conf")?.state == .unsent(.uploadOff))
        #expect(bench.row("nginx.conf")?.uploadsOnSave == false)
        #expect(bench.text("/srv/nginx.conf") == "theirs\n")
        bench.files.uploadNow(try bench.id("nginx.conf"))
        #expect(await Self.eventually { bench.files.question != nil })
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "mine\n" })
        #expect(await Self.eventually { Self.isUploaded(bench.row("nginx.conf")) })
        await bench.clean()
    }

    @Test("Says the upload is off once answered «Don't upload», with no question left; the next save uploads nothing by itself, and Upload Now asks again")
    func dontUploadTurnsUploadOff() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.put("nginx.conf", "theirs\n", modified: 1_700_000_100)
        try bench.save("mine\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.files.question != nil })

        bench.files.answer(.keep)

        #expect(bench.files.question == nil)
        #expect(bench.row("nginx.conf")?.state == .unsent(.uploadOff))
        try bench.save("mine again\n", to: "nginx.conf")
        try? await Task.sleep(for: .milliseconds(700))
        #expect(bench.files.question == nil)
        #expect(bench.row("nginx.conf")?.state == .unsent(.uploadOff))
        #expect(bench.text("/srv/nginx.conf") == "theirs\n")
        bench.files.uploadNow(try bench.id("nginx.conf"))
        #expect(await Self.eventually {
            if case .changedOnServer? = bench.files.question {
                return true
            }
            return false
        })
        #expect(bench.row("nginx.conf")?.state == .unsent(.waitingAnswer))
        #expect(bench.text("/srv/nginx.conf") == "theirs\n")
        await bench.clean()
    }

    @Test("Asks before uploading an empty copy over a file that was not empty, and uploads it when asked")
    func asksAboutEmptiedFile() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])

        try bench.save("", to: "nginx.conf")

        #expect(await Self.eventually { bench.files.question == .emptied(Fixtures.name("nginx.conf")) })
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "" })
        await bench.clean()
    }

    @Test("Asks before making again a file gone from the server, and makes it with the permissions it had")
    func asksAboutGoneFile() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n", permissions: 0o604)
        await bench.open(["nginx.conf"])
        bench.server.remove(at: "/srv/nginx.conf")

        try bench.save("two\n", to: "nginx.conf")

        #expect(await Self.eventually { bench.files.question == .goneFromServer(Fixtures.name("nginx.conf")) })
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "two\n" && Self.isUploaded(bench.row("nginx.conf")) })
        #expect(bench.file("/srv/nginx.conf")?.permissions == 0o604)
        await bench.clean()
    }

    @Test("Never uploads over what is now a folder on the server: the question has no way to upload, and the file waits with its upload off")
    func neverUploadsOverFolder() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.server.remove(at: "/srv/nginx.conf")
        bench.server.put(.folder, at: "/srv/nginx.conf")

        try bench.save("two\n", to: "nginx.conf")

        #expect(await Self.eventually { bench.files.question == .notAFile(Fixtures.name("nginx.conf")) })
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.row("nginx.conf")?.uploadsOnSave == false })
        #expect(bench.row("nginx.conf")?.state == .unsent(.uploadOff))
        #expect(bench.server.node(at: "/srv/nginx.conf") == .folder)
        #expect(bench.writes == 0)
        await bench.clean()
    }

    @Test("Looks again once an upload ends when the editor saved during it: the last save reaches the server")
    func looksAgainAfterUpload() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.server.holdsWrites = { _ in true }
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { Self.isUploading(bench.row("nginx.conf")) && bench.server.heldCount == 1 })

        try bench.save("three\n", to: "nginx.conf")
        try? await Task.sleep(for: .milliseconds(700))
        bench.server.holdsWrites = nil
        bench.transport.release(bench.server.takeHeld())

        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "three\n" && Self.isUploaded(bench.row("nginx.conf")) })
        await bench.clean()
    }

    @Test("Holds a save made without a connection, still watching, and uploads it by itself once connected to the same server")
    func uploadsOnceConnectedAgain() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.lose()

        try bench.save("two\n", to: "nginx.conf")

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.offline) })
        #expect(bench.files.unsentCount == 1)
        try bench.connectAgain()
        #expect(await Self.eventually { Self.isUploaded(bench.row("nginx.conf")) })
        #expect(bench.text("/srv/nginx.conf") == "two\n")
        await bench.clean()
    }

    @Test("Follows up an upload cut by a lost connection once connected again, and then uploads the save made meanwhile")
    func followsUpCutUpload() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.server.holdsWrites = { _ in true }
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { Self.isUploading(bench.row("nginx.conf")) && bench.server.heldCount == 1 })

        bench.lose()
        bench.server.holdsWrites = nil
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.offline) })
        guard case .uploading = try bench.record("nginx.conf").state else {
            Issue.record("the record does not say an upload began")
            await bench.clean()
            return
        }
        try bench.save("three\n", to: "nginx.conf")
        try? await Task.sleep(for: .milliseconds(500))
        try bench.connectAgain()

        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "three\n" && Self.isUploaded(bench.row("nginx.conf")) })
        #expect(bench.files.question == nil)
        #expect(bench.server.paths.filter { $0.hasSuffix(".part") }.isEmpty)
        await bench.clean()
    }

    @Test("Asks before uploading anything to the same account presenting another key; keep holds the changes as of another server")
    func asksAboutOtherKey() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.lose()
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.offline) })

        try bench.connectAgain(as: try EditFixtures.identity(fingerprint: EditFixtures.otherFingerprint))

        #expect(await Self.eventually { bench.files.question == .otherKey(count: 1, keyKnown: true) })
        #expect(bench.row("nginx.conf")?.state == .unsent(.waitingAnswer))
        bench.files.answer(.keep)
        #expect(bench.row("nginx.conf")?.state == .unsent(.otherServer))
        try bench.save("three\n", to: "nginx.conf")
        try? await Task.sleep(for: .milliseconds(700))
        #expect(bench.files.question == nil)
        #expect(bench.lines.count { $0.hasPrefix("The server presents another key") } == 1)
        #expect(bench.row("nginx.conf")?.state == .unsent(.otherServer))
        #expect(bench.writes == 0)
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        await bench.clean()
    }

    @Test("Takes the key the server presents now when told to, keeps it in the record of the copy, and uploads")
    func takesOtherKeyWhenTold() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.lose()
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.offline) })
        let other = try EditFixtures.identity(fingerprint: EditFixtures.otherFingerprint)

        try bench.connectAgain(as: other)
        #expect(await Self.eventually { bench.files.question == .otherKey(count: 1, keyKnown: true) })
        bench.files.answer(.go)

        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "two\n" })
        #expect(try bench.record("nginx.conf").server == other)
        await bench.clean()
    }

    @Test("Asks before uploading when the connection learned no key of the server, and once told, uploads that file for the rest of the connection")
    func asksWithoutKnownKey() async throws {
        let bench = try Bench()
        let unknown = try EditFixtures.identity(fingerprint: nil)
        bench.connect(as: unknown)
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])

        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.files.question == .otherKey(count: 1, keyKnown: false) })
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "two\n" && Self.isUploaded(bench.row("nginx.conf")) })
        try bench.save("three\n", to: "nginx.conf")

        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "three\n" })
        #expect(bench.files.question == nil)
        await bench.clean()
    }

    @Test("Keeps in the record the key it knew when told to take a server that presents none, and uploads")
    func keepsKnownKey() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.lose()
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.offline) })

        try bench.connectAgain(as: try EditFixtures.identity(fingerprint: nil))
        #expect(await Self.eventually { bench.files.question == .otherKey(count: 1, keyKnown: false) })
        bench.files.answer(.go)

        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "two\n" && Self.isUploaded(bench.row("nginx.conf")) })
        #expect(try bench.record("nginx.conf").server == bench.identity)
        await bench.clean()
    }

    @Test("Holds changes as of another server when connected to another account, without asking or uploading")
    func holdsChangesForOtherAccount() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.lose()
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.offline) })

        try bench.connectAgain(as: try EditFixtures.identity("root@db:22"))

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.otherServer) })
        try? await Task.sleep(for: .milliseconds(500))
        #expect(bench.files.question == nil)
        #expect(bench.writes == 0)
        await bench.clean()
    }

    @Test("Tells the account each row is of: the one it was opened from, whatever the window is connected to now")
    func tellsAccountOfRows() async throws {
        let bench = try Bench()
        let db = try EditFixtures.identity("root@db:22")
        let loose = try EditFixtures.copy(in: bench.store, "a.conf", server: db)
        let folder = EditFixtures.folder(of: loose)
        loose.release()
        #expect(Self.waitUntilLoose(folder))
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.lose()

        try bench.connectAgain(as: db)

        #expect(await Self.eventually { bench.files.rows.count == 2 })
        #expect(bench.row("nginx.conf")?.account == bench.identity.account)
        #expect(bench.row("a.conf")?.account == db.account)
        await bench.clean()
    }

    @Test("Gathers the loose copies of its server when connected: one at its base opens and is watched, one with changes waits as from before; none of another server or held by another window")
    func gathersLooseCopies() async throws {
        let bench = try Bench()
        let holder = try EditFixtures.store(bench.parent)
        let atBase = try EditFixtures.copy(in: bench.store, "a.conf")
        let changed = try EditFixtures.copy(in: bench.store, "b.conf")
        try Data("changed".utf8).write(to: EditFixtures.file(of: changed))
        let otherServer = try EditFixtures.copy(in: bench.store, "c.conf", server: try EditFixtures.identity("root@db:22"))
        let held = try EditFixtures.copy(in: holder, "d.conf")
        defer { held.release() }
        let loose = [atBase, changed, otherServer].map(EditFixtures.folder(of:))
        [atBase, changed, otherServer].forEach { $0.release() }
        #expect(loose.allSatisfy(Self.waitUntilLoose))
        for name in ["a.conf", "b.conf", "d.conf"] {
            bench.put(name, "hola", in: "/etc/nginx", permissions: 0o644, modified: 2)
        }

        bench.connect()

        #expect(await Self.eventually { bench.files.rows.count == 2 })
        #expect(Set(bench.files.rows.map(\.name)) == [Fixtures.name("a.conf"), Fixtures.name("b.conf")])
        #expect(bench.row("a.conf")?.state == .open(uploaded: nil))
        #expect(bench.row("a.conf")?.folder == Self.path("/etc/nginx"))
        #expect(bench.row("b.conf")?.state == .unsent(.fromBefore))
        #expect(bench.files.unsentCount == 1)
        try bench.save("nuevo", to: "a.conf")
        try bench.save("changed again", to: "b.conf")
        #expect(await Self.eventually { bench.text("/etc/nginx/a.conf") == "nuevo" })
        try? await Task.sleep(for: .milliseconds(700))
        #expect(bench.text("/etc/nginx/b.conf") == "hola")
        #expect(bench.row("b.conf")?.state == .unsent(.fromBefore))
        bench.files.uploadNow(try bench.id("b.conf"))
        #expect(await Self.eventually { bench.text("/etc/nginx/b.conf") == "changed again" })
        #expect(await Self.eventually { Self.isUploaded(bench.row("b.conf")) })
        await bench.clean()
    }

    @Test("Opens nothing without a connection, and says so; a file open already opens its copy")
    func opensNothingWithoutConnection() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        bench.put("other.conf", "two\n")
        await bench.open(["nginx.conf"])
        let path = try bench.copyPath("nginx.conf")
        bench.lose()
        let requests = bench.server.requests.count

        await bench.open(["nginx.conf", "other.conf"])

        #expect(bench.files.rows.map(\.name) == [Fixtures.name("nginx.conf")])
        #expect(bench.opened == [.editor(path: path), .editor(path: path)])
        #expect(bench.lines.contains("Did not open 1 file: not connected"))
        #expect(bench.server.requests.count == requests)
        await bench.clean()
    }

    @Test("Takes a file whose size was not shown as 100 MiB at most, and asks with the size the server gives when it says more, downloading nothing")
    func limitsUnknownSize() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("a.txt", "x")
        bench.server.claimedSize = 200 << 20

        await bench.open(["a.txt"], sizes: ["a.txt": nil])
        bench.files.answer(.go)

        #expect(await Self.eventually { bench.files.question == .tooLarge(Fixtures.name("a.txt"), size: 200 << 20) })
        #expect(bench.count { if case .read = $0 { true } else { false } } == 1)
        #expect(EditFixtures.entries(bench.store).isEmpty)
        #expect(bench.files.rows.isEmpty)
        await bench.clean()
    }

    @Test("Opens the copy there is when the same real file is opened by another path, keeping one row and one copy")
    func opensSameRealFileOnce() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n", in: "/etc/nginx")
        bench.server.put(.link(Array("/etc/nginx/nginx.conf".utf8)), at: "/srv/nginx.conf")
        await bench.open(["nginx.conf"], in: "/etc/nginx")
        let path = try bench.copyPath("nginx.conf")

        await bench.open(["nginx.conf"], sizes: ["nginx.conf": 4])

        #expect(bench.files.rows.count == 1)
        #expect(bench.opened == [.editor(path: path), .editor(path: path)])
        #expect(EditFixtures.entries(bench.store).count == 1)
        await bench.clean()
    }

    @Test("Downloads a new copy for a file of another account at the same path, and leaves the copy of the first one alone")
    func opensSamePathOfOtherAccount() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let first = try bench.copyPath("nginx.conf")
        bench.lose()

        try bench.connectAgain(as: try EditFixtures.identity("root@db:22"))
        await bench.open(["nginx.conf"])

        #expect(bench.files.rows.count == 2)
        #expect(bench.opened.count == 2)
        #expect(bench.opened.last != .editor(path: first))
        #expect(EditFixtures.entries(bench.store).count == 2)
        await bench.clean()
    }

    @Test("Stops the download of a row taken away, reading nothing more, and keeps no copy of it")
    func stopsDownloadOfRemovedRow() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        bench.server.holdsFirstRead = true
        let opening = Task { await bench.open(["nginx.conf"]) }
        #expect(await Self.eventually { bench.server.heldCount == 1 })

        bench.files.remove(try bench.id("nginx.conf"))
        #expect(bench.files.rows.isEmpty)
        bench.transport.release(bench.server.takeHeld())
        await opening.value

        #expect(bench.files.rows.isEmpty)
        #expect(bench.opened.isEmpty)
        #expect(EditFixtures.entries(bench.store).isEmpty)
        #expect(bench.count { if case .read = $0 { true } else { false } } == 1)
        await bench.clean()
    }

    @Test("Keeps the copy saved while the new file was downloading, and drops the new one")
    func keepsCopySavedDuringDownloadAgain() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let path = try bench.copyPath("nginx.conf")
        bench.put("nginx.conf", "two, longer\n", modified: 1_700_000_100)
        await bench.open(["nginx.conf"])
        #expect(bench.files.question == .newerOnServer(Fixtures.name("nginx.conf"), unsent: false, size: 12))
        bench.server.holdsReads = { _ in true }

        bench.files.answer(.go)
        #expect(await Self.eventually { bench.server.heldCount == 1 })
        try bench.save("mine\n", to: "nginx.conf")
        bench.server.holdsReads = nil
        bench.transport.release(bench.server.takeHeld())

        #expect(await Self.eventually { bench.lines.contains(#"Kept the copy of "nginx.conf": it was saved meanwhile"#) })
        #expect(try bench.copyPath("nginx.conf") == path)
        #expect(EditFixtures.bytes(EditFixtures.url(path)) == Array("mine\n".utf8))
        #expect(await Self.eventually { EditFixtures.entries(bench.store).count == 1 })
        await bench.clean()
    }

    @Test("Leaves to the person a copy a window of before left uploading, and asks before uploading it again when the file of the server is neither as before nor as after")
    func asksAboutUploadCutShort() async throws {
        let bench = try Bench()
        let copy = try EditFixtures.copy(in: bench.store, "x.conf")
        #expect(try copy.snapshot() == .taken(size: 4))
        var record = copy.record
        record.state = .uploading(before: record.remote, after: FileAttributes(size: 4, times: .init(accessed: 9, modified: 9)))
        try copy.save(record)
        let folder = EditFixtures.folder(of: copy)
        copy.release()
        #expect(Self.waitUntilLoose(folder))
        bench.put("x.conf", "hol", in: "/etc/nginx", permissions: 0o644, modified: 7)

        bench.connect()

        #expect(await Self.eventually { bench.row("x.conf")?.state == .unsent(.fromBefore) })
        try? await Task.sleep(for: .milliseconds(500))
        #expect(bench.files.question == nil)
        #expect(bench.text("/etc/nginx/x.conf") == "hol")
        bench.files.uploadNow(try bench.id("x.conf"))
        #expect(await Self.eventually { bench.files.question == .cutShort(Fixtures.name("x.conf")) })
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.text("/etc/nginx/x.conf") == "hola" })
        #expect(await Self.eventually { Self.isUploaded(bench.row("x.conf")) })
        await bench.clean()
    }

    @Test("Forgets the questions about the server when the connection ends, so none is answered for another connection")
    func forgetsQuestionsWhenConnectionEnds() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.put("nginx.conf", "theirs\n", modified: 1_700_000_100)
        try bench.save("mine\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.files.question != nil })

        bench.lose()

        #expect(bench.files.question == nil)
        #expect(bench.row("nginx.conf")?.state == .unsent(.offline))
        bench.files.answer(.go)
        try bench.connectAgain()
        #expect(await Self.eventually { bench.files.question != nil })
        #expect(bench.text("/srv/nginx.conf") == "theirs\n")
        await bench.clean()
    }

    @Test("Says the file is missing from its copy, touches nothing on the server, and goes on once it is back")
    func tellsMissingFile() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let file = EditFixtures.url(try bench.copyPath("nginx.conf"))

        try FileManager.default.removeItem(at: file)

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .missing })
        try? await Task.sleep(for: .milliseconds(500))
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        #expect(bench.writes == 0)
        try Data("back\n".utf8).write(to: file)
        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "back\n" && Self.isUploaded(bench.row("nginx.conf")) })
        await bench.clean()
    }

    @Test("Stops what runs when the connection ends, before its session closes, and holds the changes until there is one")
    func stopsUploadWhenConnectionEnds() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.server.holdsWrites = { _ in true }
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { Self.isUploading(bench.row("nginx.conf")) && bench.server.heldCount == 1 })

        bench.files.connectionLost()

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.offline) })
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        bench.server.holdsWrites = nil
        await bench.clean()
    }

    @Test("Stops the upload of a row whose changes are discarded, then removes its copy")
    func discardsDuringUpload() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let folder = try bench.copyFolder("nginx.conf")
        bench.server.holdsWrites = { _ in true }
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { Self.isUploading(bench.row("nginx.conf")) && bench.server.heldCount == 1 })

        bench.files.remove(try bench.id("nginx.conf"))
        #expect(bench.files.question == .discard(Fixtures.name("nginx.conf")))
        bench.files.answer(.go)

        #expect(bench.files.rows.isEmpty)
        #expect(await Self.eventually { !FileManager.default.fileExists(atPath: folder.path) })
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        bench.server.holdsWrites = nil
        await bench.clean()
    }

    // MARK: - Removing

    @Test("Removes the copy of a row at its base when taken away; asks before discarding one with changes, or one saved but not yet looked at, which does not upload by itself while asked: keep leaves it and its save goes as any other, go removes it")
    func removesRows() async throws {
        let bench = try Bench()
        bench.connect()
        for name in ["a.conf", "b.conf", "c.conf"] {
            bench.put(name, "one\n")
        }
        await bench.open(["a.conf", "b.conf", "c.conf"])
        let (a, b, c) = (try bench.copyFolder("a.conf"), try bench.copyFolder("b.conf"), try bench.copyFolder("c.conf"))

        bench.files.remove(try bench.id("a.conf"))
        #expect(await Self.eventually { bench.row("a.conf") == nil && !FileManager.default.fileExists(atPath: a.path) })
        bench.files.setUploadsOnSave(false, row: try bench.id("b.conf"))
        try bench.save("mine\n", to: "b.conf")
        #expect(await Self.eventually { bench.row("b.conf")?.state == .unsent(.uploadOff) })
        bench.files.remove(try bench.id("b.conf"))
        #expect(bench.files.question == .discard(Fixtures.name("b.conf")))
        #expect(bench.files.questionRow?.name == Fixtures.name("b.conf"))
        bench.files.answer(.keep)
        #expect(bench.row("b.conf") != nil)
        #expect(FileManager.default.fileExists(atPath: b.path))
        bench.files.remove(try bench.id("b.conf"))
        bench.files.answer(.go)
        #expect(await Self.eventually { bench.row("b.conf") == nil && !FileManager.default.fileExists(atPath: b.path) })
        try bench.save("unseen\n", to: "c.conf")
        bench.files.remove(try bench.id("c.conf"))

        #expect(await Self.eventually { bench.files.question == .discard(Fixtures.name("c.conf")) })
        #expect(await Self.eventually { bench.row("c.conf")?.hasChanges == true })
        try? await Task.sleep(for: .milliseconds(700))
        #expect(bench.text("/srv/c.conf") == "one\n")
        #expect(bench.writes == 0)
        #expect(FileManager.default.fileExists(atPath: c.path))
        bench.files.answer(.keep)
        #expect(await Self.eventually { bench.text("/srv/c.conf") == "unseen\n" })
        #expect(bench.row("c.conf") != nil)
        #expect(bench.text("/srv/b.conf") == "one\n")
        await bench.clean()
    }

    @Test("Takes away the row of a copy it cannot remove and leaves the copy in its folder, where a save made meanwhile stays")
    func leavesACopyItCouldNotRemove() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let id = try bench.id("nginx.conf")
        let folder = try bench.copyFolder("nginx.conf")
        let files = folder.appendingPathComponent("file")
        defer {
            chmod(folder.path, 0o700)
            chmod(files.path, 0o700)
        }
        #expect(chmod(files.path, 0o500) == 0)
        #expect(chmod(folder.path, 0o500) == 0)

        bench.files.remove(id)

        #expect(await Self.eventually { bench.lines.contains { $0.hasPrefix(#"Could not remove the copy of "nginx.conf""#) } })
        #expect(await Self.eventually { bench.row("nginx.conf") == nil })
        #expect(chmod(folder.path, 0o700) == 0)
        #expect(chmod(files.path, 0o700) == 0)
        let file = files.appendingPathComponent("nginx.conf")
        try Data("unseen\n".utf8).write(to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "unseen\n")
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        let taken = EditFixtures.takeLoose(1, of: bench.identity, from: bench.store)
        defer { taken.forEach { $0.release() } }
        #expect(taken.map(\.record.name) == [Fixtures.name("nginx.conf")])
        await bench.clean()
    }

    // MARK: - Closing

    @Test("Lets go of every copy at closing, removing none: one at its base, one with changes and one uploading, which another store then takes")
    func closesWithoutRemoving() async throws {
        let bench = try Bench()
        bench.connect()
        for name in ["a.conf", "b.conf", "c.conf"] {
            bench.put(name, "one\n")
        }
        await bench.open(["a.conf", "b.conf", "c.conf"])
        bench.files.setUploadsOnSave(false, row: try bench.id("b.conf"))
        try bench.save("mine\n", to: "b.conf")
        #expect(await Self.eventually { bench.row("b.conf")?.state == .unsent(.uploadOff) })
        bench.server.holdsWrites = { _ in true }
        try bench.save("mine\n", to: "c.conf")
        #expect(await Self.eventually { Self.isUploading(bench.row("c.conf")) && bench.server.heldCount == 1 })
        #expect(bench.files.unsentCount == 2)

        await bench.files.close()

        #expect(bench.files.rows.isEmpty)
        #expect(bench.files.unsentCount == 0)
        #expect(EditFixtures.entries(bench.store).count == 3)
        let other = try EditFixtures.store(bench.parent)
        let taken = EditFixtures.takeLoose(3, of: bench.identity, from: other)
        defer { taken.forEach { $0.release() } }
        #expect(taken.count == 3)
        #expect(taken.contains { if case .uploading = $0.record.state { $0.record.name == Fixtures.name("c.conf") } else { false } })
        bench.server.holdsWrites = nil
        await bench.clean()
    }

    @Test("Cancels a watch from the main thread while it tells of a save, without either waiting for the other")
    func cancelsWatchWhileItTells() async throws {
        let entered = OSAllocatedUnfairLock(initialState: false)
        let bench = try Bench(makeWatch: { copy, onChange, onQuiet, onBusy in
            EditWatch(copy, onChange: onChange, onQuiet: onQuiet, onBusy: onBusy, beforeQuiet: {
                entered.withLock { $0 = true }
                FakeEditor.sleep(.milliseconds(500))
            })
        })
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        try bench.save("two\n", to: "nginx.conf")
        #expect(await Self.eventually { entered.withLock { $0 } })

        await bench.files.close()

        #expect(bench.files.rows.isEmpty)
        #expect(EditFixtures.entries(bench.store).count == 1)
        await bench.clean()
    }

    @Test("Stops within its time at closing while a server does not answer a download, and lets go of the copies only once the connection is gone")
    func stopsWithinItsTimeAtClosing() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("a.conf", "one\n")
        bench.put("b.conf", "two\n")
        await bench.open(["a.conf"])
        let stuck = Array("/srv/b.conf".utf8)
        bench.server.holdsReplies = { if case .realPath(_, stuck) = $0 { true } else { false } }
        let opening = Task { await bench.open(["b.conf"]) }
        #expect(await Self.eventually { bench.server.heldCount == 1 })
        let other = try EditFixtures.store(bench.parent)

        let ended = await bench.files.stop(atMost: 0.2)

        #expect(!ended)
        #expect(bench.server.heldCount == 1)
        #expect(other.takeLoose(of: bench.identity).isEmpty)
        bench.lose()
        await bench.files.finishClosing()
        await opening.value
        let taken = EditFixtures.takeLoose(1, of: bench.identity, from: other)
        defer { taken.forEach { $0.release() } }
        #expect(taken.map(\.record.name) == [Fixtures.name("a.conf")])
        #expect(EditFixtures.entries(bench.store).count == 1)
        bench.server.holdsReplies = nil
        await bench.clean()
    }

    @Test("Stops within its time at closing while a server does not answer the follow-up of an upload that was cut, and lets go of its copy once the connection is gone")
    func stopsACutUploadWithinItsTimeAtClosing() async throws {
        let bench = try Bench()
        let copy = try EditFixtures.copy(in: bench.store, "x.conf")
        #expect(try copy.snapshot() == .taken(size: 4))
        var record = copy.record
        record.state = .uploading(before: record.remote, after: FileAttributes(size: 4, times: .init(accessed: 9, modified: 9)))
        try copy.save(record)
        let folder = EditFixtures.folder(of: copy)
        copy.release()
        #expect(Self.waitUntilLoose(folder))
        bench.put("x.conf", "hol", in: "/etc/nginx", permissions: 0o644, modified: 7)
        let stuck = Array("/etc/nginx/x.conf".utf8)
        bench.server.holdsReplies = { if case .linkStat(_, stuck) = $0 { true } else { false } }
        bench.connect()
        #expect(await Self.eventually { bench.row("x.conf")?.state == .unsent(.fromBefore) })
        bench.files.uploadNow(try bench.id("x.conf"))
        #expect(await Self.eventually { bench.server.heldCount == 1 })
        let other = try EditFixtures.store(bench.parent)

        let ended = await bench.files.stop(atMost: 0.2)

        #expect(!ended)
        #expect(other.takeLoose(of: bench.identity).isEmpty)
        bench.lose()
        await bench.files.finishClosing()
        let taken = EditFixtures.takeLoose(1, of: bench.identity, from: other)
        defer { taken.forEach { $0.release() } }
        #expect(taken.count == 1)
        #expect(taken.contains { if case .uploading = $0.record.state { true } else { false } })
        #expect(bench.text("/etc/nginx/x.conf") == "hol")
        bench.server.holdsReplies = nil
        await bench.clean()
    }

    // MARK: - Uploads that fail

    @Test("Puts the record back when an upload fails without touching the server, so the next one asks about a file changed there and not about a cut")
    func failureThatTouchedNothingIsNoCut() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.server.refusesSettingDates = true

        try bench.save("mine\n", to: "nginx.conf")

        #expect(await Self.eventually { Self.isFailed(bench.row("nginx.conf")) })
        #expect(try bench.record("nginx.conf").state == .open)
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        #expect(!bench.server.paths.contains { $0.hasSuffix(".part") })
        bench.put("nginx.conf", "theirs\n", modified: 1_700_000_100)
        bench.files.uploadNow(try bench.id("nginx.conf"))
        #expect(await Self.eventually { bench.files.question != nil })
        guard case .changedOnServer? = bench.files.question else {
            Issue.record("not asked about the changed file: \(String(describing: bench.files.question))")
            await bench.clean()
            return
        }
        #expect(bench.text("/srv/nginx.conf") == "theirs\n")
        await bench.clean()
    }

    @Test("Never uploads later the snapshot of an upload that failed without touching the server, once the copy is saved back as it was")
    func neverUploadsAFailedSnapshotLater() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "good\n")
        await bench.open(["nginx.conf"])
        bench.server.refusesSettingDates = true
        try bench.save("oops\n", to: "nginx.conf")
        #expect(await Self.eventually { Self.isFailed(bench.row("nginx.conf")) })
        bench.server.refusesSettingDates = false

        try bench.save("good\n", to: "nginx.conf")

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .open(uploaded: nil) })
        try? await Task.sleep(for: .milliseconds(500))
        #expect(bench.count { if case .write(_, _, _, let data) = $0 { data == Array("oops\n".utf8) } else { false } } == 1)
        #expect(bench.text("/srv/nginx.conf") == "good\n")
        await bench.clean()
    }

    @Test("Leaves to the sweep a copy whose upload failed without touching the server, once it is saved back as it was")
    func sweepsACopyWhoseUploadTouchedNothing() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "good\n")
        await bench.open(["nginx.conf"])
        bench.server.refusesSettingDates = true
        try bench.save("oops\n", to: "nginx.conf")
        #expect(await Self.eventually { Self.isFailed(bench.row("nginx.conf")) })
        bench.files.setUploadsOnSave(false, row: try bench.id("nginx.conf"))
        try bench.save("good\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .open(uploaded: nil) })

        await bench.files.close()

        var removed = 0
        #expect(EditFixtures.eventually {
            removed += bench.store.sweep(now: Date().addingTimeInterval(EditStore.idleBeforeRemoval + 3_600)).removed
            return removed >= 1
        })
        #expect(EditFixtures.entries(bench.store).isEmpty)
        await bench.clean()
    }

    // MARK: - Answers and connections

    enum Elsewhere: CaseIterable, Sendable {
        case otherAccount, otherKey
    }

    static func identity(_ elsewhere: Elsewhere) throws -> ServerIdentity {
        switch elsewhere {
        case .otherAccount:
            try EditFixtures.identity("root@db:22")
        case .otherKey:
            try EditFixtures.identity(fingerprint: EditFixtures.otherFingerprint)
        }
    }

    @Test("Uploads nothing an answer asked for once the connection changed before the upload ran, to another account or another key", arguments: Elsewhere.allCases)
    func answerHoldsOnlyForItsConnection(_ elsewhere: Elsewhere) async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.put("nginx.conf", "theirs\n", modified: 1_700_000_100)
        try bench.save("mine\n", to: "nginx.conf")
        #expect(await Self.eventually { if case .changedOnServer? = bench.files.question { true } else { false } })
        let other = try Self.otherServer()

        bench.files.answer(.go)
        bench.lose()
        bench.files.connected(other.session, server: try Self.identity(elsewhere))

        #expect(await Self.eventually { bench.lines.contains(#"Did not upload "nginx.conf": the connection is not the one it was asked for"#) })
        #expect(!other.server.requests.contains(where: Self.changes))
        #expect(bench.row("nginx.conf")?.hasChanges == true)
        await bench.clean()
        other.session.close()
    }

    @Test("Uploads nothing an answer asked for while a look held its row, once the connection changed meanwhile", arguments: Elsewhere.allCases)
    func answerHoldsOnlyForItsConnectionBehindALook(_ elsewhere: Elsewhere) async throws {
        let hold = Hold()
        let bench = try Bench(makeWatch: { copy, onChange, onQuiet, onBusy in
            copy.whileCloning = { hold.pass() }
            return EditWatch(copy, onChange: onChange, onQuiet: onQuiet, onBusy: onBusy)
        })
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.put("nginx.conf", "theirs\n", modified: 1_700_000_100)
        try bench.save("mine\n", to: "nginx.conf")
        #expect(await Self.eventually { if case .changedOnServer? = bench.files.question { true } else { false } })
        let other = try Self.otherServer()
        hold.arm()
        try bench.save("mine again\n", to: "nginx.conf")
        #expect(await Self.eventually { hold.isEntered })

        bench.files.answer(.go)
        bench.lose()
        bench.files.connected(other.session, server: try Self.identity(elsewhere))
        hold.open()

        #expect(await Self.eventually { bench.lines.contains(#"Did not upload "nginx.conf": the connection is not the one it was asked for"#) })
        #expect(!other.server.requests.contains(where: Self.changes))
        #expect(bench.row("nginx.conf")?.hasChanges == true)
        await bench.clean()
        other.session.close()
    }

    // MARK: - Discarding an upload that was cut

    // Opens a file, saves it with its upload off, and starts an upload that the connection cuts: its temporary file stays on the server.
    static func cutUpload(on bench: Bench) async throws -> (id: OpenFiles.Row.ID, folder: URL) {
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let id = try bench.id("nginx.conf")
        let folder = try bench.copyFolder("nginx.conf")
        bench.files.setUploadsOnSave(false, row: id)
        try bench.save("two\n", to: "nginx.conf")
        #expect(await eventually { bench.row("nginx.conf")?.state == .unsent(.uploadOff) })
        bench.server.holdsWrites = { _ in true }
        bench.files.uploadNow(id)
        #expect(await eventually { isUploading(bench.row("nginx.conf")) && bench.server.heldCount == 1 })
        bench.transport.close()
        bench.files.connectionLost()
        bench.server.holdsWrites = nil
        #expect(await eventually { bench.row("nginx.conf")?.state == .unsent(.offline) })
        #expect(bench.server.paths.contains { $0.hasSuffix(".part") })
        return (id, folder)
    }

    @Test("Removes from the server the temporary file of an upload that was cut before discarding its copy, once connected again to the same server")
    func discardRemovesTheTemporaryFile() async throws {
        let bench = try Bench()
        let (id, folder) = try await Self.cutUpload(on: bench)
        try bench.connectAgain()
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.uploadOff) })

        bench.files.remove(id)
        #expect(bench.files.question == .discard(Fixtures.name("nginx.conf")))
        bench.files.answer(.go)

        #expect(await Self.eventually { !FileManager.default.fileExists(atPath: folder.path) })
        #expect(!bench.server.paths.contains { $0.hasSuffix(".part") })
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        #expect(!bench.lines.contains { $0.hasPrefix("The temporary file") })
        await bench.clean()
    }

    @Test("Discards the copy of an upload that was cut without a connection, and the log names the temporary file that may be left and its folder")
    func discardNamesTheTemporaryFileLeft() async throws {
        let bench = try Bench()
        let (id, folder) = try await Self.cutUpload(on: bench)
        let temporary = try #require(bench.server.paths.first { $0.hasSuffix(".part") })

        bench.files.remove(id)
        bench.files.answer(.go)

        #expect(await Self.eventually { !FileManager.default.fileExists(atPath: folder.path) })
        let name = String(temporary.dropFirst("/srv/".count))
        #expect(bench.lines.contains { $0.hasPrefix("The temporary file \"\(name)\"") && $0.hasSuffix(#"in "/srv" on the server"#) })
        #expect(bench.server.paths.contains(temporary))
        await bench.clean()
    }

    @Test("Leaves alone a symbolic link that has the name of the temporary file of an upload that was cut when it discards the copy, once connected again to the same server")
    func discardLeavesALinkWithTheTemporaryName() async throws {
        let bench = try Bench()
        let (id, folder) = try await Self.cutUpload(on: bench)
        let temporary = try #require(bench.server.paths.first { $0.hasSuffix(".part") })
        let link = MemorySFTPServer.Node.link(Array("/srv/elsewhere".utf8))
        bench.server.put(link, at: temporary)
        try bench.connectAgain()
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.uploadOff) })
        let removals = bench.count { if case .remove = $0 { true } else { false } }

        bench.files.remove(id)
        #expect(bench.files.question == .discard(Fixtures.name("nginx.conf")))
        bench.files.answer(.go)

        #expect(await Self.eventually { !FileManager.default.fileExists(atPath: folder.path) })
        #expect(bench.server.node(at: temporary) == link)
        #expect(bench.count { if case .remove = $0 { true } else { false } } == removals)
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        #expect(!bench.lines.contains { $0.hasPrefix("The temporary file") })
        await bench.clean()
    }

    // MARK: - Looks, saves and progress

    @Test("Looks at a copy from before once it watches it, so a save made before the watch began is not lost, and leaves it to the person as from before")
    func looksAtAdoptedCopyOnceWatched() async throws {
        let wrote = OSAllocatedUnfairLock(initialState: false)
        let bench = try Bench(makeWatch: { copy, onChange, onQuiet, onBusy in
            if !wrote.withLock({ done in defer { done = true }; return done }) {
                try? Data("changed\n".utf8).write(to: EditFixtures.file(of: copy))
            }
            return EditWatch(copy, onChange: onChange, onQuiet: onQuiet, onBusy: onBusy)
        })
        let copy = try EditFixtures.copy(in: bench.store, "a.conf")
        let folder = EditFixtures.folder(of: copy)
        copy.release()
        #expect(Self.waitUntilLoose(folder))
        bench.put("a.conf", "hola", in: "/etc/nginx", permissions: 0o644, modified: 2)

        bench.connect()

        #expect(await Self.eventually { bench.row("a.conf")?.state == .unsent(.fromBefore) })
        #expect(bench.row("a.conf")?.hasChanges == true)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(bench.writes == 0)
        #expect(bench.text("/etc/nginx/a.conf") == "hola")
        await bench.clean()
    }

    @Test("Takes a save made once a copy from before is watched as any other save, which uploads by itself")
    func uploadsASaveMadeOnceAnAdoptedCopyIsWatched() async throws {
        let wrote = OSAllocatedUnfairLock(initialState: false)
        let bench = try Bench(makeWatch: { copy, onChange, onQuiet, onBusy in
            let file = EditFixtures.file(of: copy)
            copy.whileCloning = {
                if !wrote.withLock({ done in defer { done = true }; return done }) {
                    try? Data("nuevo".utf8).write(to: file)
                }
            }
            return EditWatch(copy, onChange: onChange, onQuiet: onQuiet, onBusy: onBusy)
        })
        let copy = try EditFixtures.copy(in: bench.store, "a.conf")
        let folder = EditFixtures.folder(of: copy)
        copy.release()
        #expect(Self.waitUntilLoose(folder))
        bench.put("a.conf", "hola", in: "/etc/nginx", permissions: 0o644, modified: 2)

        bench.connect()

        #expect(await Self.eventually { bench.text("/etc/nginx/a.conf") == "nuevo" })
        #expect(await Self.eventually { Self.isUploaded(bench.row("a.conf")) })
        #expect(wrote.withLock { $0 })
        await bench.clean()
    }

    @Test("Hands the progress of a download that gets thousands of short reads to the window a batch at a time, the last one with every byte")
    func batchesTheProgressOfADownload() async throws {
        let bench = try Bench()
        bench.connect()
        let size = 4 << 20
        bench.put("big.txt", bytes: [UInt8](repeating: 0x61, count: size))
        bench.server.shortReads = true
        let started = Date()

        await bench.open(["big.txt"])

        let elapsed = Date().timeIntervalSince(started)
        let downloading = bench.states.filter { if case .downloading = $0 { true } else { false } }
        #expect(bench.count { if case .read = $0 { true } else { false } } > 2_000)
        #expect(downloading.count <= Int(elapsed * 10) + 5)
        #expect(downloading.last == .downloading(UInt64(size), of: UInt64(size)))
        #expect(bench.row("big.txt")?.state == .open(uploaded: nil))
        await bench.clean()
    }

    @Test("Takes a save it could not look at as changes, uploading nothing, until a look works again and uploads it")
    func takesAnUnreadableSaveAsChanges() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let file = EditFixtures.url(try bench.copyPath("nginx.conf"))
        defer { chmod(file.path, 0o600) }

        try bench.save("two\n", to: "nginx.conf")
        #expect(chmod(file.path, 0) == 0)

        #expect(await Self.eventually { Self.isFailed(bench.row("nginx.conf")) })
        #expect(bench.row("nginx.conf")?.hasChanges == true)
        #expect(bench.files.unsentCount == 1)
        #expect(bench.writes == 0)
        #expect(chmod(file.path, 0o600) == 0)
        #expect(await Self.eventually { bench.text("/srv/nginx.conf") == "two\n" && Self.isUploaded(bench.row("nginx.conf")) })
        await bench.clean()
    }

    @Test("Forgets a save it could not look at once a look finds the copy as its base again, so the next save waits only for its own reason")
    func forgetsAnUnreadableSaveOnceTheCopyIsItsBase() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.files.setUploadsOnSave(false, row: try bench.id("nginx.conf"))
        let file = EditFixtures.url(try bench.copyPath("nginx.conf"))
        defer { chmod(file.path, 0o600) }

        try bench.save("two\n", to: "nginx.conf")
        #expect(chmod(file.path, 0) == 0)
        #expect(await Self.eventually { Self.isFailed(bench.row("nginx.conf")) })
        #expect(chmod(file.path, 0o600) == 0)
        try bench.save("one\n", to: "nginx.conf")

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .open(uploaded: nil) })
        #expect(bench.row("nginx.conf")?.hasChanges == false)
        #expect(bench.files.unsentCount == 0)
        try bench.save("three\n", to: "nginx.conf")
        #expect(await Self.eventually { bench.row("nginx.conf")?.hasChanges == true })
        #expect(bench.row("nginx.conf")?.state == .unsent(.uploadOff))
        #expect(bench.writes == 0)
        await bench.clean()
    }

    @Test("Forgets a save it could not look at once a look finds changes, so the row says why it waits now")
    func forgetsAnUnreadableSaveOnceALookWorks() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        bench.files.setUploadsOnSave(false, row: try bench.id("nginx.conf"))
        let file = EditFixtures.url(try bench.copyPath("nginx.conf"))
        defer { chmod(file.path, 0o600) }

        try bench.save("two\n", to: "nginx.conf")
        #expect(chmod(file.path, 0) == 0)
        #expect(await Self.eventually { Self.isFailed(bench.row("nginx.conf")) })
        #expect(chmod(file.path, 0o600) == 0)
        try bench.save("three\n", to: "nginx.conf")

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .unsent(.uploadOff) })
        #expect(bench.writes == 0)
        await bench.clean()
    }

    @Test("Says a save may be under way from the first change its watch hears, before the copy is looked at, until a look finds it as it was")
    func tellsASaveUnderwayFromTheFirstChange() async throws {
        let calls = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let bench = try Bench(makeWatch: { copy, onChange, onQuiet, _ in
            calls.withLock { $0 = [onChange, onQuiet] }
            return EditWatch(copy, onQuiet: {}, onBusy: {})
        })
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let told = calls.withLock { $0 }
        try #require(told.count == 2)
        #expect(!bench.files.hasSaveUnderway)

        try bench.save("one\n", to: "nginx.conf")
        told[0]()

        #expect(await Self.eventually { bench.files.hasSaveUnderway })
        #expect(bench.row("nginx.conf")?.state == .open(uploaded: nil))
        told[1]()
        #expect(await Self.eventually { !bench.files.hasSaveUnderway })
        #expect(bench.writes == 0)
        await bench.clean()
    }

    @Test("Says a save is under way while the editor is still saving, also once a look asked for meanwhile saw through every change heard")
    func tellsASaveUnderwayWhileStillSaving() async throws {
        let calls = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let bench = try Bench(makeWatch: { copy, onChange, onQuiet, onBusy in
            calls.withLock { $0 = [onChange, onQuiet, onBusy] }
            return EditWatch(copy, onQuiet: {}, onBusy: {})
        })
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        let id = try bench.id("nginx.conf")
        let told = calls.withLock { $0 }
        try #require(told.count == 3)

        told[0]()
        #expect(await Self.eventually { bench.files.hasSaveUnderway })
        bench.files.uploadNow(id)
        #expect(await Self.eventually { !bench.files.hasSaveUnderway })
        told[2]()

        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .saving })
        #expect(bench.files.hasSaveUnderway)
        told[1]()
        #expect(await Self.eventually { bench.row("nginx.conf")?.state == .open(uploaded: nil) })
        #expect(!bench.files.hasSaveUnderway)
        #expect(bench.writes == 0)
        await bench.clean()
    }

    @Test("Asks with the new size before downloading again a file that grew past what opens without asking, or whose size is not known, reading nothing meanwhile", arguments: [true, false])
    func asksAboutTheSizeOfTheNewFile(known: Bool) async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        if known {
            bench.server.claimedSize = 120 << 20
        } else {
            bench.server.reportsSize = false
            bench.put("nginx.conf", "one\n", modified: 1_700_000_100)
        }
        let size: UInt64? = known ? 120 << 20 : nil
        await bench.open(["nginx.conf"])
        #expect(bench.files.question == .newerOnServer(Fixtures.name("nginx.conf"), unsent: false, size: size))
        let reads = bench.count { if case .read = $0 { true } else { false } }

        bench.files.answer(.go)

        #expect(bench.files.question == .tooLarge(Fixtures.name("nginx.conf"), size: size))
        #expect(bench.count { if case .read = $0 { true } else { false } } == reads)
        bench.files.answer(.keep)
        #expect(bench.files.question == nil)
        try? await Task.sleep(for: .milliseconds(300))
        #expect(bench.count { if case .read = $0 { true } else { false } } == reads)
        #expect(bench.files.rows.count == 1)
        await bench.clean()
    }

    @Test("Shows the real folder of a row opened through a link to a folder, and none for one opened where it is")
    func showsTheRealFolder() async throws {
        let bench = try Bench()
        bench.connect()
        bench.server.put(.folder, at: "/srv/releases")
        bench.server.put(.folder, at: "/srv/releases/41")
        bench.put("index.html", "<p>\n", in: "/srv/releases/41")
        bench.server.realPaths[Array("/srv/current/index.html".utf8)] = Array("/srv/releases/41/index.html".utf8)
        bench.put("plain.txt", "x\n")

        await bench.open(["index.html"], in: "/srv/current", sizes: ["index.html": 4])
        await bench.open(["plain.txt"])

        #expect(bench.row("index.html")?.folder == Self.path("/srv/current"))
        #expect(bench.row("index.html")?.realFolder == Self.path("/srv/releases/41"))
        #expect(bench.row("plain.txt")?.realFolder == nil)
        await bench.clean()
    }

    @Test("Opens what a viewer shows with its upload off, in the row and in the record, so that a save waits; a text file opens with it on")
    func opensViewerFilesWithUploadOff() async throws {
        let bench = try Bench()
        bench.connect()
        bench.put("logo.png", bytes: [0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 0])
        bench.put("notes.txt", "notes\n")

        await bench.open(["logo.png"])
        await bench.open(["notes.txt"])

        #expect(bench.row("logo.png")?.uploadsOnSave == false)
        #expect(try bench.record("logo.png").uploadsOnSave == false)
        #expect(bench.row("notes.txt")?.uploadsOnSave == true)
        #expect(try bench.record("notes.txt").uploadsOnSave == true)
        try FakeEditor.inPlace.save([0x89, 0x50, 0x4E, 0x47, 1, 1, 1, 1], to: try bench.copyPath("logo.png"))
        #expect(await Self.eventually { bench.row("logo.png")?.state == .unsent(.uploadOff) })
        #expect(bench.writes == 0)
        await bench.clean()
    }
}
