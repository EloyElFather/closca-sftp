// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Window model", .timeLimit(.minutes(1)))
@MainActor
struct WindowModelTests {
    @Test("Raises the open files a Mac app starts with, before any copy, when a window is made")
    func raisesTheOpenFileLimit() async {
        await #expect(processExitsWith: .success) {
            var limit = rlimit()
            getrlimit(RLIMIT_NOFILE, &limit)
            limit.rlim_cur = 256
            setrlimit(RLIMIT_NOFILE, &limit)
            await MainActor.run {
                let nowhere = "/nonexistent-\(UUID().uuidString)"
                let catalog = ServerCatalog(store: SiteStore(folder: URL(fileURLWithPath: nowhere)), sshFolder: nowhere, home: nowhere)
                _ = WindowModel(askpassURL: URL(fileURLWithPath: "/usr/bin/true"), knownHosts: .forTests, catalog: catalog)
            }
            exit(OpenFileLimit.current > 256 ? 0 : 1)
        }
    }

    private static func eventually(seconds: TimeInterval = 30, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @Test("Lists the home directory of this Mac in the local pane when it starts, with no connection")
    func starts() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)

        await window.start()

        let home = try #require(FilePath(absolute: Array(FileManager.default.homeDirectoryForCurrentUser.path.utf8)))
        #expect(window.local.path == home)
        #expect(window.local.isAttached)
        #expect(!window.remote.isAttached)
        #expect(window.connection.state == .disconnected)
        #expect(fake.arguments == nil)
        await window.close()
    }

    @Test("Opens the local folder it is given when it starts")
    func startsAtFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("window-start-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        FileManager.default.createFile(atPath: folder.appendingPathComponent("inside").path, contents: nil)
        let real = try #require(realpath(folder.path, nil))
        defer { free(real) }
        let path = try #require(FilePath(absolute: Array(String(cString: real).utf8)))
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), knownHosts: .forTests, catalog: temporary.catalog)

        await window.start(at: path)

        #expect(window.local.path == path)
        #expect(window.local.items.map(\.displayName) == ["inside"])
        #expect(window.local.failure == nil)
        await window.close()
    }

    @Test("Opens the home directory when the local folder it is given cannot be opened")
    func startsAtHomeInstead() async throws {
        let gone = try #require(FilePath(absolute: Array("/nonexistent-\(UUID().uuidString)".utf8)))
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), knownHosts: .forTests, catalog: temporary.catalog)

        await window.start(at: gone)

        let home = try #require(FilePath(absolute: Array(FileManager.default.homeDirectoryForCurrentUser.path.utf8)))
        #expect(window.local.path == home)
        #expect(window.local.failure == nil)
        #expect(!window.local.canGoBack)
        await window.close()
    }

    @Test("Leaves no ssh, no askpass socket and no worker thread behind once closed with a connection")
    func closes() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
        await window.start()
        await window.connection.connect(typed: "root@127.0.0.1:1")
        #expect(window.connection.state == .connected(target: "root@127.0.0.1:1"))
        let pid = try #require(fake.waitForStart())
        let variable = SSHCommand.askpassSocketVariable + "="
        let socket = try #require(fake.environment?.first { $0.hasPrefix(variable) }?.dropFirst(variable.count))

        await window.close()

        #expect(!FakeSSH.isRunning(pid))
        #expect(!FileManager.default.fileExists(atPath: String(socket)))
        #expect(!FileManager.default.fileExists(atPath: (String(socket) as NSString).deletingLastPathComponent))
        #expect(window.connection.state == .disconnected)
        #expect(!window.local.isAttached)
        #expect(await Self.eventually { window.localWorker.thread.isFinished && window.remoteWorker.thread.isFinished })
    }

    @Test("Tells while an operation runs in either pane")
    func tellsRunningOperation() async throws {
        let home = MemorySource.path("/h")
        let source = MemorySource(root: home)
        for index in 0..<2_000 {
            source.addFile("/h/big/f\(index)")
        }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: SSHCommand.executableURL, knownHosts: .forTests, localDirectory: source, catalog: temporary.catalog)
        await window.start()
        #expect(!window.hasRunningOperation)
        source.callDelay = 0.002

        let deleting = Task { await window.localOperations.delete([FileName(Array("big".utf8))!]) }

        #expect(await Self.eventually { window.hasRunningOperation })
        window.localOperations.stop()
        await deleting.value
        #expect(!window.hasRunningOperation)
        await window.close()
    }

    @Test("Writes the lines of the remote operations to the log of the connection, and not those of the local ones")
    func logsRemoteOperations() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), knownHosts: .forTests, catalog: temporary.catalog)

        window.remoteOperations.onLog?("Deleted 3")

        #expect(window.connection.log.lines.last.map { ($0.source, $0.text) } ?? (.command, "") == (.event, "Deleted 3"))
        #expect(window.localOperations.onLog == nil)
        await window.close()
    }

    @Test("Closes without waiting for a local pane whose disk does not answer")
    func closesWithLocalPaneStuck() async throws {
        let home = try #require(FilePath(absolute: Array("/stuck".utf8)))
        let source = ScriptedSource(home: home)
        source.set(home, [])
        let gate = source.hold(home, beforeBatch: 0)
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, localDirectory: source, catalog: temporary.catalog)
        let starting = Task { await window.start() }
        #expect(await Self.eventually { source.log.contains(.list(home)) })
        await window.connection.connect(typed: "root@127.0.0.1:1")
        let pid = try #require(fake.waitForStart())

        let closed = Latch<Bool>()
        Task {
            await window.close()
            closed.set(true)
        }

        #expect(await Self.eventually(seconds: 5) { closed.wait(until: .distantPast) != nil })
        #expect(!FakeSSH.isRunning(pid))
        #expect(!window.localWorker.thread.isFinished)
        gate.set(true)
        await starting.value
        #expect(await Self.eventually { window.localWorker.thread.isFinished && window.remoteWorker.thread.isFinished })
    }

    // Makes many small files in a folder of a new temporary folder, so that a copy of it lasts a while.
    private static func manyFiles(_ count: Int) throws -> (root: URL, path: FilePath) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("window-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("many"), withIntermediateDirectories: true)
        for index in 0..<count {
            try Data(repeating: UInt8(index % 251), count: 2_000).write(to: root.appendingPathComponent("many/f-\(index)"))
        }
        return (root, try #require(FilePath(absolute: Array(root.path.utf8))))
    }

    private static func row(_ name: String, in folder: FilePath) throws -> FileItem {
        var rows: [FileItem] = []
        try LocalDirectory().list(folder) { rows += $0 }
        return try #require(rows.first { $0.name.bytes == Array(name.utf8) })
    }

    @Test("Tells while a copy runs or is paused, and leaves a paused copy as it is when it closes, with no ssh")
    func tellsRunningCopy() async throws {
        let (local, localPath) = try Self.manyFiles(3_000)
        let remote = FileManager.default.temporaryDirectory.appendingPathComponent("window-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: false)
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
        await window.start(at: localPath)
        await window.connection.connect(typed: "root@127.0.0.1:1")
        let pid = try #require(fake.waitForStart())
        #expect(!window.hasRunningOperation)
        let remotePath = try #require(FilePath(absolute: Array(remote.path.utf8)))

        let id = try #require(window.transfers.upload([try Self.row("many", in: localPath)], from: localPath, to: remotePath))
        #expect(window.hasRunningOperation)
        #expect(window.transfers.hasCopyUnderway)
        #expect(await Self.eventually { window.transfers.items.first?.progress.filesDone ?? 0 > 0 })
        window.transfers.pause(id)
        #expect(await Self.eventually { window.transfers.items.first?.state == .paused })
        #expect(window.hasRunningOperation)
        #expect(!window.transfers.hasCopyUnderway)

        await window.close()

        // What it left halfway stays, to go on from when the same files are copied again.
        #expect(window.transfers.items.first?.state == .paused)
        #expect(!FakeSSH.isRunning(pid))
    }

    @Test("Ends a running copy as a lost connection would when it closes, keeping what was halfway, with no ssh")
    func closesWithACopyRunning() async throws {
        let (local, localPath) = try Self.manyFiles(3_000)
        let remote = FileManager.default.temporaryDirectory.appendingPathComponent("window-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: false)
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
        await window.start(at: localPath)
        await window.connection.connect(typed: "root@127.0.0.1:1")
        let pid = try #require(fake.waitForStart())
        let remotePath = try #require(FilePath(absolute: Array(remote.path.utf8)))
        _ = try #require(window.transfers.upload([try Self.row("many", in: localPath)], from: localPath, to: remotePath))
        #expect(await Self.eventually { window.transfers.items.first?.progress.filesDone ?? 0 > 0 })

        await window.close()

        #expect(window.transfers.items.first?.state == .interrupted)
        #expect(!FakeSSH.isRunning(pid))
        #expect(!window.transfers.isBusy)
        #expect(!window.transfers.hasCopyUnderway)
    }

    @Test("Interrupts what waits to be copied when the connection is lost or given up")
    func interruptsCopiesWhenTheConnectionEnds() async throws {
        for givenUp in [false, true] {
            let (local, localPath) = try Self.manyFiles(3_000)
            let remote = FileManager.default.temporaryDirectory.appendingPathComponent("window-remote-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: false)
            defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
            let fake = try FakeSSH("serve")
            defer { fake.remove() }
            let temporary = try TemporaryCatalog()
            defer { temporary.remove() }
            let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
            await window.start(at: localPath)
            await window.connection.connect(typed: "root@127.0.0.1:1")
            let pid = try #require(fake.waitForStart())
            let remotePath = try #require(FilePath(absolute: Array(remote.path.utf8)))
            let row = try Self.row("many", in: localPath)
            let first = try #require(window.transfers.upload([row], from: localPath, to: remotePath))
            let second = try #require(window.transfers.upload([row], from: localPath, to: remotePath))
            #expect(window.transfers.items.first { $0.id == second }?.state == .waiting)

            if givenUp {
                await window.connection.disconnect()
            } else {
                kill(pid, SIGKILL)
            }

            #expect(await Self.eventually { window.transfers.items.allSatisfy { $0.state == .interrupted } })
            #expect(window.transfers.items.map(\.id) == [first, second])
            await window.close()
        }
    }

    @Test("Does nothing more, and takes no new tab, when the entry whose connection is being made is asked for again")
    func ignoresEntryBeingConnected() async throws {
        let fake = try FakeSSH(FakeSSH.waitFor("go") + "; serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
        await window.start()
        let entry = ServerEntry(typed: try TypedDestination(parsing: "root@127.0.0.1:1"), section: .typed)
        let other = ServerEntry(typed: try TypedDestination(parsing: "root@127.0.0.1:2"), section: .typed)

        let opening = Task { await window.open(entry) }
        #expect(await Self.eventually { window.connection.state == .connecting(target: "root@127.0.0.1:1") })
        _ = try #require(fake.waitForStart())

        #expect(await window.open(entry))
        #expect(await window.open(other) == false)
        #expect(window.connection.attempts == 1)
        try fake.touch("go")
        #expect(await opening.value)
        #expect(window.connection.state == .connected(target: "root@127.0.0.1:1"))
        #expect(await window.open(entry) == false)
        #expect(window.connection.attempts == 1)
        await window.close()
    }

    private static func site(_ name: String, jump: String) throws -> ServerEntry {
        ServerEntry(
            site: try SavedSite(name: name, target: try ConnectionTarget(parsing: "root@127.0.0.1:1"), jump: try ConnectionTarget(parsing: jump)),
            section: .saved
        )
    }

    @Test("Goes on with an interrupted copy only on the server it was copied to, which the jump on the way is part of", arguments: [false, true])
    func resumesOnlyOnTheSameServer(sameSite: Bool) async throws {
        let (local, localPath) = try Self.manyFiles(3_000)
        let remote = FileManager.default.temporaryDirectory.appendingPathComponent("window-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: false)
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        let fake = try FakeSSH(#"if [ $role = jump ]; then exit 0; fi; jump; serve"#)
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
        await window.start(at: localPath)
        let first = try Self.site("Cliente A", jump: "bob@127.0.0.1:2")
        let second = sameSite ? first : try Self.site("Cliente B", jump: "eve@127.0.0.1:3")
        #expect(await window.open(first))
        #expect(window.connection.state == .connected(target: "root@127.0.0.1:1"))
        let remotePath = try #require(FilePath(absolute: Array(remote.path.utf8)))
        _ = try #require(window.transfers.upload([try Self.row("many", in: localPath)], from: localPath, to: remotePath))
        #expect(await Self.eventually { window.transfers.items.first?.progress.filesDone ?? 0 > 0 })
        await window.connection.disconnect()
        #expect(await Self.eventually { window.transfers.items.first?.state == .interrupted })

        #expect(await window.open(second))
        #expect(window.connection.state == .connected(target: "root@127.0.0.1:1"))
        let id = try #require(window.transfers.items.first?.id)

        #expect(window.transfers.canResumeInterrupted == sameSite)
        #expect(window.transfers.canResume(id) == sameSite)
        window.transfers.resumeInterrupted()
        #expect((window.transfers.items.first?.state == .interrupted) == !sameSite)
        window.transfers.resume(id)
        #expect((window.transfers.items.first?.state == .interrupted) == !sameSite)
        await window.close()
    }

    // MARK: Copying from the window

    private static func fileName(_ text: String) -> FileName {
        FileName(Array(text.utf8))!
    }

    private static func path(_ url: URL) throws -> FilePath {
        try #require(FilePath(absolute: Array(url.path.utf8)))
    }

    private static func allEnded(_ queue: TransferQueue) -> Bool {
        queue.items.allSatisfy {
            if case .finished = $0.state { true } else { false }
        }
    }

    // Makes a window connected through the sftp-server of this Mac, with the local pane in one folder and the remote pane in
    // another; `onSession` is told the session of the connection.
    private static func connectedWindow(
        local: URL, remote: URL, fake: FakeSSH, catalog: ServerCatalog, onSession: (@MainActor (SFTPSession) -> Void)? = nil
    ) async throws -> WindowModel {
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: catalog)
        if let onSession {
            let connected = window.connection.onConnected
            window.connection.onConnected = { session, server in
                onSession(session)
                connected?(session, server)
            }
        }
        await window.start(at: try path(local))
        await window.connection.connect(typed: "root@127.0.0.1:1")
        _ = try #require(fake.waitForStart())
        #expect(await eventually { window.remote.isAttached && window.remote.path != nil && window.remote.activity == .idle })
        await window.remote.go(toTyped: remote.path)
        #expect(window.remote.failure == nil)
        return window
    }

    @Test("Copies the rows chosen into the folder the other pane shows, or into a folder row of it, both ways")
    func copiesBetweenPanes() async throws {
        let local = try Fixtures.folder("window-local")
        let remote = try Fixtures.folder("window-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Data("one".utf8).write(to: local.appendingPathComponent("a"))
        try Data("two".utf8).write(to: local.appendingPathComponent("b"))
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try Data("three".utf8).write(to: remote.appendingPathComponent("c"))
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = try await Self.connectedWindow(local: local, remote: remote, fake: fake, catalog: temporary.catalog)
        let localPlace = try #require(window.localOperations.place)
        let remotePlace = try #require(window.remoteOperations.place)

        #expect(window.copy(.upload, [Self.fileName("a")], from: localPlace, to: remotePlace) == nil)
        #expect(window.copy(.upload, [Self.fileName("b")], from: localPlace, to: remotePlace, into: Self.fileName("sub")) == nil)
        #expect(window.copy(.download, [Self.fileName("c")], from: remotePlace, to: localPlace) == nil)

        #expect(await Self.eventually { window.transfers.items.count == 3 && Self.allEnded(window.transfers) })
        #expect(window.transfers.items.map(\.direction) == [.upload, .upload, .download])
        #expect(try Data(contentsOf: remote.appendingPathComponent("a")) == Data("one".utf8))
        #expect(try Data(contentsOf: remote.appendingPathComponent("sub/b")) == Data("two".utf8))
        #expect(try Data(contentsOf: local.appendingPathComponent("c")) == Data("three".utf8))
        await window.close()
    }

    @Test("Downloads to this Mac, as a copy of the queue, a file of the server that does not open for editing; tells its open files of the connection, and they let go of their copies when it closes")
    func downloadsWhatDoesNotOpen() async throws {
        let local = try Fixtures.folder("window-local")
        let remote = try Fixtures.folder("window-remote")
        let parent = try EditFixtures.parent("window-edits")
        defer { [local, remote, parent].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Data([0x78, 0, 0x61]).write(to: remote.appendingPathComponent("setup.pkg"))
        try Data("notes\n".utf8).write(to: remote.appendingPathComponent("notes.txt"))
        let store = try EditFixtures.store(parent)
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog(editing: store)
        defer { temporary.remove() }
        let window = try await Self.connectedWindow(local: local, remote: remote, fake: fake, catalog: temporary.catalog)
        let folder = try #require(window.remote.path)
        let (binary, text) = (Self.fileName("setup.pkg"), Self.fileName("notes.txt"))

        await window.openFiles.open([binary], in: folder, sizes: [binary: 3], with: nil)
        #expect(window.openFiles.question == .cannotOpen(binary, .notText))
        window.openFiles.answer(.downloadToMac)
        #expect(await Self.eventually { window.transfers.items.count == 1 && Self.allEnded(window.transfers) })
        #expect(window.transfers.items.first?.direction == .download)
        #expect(try Data(contentsOf: local.appendingPathComponent("setup.pkg")) == Data([0x78, 0, 0x61]))
        await window.openFiles.open([text], in: folder, sizes: [text: 6], with: nil)
        #expect(window.openFiles.rows.map(\.name) == [text])
        let row = try #require(window.openFiles.rows.first)
        try FakeEditor.inPlace.save(Array("changed\n".utf8), to: try #require(window.openFiles.path(of: row.id)))
        let account = try ServerAccount(user: "root", host: "127.0.0.1", port: 1)
        #expect(await Self.eventually { temporary.catalog.unsentEdits.unsent[Summary.Server(account: account)] == 1 })
        #expect(await Self.eventually { window.openFiles.question == .otherKey(count: 1, keyKnown: false) })
        await window.connection.disconnect()
        #expect(window.openFiles.question == nil)
        #expect(window.openFiles.rows.first?.state == .unsent(.offline))

        await window.close()

        let server = ServerIdentity(account: account, jump: nil, hostKey: nil)
        let taken = EditFixtures.takeLoose(1, of: server, from: try EditFixtures.store(parent))
        defer { taken.forEach { $0.release() } }
        #expect(taken.map(\.record.name) == [text])
    }

    @Test("Closes with a server that stopped answering while a file downloads for editing, ending it with the connection, and lets go of the copy of the file open, which another store then takes")
    func closesWithAServerThatStoppedAnswering() async throws {
        let local = try Fixtures.folder("window-local")
        let remote = try Fixtures.folder("window-remote")
        let parent = try EditFixtures.parent("window-edits")
        defer { [local, remote, parent].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Data("one\n".utf8).write(to: remote.appendingPathComponent("open.txt"))
        try Data("two\n".utf8).write(to: remote.appendingPathComponent("stuck.txt"))
        let store = try EditFixtures.store(parent)
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog(editing: store)
        defer { temporary.remove() }
        let connected = OSAllocatedUnfairLock<SFTPSession?>(initialState: nil)
        let window = try await Self.connectedWindow(local: local, remote: remote, fake: fake, catalog: temporary.catalog) { session in
            connected.withLock { $0 = session }
        }
        let session = try #require(connected.withLock { $0 })
        window.openFiles.closingTime = 0.2
        let folder = try #require(window.remote.path)
        let (open, stuck) = (Self.fileName("open.txt"), Self.fileName("stuck.txt"))
        await window.openFiles.open([open], in: folder, sizes: [open: 4], with: nil)
        #expect(window.openFiles.rows.map(\.state) == [.open(uploaded: nil)])
        let pid = try #require(fake.waitForStart())
        #expect(kill(pid, SIGSTOP) == 0)
        defer {
            if FakeSSH.isRunning(pid) {
                kill(pid, SIGCONT)
            }
        }
        let opening = Task { await window.openFiles.open([stuck], in: folder, sizes: [stuck: 4], with: nil) }
        #expect(await Self.eventually { window.openFiles.rows.count == 2 && EditingSlots.shared.running(on: session) == 1 })

        await window.close()
        await opening.value

        #expect(window.connection.log.lines.map(\.text).contains(#"Could not download "stuck.txt": connection lost"#))
        #expect(!FakeSSH.isRunning(pid))
        let account = try ServerAccount(user: "root", host: "127.0.0.1", port: 1)
        let taken = EditFixtures.takeLoose(1, of: ServerIdentity(account: account, jump: nil, hostKey: nil), from: try EditFixtures.store(parent))
        defer { taken.forEach { $0.release() } }
        #expect(taken.map(\.record.name) == [open])
        #expect(EditFixtures.entries(store).count == 1)
    }

    @Test("Tells closing would interrupt a save of a file open for editing from the first change its watch hears, and no longer once its copy is found as it was")
    func tellsASaveUnderway() async throws {
        let local = try Fixtures.folder("window-local")
        let remote = try Fixtures.folder("window-remote")
        let parent = try EditFixtures.parent("window-edits")
        defer { [local, remote, parent].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Data("notes\n".utf8).write(to: remote.appendingPathComponent("notes.txt"))
        let store = try EditFixtures.store(parent)
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog(editing: store)
        defer { temporary.remove() }
        let window = try await Self.connectedWindow(local: local, remote: remote, fake: fake, catalog: temporary.catalog)
        let folder = try #require(window.remote.path)
        let text = Self.fileName("notes.txt")
        await window.openFiles.open([text], in: folder, sizes: [text: 6], with: nil)
        let row = try #require(window.openFiles.rows.first)
        #expect(!window.interruptsOnClosing)

        try FakeEditor.inPlace.save(Array("notes\n".utf8), to: try #require(window.openFiles.path(of: row.id)))

        #expect(await Self.eventually { window.interruptsOnClosing })
        #expect(await Self.eventually { !window.interruptsOnClosing })
        #expect(window.openFiles.rows.first?.state == .open(uploaded: nil))
        await window.close()
    }

    @Test("Copies nothing once a pane moved since the rows were chosen, nor into a row that is no longer a folder")
    func copiesNothingOnceAPaneMoved() async throws {
        let local = try Fixtures.folder("window-local")
        let remote = try Fixtures.folder("window-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Data("one".utf8).write(to: local.appendingPathComponent("a"))
        try FileManager.default.createDirectory(at: local.appendingPathComponent("inner"), withIntermediateDirectories: false)
        try Data("three".utf8).write(to: remote.appendingPathComponent("c"))
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = try await Self.connectedWindow(local: local, remote: remote, fake: fake, catalog: temporary.catalog)
        let localPlace = try #require(window.localOperations.place)
        let remotePlace = try #require(window.remoteOperations.place)

        #expect(window.copy(.upload, [Self.fileName("a")], from: localPlace, to: remotePlace, into: Self.fileName("c")) == .browse(.notADirectory))
        #expect(window.copy(.upload, [Self.fileName("a")], from: localPlace, to: remotePlace, into: Self.fileName("gone")) == .browse(.notFound))
        #expect(window.copy(.upload, [Self.fileName("gone")], from: localPlace, to: remotePlace) == nil)
        #expect(window.transfers.items.isEmpty)
        await window.local.enter(Self.fileName("inner"))
        #expect(window.local.path == localPlace.directory.appending(Self.fileName("inner")))

        #expect(window.copy(.upload, [Self.fileName("a")], from: localPlace, to: remotePlace) == .placeChanged)
        #expect(window.copy(.download, [Self.fileName("c")], from: remotePlace, to: localPlace) == .placeChanged)
        #expect(window.transfers.items.isEmpty)
        #expect(window.download([Self.fileName("c")], from: remotePlace, toFolder: try Self.path(local)) == nil)
        #expect(window.transfers.items.count == 1)
        #expect(await Self.eventually { Self.allEnded(window.transfers) })
        #expect(try Data(contentsOf: local.appendingPathComponent("c")) == Data("three".utf8))
        await window.connection.disconnect()
        #expect(window.download([Self.fileName("c")], from: remotePlace, toFolder: try Self.path(local)) == .placeChanged)
        #expect(await window.upload([try Self.path(local.appendingPathComponent("a"))], to: remotePlace) == .placeChanged)
        #expect(window.transfers.items.count == 1)
        await window.close()
    }

    @Test("Uploads files and folders given by their paths, from several folders, following a link given directly")
    func uploadsPaths() async throws {
        let local = try Fixtures.folder("window-local")
        let remote = try Fixtures.folder("window-remote")
        defer { [local, remote].forEach { try? FileManager.default.removeItem(at: $0) } }
        try FileManager.default.createDirectory(at: local.appendingPathComponent("x"), withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: local.appendingPathComponent("y/two"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try Data("one".utf8).write(to: local.appendingPathComponent("x/one"))
        try Data("three".utf8).write(to: local.appendingPathComponent("y/two/three"))
        #expect(symlink("x", local.appendingPathComponent("link").path) == 0)
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = try await Self.connectedWindow(local: local, remote: remote, fake: fake, catalog: temporary.catalog)
        let remotePlace = try #require(window.remoteOperations.place)
        let paths = try ["x/one", "y/two", "link", "gone"].map { try Self.path(local.appendingPathComponent($0)) }

        #expect(await window.upload(paths, to: remotePlace, into: Self.fileName("sub")) == nil)

        #expect(window.transfers.items.map(\.count) == [1, 1, 2])
        #expect(await Self.eventually { Self.allEnded(window.transfers) })
        #expect(try Data(contentsOf: remote.appendingPathComponent("sub/one")) == Data("one".utf8))
        #expect(try Data(contentsOf: remote.appendingPathComponent("sub/two/three")) == Data("three".utf8))
        #expect(try Data(contentsOf: remote.appendingPathComponent("sub/link/one")) == Data("one".utf8))
        guard case .finished(let report)? = window.transfers.items.last?.state else {
            Issue.record("The last item did not finish")
            return
        }
        #expect(report.failures.map(\.name) == ["gone"])
        #expect(await window.upload([.root], to: remotePlace) == nil)
        #expect(window.transfers.items.count == 3)
        await window.close()
    }

    @Test("Uploads nothing when the remote pane moved to another connection while it looked at what it was given")
    func uploadsNothingOnceMovedWhileLooking() async throws {
        let source = MemorySource(root: MemorySource.path("/h"))
        source.addFile("/h/a")
        let remote = try Fixtures.folder("window-remote")
        defer { try? FileManager.default.removeItem(at: remote) }
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, localDirectory: source, catalog: temporary.catalog)
        await window.start()
        await window.connection.connect(typed: "root@127.0.0.1:1")
        _ = try #require(fake.waitForStart())
        #expect(await Self.eventually { window.remote.isAttached && window.remote.path != nil && window.remote.activity == .idle })
        let remotePlace = try #require(window.remoteOperations.place)
        source.callDelay = 3
        let file = MemorySource.path("/h/a")

        let uploading = Task { await window.upload([file], to: remotePlace) }
        #expect(await Self.eventually { source.log.contains(.linkAttributes(file)) })
        await window.connection.disconnect()
        await window.connection.connect(typed: "root@127.0.0.1:1")
        #expect(await Self.eventually { window.remote.isAttached && window.remoteOperations.place != nil })
        #expect(window.remoteOperations.place != remotePlace)

        #expect(await uploading.value == .placeChanged)
        #expect(window.transfers.items.isEmpty)
        await window.close()
    }

    // MARK: Opening an entry

    private static let target = "root@127.0.0.1:1"

    private static func site(_ name: String, localFolder: String? = nil) throws -> ServerEntry {
        ServerEntry(
            site: try SavedSite(name: name, target: try ConnectionTarget(parsing: target), localFolder: localFolder),
            section: .saved
        )
    }

    @Test("Connects to an entry when the window has no connection, and refuses one while it has one, touching nothing")
    func opensEntry() async throws {
        let fake = try FakeSSH("echo $$ >> \"$here/pids\"; serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
        await window.start()
        let entry = ServerEntry(typed: try TypedDestination(parsing: Self.target), section: .typed)

        #expect(await window.open(entry))
        #expect(window.connection.state == .connected(target: Self.target))
        let pid = try #require(fake.waitForStart())

        #expect(await window.open(try Self.site("Other")) == false)
        #expect(window.connection.state == .connected(target: Self.target))
        #expect(window.connection.entry == entry)
        #expect(FakeSSH.isRunning(pid))
        #expect(fake.lines(of: "pids")?.count == 1)
        await window.close()
    }

    @Test("Takes the local pane to the folder of a site once the connection is made, and not again when it is made again")
    func movesLocalPaneToFolderOfSite() async throws {
        let home = try #require(FilePath(absolute: Array("/h".utf8)))
        let start = try #require(FilePath(absolute: Array("/start".utf8)))
        let elsewhere = try #require(FilePath(absolute: Array("/elsewhere".utf8)))
        let source = ScriptedSource(home: home)
        source.set(home, [])
        source.set(start, [FileItem(name: Self.fileName("inside"), attributes: FileAttributes(permissions: 0o100644))])
        source.set(elsewhere, [])
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, localDirectory: source, catalog: temporary.catalog)
        await window.start()

        #expect(await window.open(try Self.site("Site", localFolder: "/start")))

        #expect(await Self.eventually { window.local.path == start })
        #expect(window.local.items.map(\.displayName) == ["inside"])
        await window.local.go(toTyped: "/elsewhere")
        kill(try #require(fake.waitForStart()), SIGTERM)
        #expect(await Self.eventually { if case .lost = window.connection.state { true } else { false } })
        await window.connection.reconnect()
        #expect(window.connection.state == .connected(target: Self.target))
        await window.local.refresh()
        #expect(window.local.path == elsewhere)
        #expect(source.count(of: .resolve("/start")) == 1)
        await window.close()
    }

    @Test("Leaves the local pane where it was and says why when the folder of a site is not there; the connection goes on")
    func keepsLocalPaneWithoutFolder() async throws {
        let home = try #require(FilePath(absolute: Array("/h".utf8)))
        let source = ScriptedSource(home: home)
        source.set(home, [FileItem(name: Self.fileName("here"), attributes: FileAttributes(permissions: 0o100644))])
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, localDirectory: source, catalog: temporary.catalog)
        await window.start()

        #expect(await window.open(try Self.site("Site", localFolder: "/gone")))

        #expect(await Self.eventually { window.local.failure == .notFound })
        #expect(window.local.path == home)
        #expect(window.local.items.map(\.displayName) == ["here"])
        #expect(window.connection.state == .connected(target: Self.target))
        await window.close()
    }

    @Test("Takes the local pane to the folder of the entry being connected, not to that of one refused meanwhile")
    func keepsFolderOfEntryBeingConnected() async throws {
        let home = try #require(FilePath(absolute: Array("/h".utf8)))
        let first = try #require(FilePath(absolute: Array("/first".utf8)))
        let source = ScriptedSource(home: home)
        source.set(home, [])
        source.set(first, [])
        source.set(try #require(FilePath(absolute: Array("/second".utf8))), [])
        let fake = try FakeSSH("\(FakeSSH.waitFor("go")); serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, localDirectory: source, catalog: temporary.catalog)
        await window.start()
        let opening = Task { await window.open(try Self.site("First", localFolder: "/first")) }
        #expect(await Self.eventually { fake.arguments != nil })

        #expect(await window.open(try Self.site("Second", localFolder: "/second")) == false)
        try fake.touch("go")
        #expect(try await opening.value)

        #expect(await Self.eventually { window.local.path == first })
        await window.local.refresh()
        #expect(source.count(of: .resolve("/second")) == 0)
        await window.close()
    }

    @Test("Notes a connection made among the recents of the catalog")
    func notesRecent() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        await temporary.catalog.start()
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
        let entry = ServerEntry(typed: try TypedDestination(parsing: Self.target), section: .typed)

        #expect(await window.open(entry))

        #expect(await Self.eventually { temporary.catalog.recents.first?.choice == .typed(Self.target) })
        #expect(temporary.catalog.recents.first?.account == ServerAccount(text: Self.target))
        #expect(await Self.eventually { window.picker.rows.sections.first?.section == .recents })
        await window.close()
    }

    @Test("Shows in the list of one window a site saved from another one that shares its catalog")
    func sharesCatalog() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        await temporary.catalog.start()
        let one = WindowModel(askpassURL: try builtProduct("sftp-askpass"), knownHosts: .forTests, catalog: temporary.catalog)
        let other = WindowModel(askpassURL: try builtProduct("sftp-askpass"), knownHosts: .forTests, catalog: temporary.catalog)
        let site = try SavedSite(name: "Shared", target: try ConnectionTarget(parsing: "h"))

        #expect(await one.catalog.save(site))

        #expect(await Self.eventually { other.picker.rows.sections.first?.entries.first?.kind == .site(site) })
        await one.close()
        await other.close()
    }

    // MARK: - Saved secrets

    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"

    // Tells the key, asks for the password, and goes on only with this one, as a server that takes only it would.
    private static func passwordScript(accepting password: String) -> String {
        """
        "$SSH_ASKPASS" --role hostkey '[127.0.0.1]:1' ssh-ed25519 \(fingerprint) > /dev/null
        ask \(FakeSSH.quoted("root@127.0.0.1's password: "))
        [ "$answer" = \(FakeSSH.quoted(password)) ] || fail 'root@127.0.0.1: Permission denied (password).'
        serve
        """
    }

    private static func rootAccount() throws -> ServerAccount {
        try ServerAccount(user: "root", host: "127.0.0.1", port: 1)
    }

    private static func question(of window: WindowModel) -> PromptQuestion? {
        guard case .asking(_, let question) = window.connection.state else {
            return nil
        }
        return question
    }

    private static func window(_ fake: FakeSSH, _ temporary: TemporaryCatalog) throws -> WindowModel {
        WindowModel(
            askpassURL: try builtProduct("sftp-askpass"),
            sshURL: fake.url,
            knownHosts: fake.knownHosts,
            localDirectory: LocalDirectory(),
            catalog: temporary.catalog,
            canSendUnasked: true
        )
    }

    @Test("Forgets from the Connection menu the saved password of the row chosen without a connection, and with one what it used, off the main thread")
    func forgetsFromMenu() async throws {
        let fake = try FakeSSH(Self.passwordScript(accepting: "hunter2"))
        defer { fake.remove() }
        let secrets = MemorySecretStore()
        let account = try Self.rootAccount()
        let key = try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array(Self.fingerprint.utf8))
        try secrets.put("hunter2", key: key, for: .password(account))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        await temporary.catalog.start()
        let site = try SavedSite(name: "Site", target: try ConnectionTarget(parsing: Self.target)).with(lastAccount: account)
        #expect(await temporary.catalog.save(site))
        #expect(await Self.eventually { temporary.catalog.savedPasswords == [account] })
        let window = try Self.window(fake, temporary)

        let withoutConnection = window.forgetRequest
        #expect(await window.open(ServerEntry(site: site, section: .saved)))
        #expect(await Self.eventually { window.connection.forgettable != nil })
        window.picker.query = "nothing-has-this-name"
        let withConnection = try #require(window.forgetRequest)
        let forgotten = await window.forget(withConnection)

        #expect(withoutConnection?.passwords == ["root@127.0.0.1:1"])
        #expect(withConnection.passwords == ["root@127.0.0.1:1"])
        #expect(forgotten)
        #expect(secrets.bytes(.password(account)) == nil)
        #expect(window.forgetRequest == nil)
        #expect(temporary.catalog.savedPasswords.isEmpty)
        #expect(window.connection.log.lines.last.map(\.text) == #"Removed the saved password for "root@127.0.0.1:1" from the keychain"#)
        #expect(!secrets.touchedOnMainThread)
        await window.close()
    }

    @Test("Leaves a password typed to be kept, and then sent unasked, out of the log, the model, the question and the files of sites and recents")
    func leavesSecretOut() async throws {
        let password = "hunter2-recognizable"
        let fake = try FakeSSH(Self.passwordScript(accepting: password))
        defer { fake.remove() }
        let secrets = MemorySecretStore()
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        await temporary.catalog.start()
        let site = try SavedSite(name: "Site", target: try ConnectionTarget(parsing: Self.target))
        #expect(await temporary.catalog.save(site))
        let window = try Self.window(fake, temporary)
        let entry = ServerEntry(site: site, section: .saved)

        let opening = Task { await window.open(entry) }
        #expect(await Self.eventually { Self.question(of: window) != nil })
        let question = try #require(Self.question(of: window))
        window.connection.answer(.textToRemember(password))
        #expect(await opening.value)
        #expect(await Self.eventually { temporary.catalog.savedPasswords.contains(try! Self.rootAccount()) })
        await window.connection.disconnect()
        #expect(await window.open(entry))
        #expect(window.connection.state == .connected(target: Self.target))
        #expect(await Self.eventually { temporary.catalog.sites.first?.lastAccount != nil })
        var dumpedModel = ""
        dump(window.connection, to: &dumpedModel)
        var dumpedQuestion = ""
        dump(question, to: &dumpedQuestion)
        let files = [SiteStore.sitesName, SiteStore.recentsName].map { name in
            (try? Data(contentsOf: temporary.storeFolder.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }

        let shown = window.connection.log.lines.map(\.text)
            + [String(reflecting: window.connection), dumpedModel, String(reflecting: question), dumpedQuestion]
            + files
        #expect(fake.answers == ["0:\(password)", "0:\(password)"])
        #expect(window.connection.log.lines.contains { $0.text == #"Used the saved password for "root@127.0.0.1:1""# })
        #expect(files.allSatisfy { $0.contains("root") })
        #expect(!shown.contains { $0.contains("hunter2") })
        await window.close()
    }
}
