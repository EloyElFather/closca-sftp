// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import os
import Testing
@testable import Core

@Suite("Site store", .timeLimit(.minutes(1)), .onOwnThreads)
struct SiteStoreTests {
    private static let now = Date(timeIntervalSince1970: 1_796_800_000)

    // A folder of its own for each test, under its real path, and inside it the store's folder, not made yet.
    private static func makeFolders() throws -> (parent: URL, store: URL) {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("site-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        let real = try #require(realpath(made.path, nil))
        defer { free(real) }
        let parent = URL(fileURLWithPath: String(cString: real))
        return (parent, parent.appendingPathComponent("store"))
    }

    private static func store(_ folder: URL) -> SiteStore {
        SiteStore(folder: folder, now: { now })
    }

    private static func site(_ name: String, id: UUID = UUID(), host: String = "h.example") throws -> SavedSite {
        try SavedSite(id: id, name: name, target: try ConnectionTarget(parsing: host))
    }

    // The names in a folder, but for the file of the lock, which every change makes and leaves.
    private static func contents(_ folder: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)).subtracting([SiteStore.lockName])
    }

    private static func permissions(_ path: String) -> mode_t {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return 0
        }
        return info.st_mode & 0o777
    }

    // The name a file set aside at `now` gets, in the time zone of this Mac.
    private static var setAsideName: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        return String(
            format: "sites.json.unreadable-%04d%02d%02d-%02d%02d%02d",
            parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!, parts.second!
        )
    }

    @Test("Loads nothing from a folder that is not there, and makes nothing")
    func loadsFromMissingFolder() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let store = Self.store(folders.store)

        let loaded = store.loadSites()

        #expect(loaded.sites.isEmpty)
        #expect(loaded.state == .missing)
        #expect(store.loadRecents() == RecentList())
        #expect(!FileManager.default.fileExists(atPath: folders.store.path))
    }

    @Test("Makes the folder for its owner alone and the file for its owner alone")
    func makesFolderAndFile() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let store = Self.store(folders.store)
        let a = try Self.site("A")

        let applied = try store.apply(.put(a))

        #expect(applied == SiteStore.Applied(sites: [a], setAside: nil))
        #expect(Self.permissions(folders.store.path) == 0o700)
        #expect(Self.permissions(folders.store.appendingPathComponent(SiteStore.sitesName).path) == 0o600)
        #expect(store.loadSites().sites == [a])
        #expect(store.loadSites().state == .read(skipped: 0))
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    @Test("Puts a site in place of the one with its id, removes by id, and leaves no temporary file")
    func putsAndRemoves() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let store = Self.store(folders.store)
        let a = try Self.site("A")
        let b = try Self.site("B")
        let changed = try Self.site("A changed", id: a.id)

        _ = try store.apply(.put(a))
        _ = try store.apply(.put(b))
        let afterChange = try store.apply(.put(changed))
        let afterMissing = try store.apply(.remove(UUID()))
        let afterRemove = try store.apply(.remove(b.id))

        #expect(afterChange.sites == [changed, b])
        #expect(afterMissing.sites == [changed, b])
        #expect(afterRemove.sites == [changed])
        #expect(store.loadSites().sites == [changed])
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    @Test("Sets an unreadable file aside, intact, before writing the first change", arguments: ["", "{"])
    func setsUnreadableAside(text: String) throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        try Data(text.utf8).write(to: file)
        let store = Self.store(folders.store)
        let a = try Self.site("A")

        let loaded = store.loadSites()
        let applied = try store.apply(.put(a))

        let aside = folders.store.appendingPathComponent(Self.setAsideName)
        #expect(loaded.sites.isEmpty)
        #expect(loaded.state == .unreadable)
        #expect(applied == SiteStore.Applied(sites: [a], setAside: aside.path))
        #expect(try Data(contentsOf: aside) == Data(text.utf8))
        #expect(store.loadSites().sites == [a])
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName, Self.setAsideName])
    }

    @Test("Sets a file with skipped sites aside and writes the good ones with the change")
    func setsSkippedAside() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let good = try Self.site("Good")
        var bytes = SiteFile.encode([good])
        bytes = Array(String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\"sites\" : [", with: #""sites" : [{"id": "x", "name": "Bad", "host": "h"},"#).utf8)
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        try Data(bytes).write(to: file)
        let store = Self.store(folders.store)
        let b = try Self.site("B")

        let loaded = store.loadSites()
        let applied = try store.apply(.put(b))

        #expect(loaded.sites == [good])
        #expect(loaded.state == .read(skipped: 1))
        #expect(applied.sites == [good, b])
        #expect(applied.setAside == folders.store.appendingPathComponent(Self.setAsideName).path)
        #expect(try Data(contentsOf: folders.store.appendingPathComponent(Self.setAsideName)) == Data(bytes))
        #expect(store.loadSites().state == .read(skipped: 0))
    }

    @Test("Adds a number to the name it sets a file aside with when that name is taken")
    func numbersTheSetAsideName() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        try Data("{".utf8).write(to: folders.store.appendingPathComponent(SiteStore.sitesName))
        try Data("old".utf8).write(to: folders.store.appendingPathComponent(Self.setAsideName))
        try Data("old 2".utf8).write(to: folders.store.appendingPathComponent(Self.setAsideName + "-2"))
        let store = Self.store(folders.store)

        let applied = try store.apply(.put(try Self.site("A")))

        #expect(applied.setAside == folders.store.appendingPathComponent(Self.setAsideName + "-3").path)
        #expect(try Data(contentsOf: folders.store.appendingPathComponent(Self.setAsideName)) == Data("old".utf8))
        #expect(try Data(contentsOf: folders.store.appendingPathComponent(Self.setAsideName + "-2")) == Data("old 2".utf8))
        #expect(try Data(contentsOf: folders.store.appendingPathComponent(Self.setAsideName + "-3")) == Data("{".utf8))
    }

    @Test("Gives up setting a file aside when every name it would use is taken, and writes nothing")
    func givesUpNumbering() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        try Data("{".utf8).write(to: file)
        try Data().write(to: folders.store.appendingPathComponent(Self.setAsideName))
        for number in 2...SiteStore.setAsideNumbers {
            try Data().write(to: folders.store.appendingPathComponent(Self.setAsideName + "-\(number)"))
        }
        let before = try Self.contents(folders.store)
        let store = Self.store(folders.store)

        #expect(throws: SiteStoreError.cannotSetAside) {
            try store.apply(.put(try Self.site("A")))
        }
        #expect(try Data(contentsOf: file) == Data("{".utf8))
        #expect(try Self.contents(folders.store) == before)
    }

    @Test("Never touches a file of a newer version")
    func leavesNewerVersion() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        let bytes = Data(#"{"version": 2, "sites": [{"whatever": 1}]}"#.utf8)
        try bytes.write(to: file)
        let store = Self.store(folders.store)

        let loaded = store.loadSites()

        #expect(loaded.sites.isEmpty)
        #expect(loaded.state == .newerVersion(2))
        #expect(throws: SiteStoreError.newerVersion) {
            try store.apply(.put(try Self.site("A")))
        }
        #expect(throws: SiteStoreError.newerVersion) {
            try store.apply(.remove(UUID()))
        }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    @Test("Writes nothing, and leaves no temporary file, when it cannot move an unreadable file aside")
    func writesNothingWithoutSettingAside() throws {
        let folders = try Self.makeFolders()
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        defer {
            chflags(file.path, 0)
            try? FileManager.default.removeItem(at: folders.parent)
        }
        try Data("{".utf8).write(to: file)
        try #require(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        let store = Self.store(folders.store)

        #expect(throws: SiteStoreError.cannotSetAside) {
            try store.apply(.put(try Self.site("A")))
        }
        #expect(try Data(contentsOf: file) == Data("{".utf8))
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    @Test("Writes nothing in a folder it may not write, and leaves an unreadable file in it as it was")
    func writesNothingInAClosedFolder() throws {
        let folders = try Self.makeFolders()
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        defer {
            chmod(folders.store.path, 0o700)
            try? FileManager.default.removeItem(at: folders.parent)
        }
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        try Data("{".utf8).write(to: file)
        try #require(chmod(folders.store.path, 0o500) == 0)
        let store = Self.store(folders.store)

        #expect(throws: SiteStoreError.cannotWrite(errno: EACCES)) {
            try store.apply(.put(try Self.site("A")))
        }
        #expect(try Data(contentsOf: file) == Data("{".utf8))
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    @Test("Says why it cannot write when the folder may not be written")
    func saysWhyItCannotWrite() throws {
        let folders = try Self.makeFolders()
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        defer {
            chmod(folders.store.path, 0o700)
            try? FileManager.default.removeItem(at: folders.parent)
        }
        try #require(chmod(folders.store.path, 0o500) == 0)
        let store = Self.store(folders.store)

        #expect(throws: SiteStoreError.cannotWrite(errno: EACCES)) {
            try store.apply(.put(try Self.site("A")))
        }
        #expect(throws: SiteStoreError.cannotWrite(errno: EACCES)) {
            try store.updateRecents { $0.note(RecentEntry(choice: .typed("h"), account: nil, seconds: 1)) }
        }
        #expect(try Self.contents(folders.store).isEmpty)
    }

    @Test("Says why it cannot make its folder")
    func saysWhyItCannotMakeTheFolder() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let store = Self.store(folders.parent.appendingPathComponent("missing/store"))

        #expect(throws: SiteStoreError.cannotWrite(errno: ENOENT)) {
            try store.apply(.put(try Self.site("A")))
        }
    }

    @Test("Takes a named pipe in place of the file as unreadable without waiting for a writer")
    func takesAPipeAsUnreadable() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let pipe = folders.store.appendingPathComponent(SiteStore.sitesName).path
        try #require(mkfifo(pipe, 0o600) == 0)
        let store = Self.store(folders.store)

        let done = Latch<SiteStore.SitesState>()
        Thread.detachNewThread {
            done.set(store.loadSites().state)
        }
        let state = done.wait(until: Date(timeIntervalSinceNow: 10))
        if state == nil {
            // A reader stuck opening the pipe is let go by a writer, so the test fails without hanging.
            let writer = open(pipe, O_WRONLY | O_NONBLOCK)
            if writer >= 0 {
                close(writer)
            }
        }

        #expect(state == .unreadable)
        _ = done.wait(until: Date(timeIntervalSinceNow: 10))
    }

    @Test("Refuses a new site once the file holds as many as it reads, and still puts one in place of another")
    func refusesANewSiteWhenFull() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let sites = try (0..<SiteFile.maxSites).map { try Self.site("S\($0)") }
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        let bytes = Data(SiteFile.encode(sites))
        try bytes.write(to: file)
        let store = Self.store(folders.store)

        #expect(throws: SiteStoreError.full) {
            try store.apply(.put(try Self.site("New")))
        }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])

        let changed = try Self.site("Changed", id: sites[0].id)
        let replaced = try store.apply(.put(changed))
        #expect(replaced.sites.count == SiteFile.maxSites)
        #expect(replaced.sites.first == changed)

        _ = try store.apply(.remove(sites[1].id))
        let new = try Self.site("New")
        let added = try store.apply(.put(new))
        #expect(added.sites.count == SiteFile.maxSites)
        #expect(added.sites.last == new)
        #expect(store.loadSites().state == .read(skipped: 0))
    }

    // Sites of the same size each, with folders of 4,000 bytes: as many as fit in a file it reads, and one more that does not.
    static func filling() throws -> (sites: [SavedSite], extra: SavedSite) {
        let folder = "/" + String(repeating: "f", count: 3_999)
        let make = { (index: Int) in
            try SavedSite(name: String(format: "S%04d", index), target: try ConnectionTarget(parsing: "h.example"), remoteFolder: folder)
        }
        let one = SiteFile.encode([try make(0)]).count
        let each = SiteFile.encode([try make(0), try make(1)]).count - one
        let sites = try (0..<((SiteFile.maxBytes - one) / each + 1)).map(make)
        let extra = try make(sites.count)
        try #require(SiteFile.encode(sites).count <= SiteFile.maxBytes)
        try #require(SiteFile.encode(sites + [extra]).count > SiteFile.maxBytes)
        return (sites, extra)
    }

    @Test("Refuses a change that would make the file larger than it reads, and writes nothing")
    func refusesAFileTooLarge() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let (sites, extra) = try Self.filling()
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        let bytes = Data(SiteFile.encode(sites))
        try bytes.write(to: file)
        let store = Self.store(folders.store)

        #expect(throws: SiteStoreError.tooLarge) {
            try store.apply(.put(extra))
        }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
        #expect(store.loadSites().sites == sites)
        _ = try store.apply(.remove(sites[0].id))
        #expect(try store.apply(.put(extra)).sites == Array(sites.dropFirst()) + [extra])
        #expect(store.loadSites().state == .read(skipped: 0))
    }

    @Test("Writes a full list of recents with the longest targets well within what it reads")
    func fitsTheLongestRecents() throws {
        let user = String(repeating: "u", count: ConnectionTarget.maxUserLength)
        let host = String(repeating: "h", count: ConnectionTarget.maxHostLength)
        let target = try ConnectionTarget(user: user, host: host, port: 65_535)
        let account = try ServerAccount(user: user, host: host, port: 65_535)
        var list = RecentList()
        for index in 0..<RecentList.limit {
            let longest = try ConnectionTarget(user: user, host: String(host.dropLast(2)) + String(format: "%02d", index), port: 65_535)
            list.note(RecentEntry(choice: .typed(longest.text), account: account, seconds: .max))
        }

        #expect(target.text.utf8.count == 255 + 1 + 253 + 6)
        #expect(list.entries.count == RecentList.limit)
        #expect(list.encoded().count < SiteFile.maxBytes / 32)
    }

    @Test("Loses no site that two stores of the same folder put at once: each is in the file, or its store said it was not written")
    func keepsSitesPutAtOnce() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let outcomes = OSAllocatedUnfairLock(initialState: [(id: UUID, error: SiteStoreError?)]())
        let done = DispatchGroup()
        for (number, store) in [Self.store(folders.store), Self.store(folders.store)].enumerated() {
            done.enter()
            Thread.detachNewThread {
                for index in 0..<150 {
                    let site = try! Self.site("T\(number)-\(index)")
                    do {
                        _ = try store.apply(.put(site))
                        outcomes.withLock { $0.append((site.id, nil)) }
                    } catch {
                        outcomes.withLock { $0.append((site.id, error as? SiteStoreError ?? .cannotWrite(errno: 0))) }
                    }
                }
                done.leave()
            }
        }
        try #require(done.wait(timeout: .now() + 50) == .success)

        let all = outcomes.withLock { $0 }
        let written = Set(all.filter { $0.error == nil }.map(\.id))
        let inFile = Set(Self.store(folders.store).loadSites().sites.map(\.id))
        #expect(all.count == 300)
        #expect(written.subtracting(inFile).count == 0)
        #expect(inFile.isSubset(of: Set(all.map(\.id))))
        #expect(all.allSatisfy { $0.error == nil || $0.error == .busy })
        #expect(written.count > 150)
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    // Holds the lock of the folder of a store from a descriptor of its own, as another copy of the app would.
    private static func holdLock(_ folder: URL) throws -> Int32 {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(folder.appendingPathComponent(SiteStore.lockName).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(descriptor >= 0)
        try #require(Self.takesLock(descriptor))
        return descriptor
    }

    // Asks for the lock for ten seconds: a process another test is launching keeps a copy of the descriptor the store
    // just closed, and with it the lock, from its fork to its exec.
    static func takesLock(_ descriptor: Int32) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else {
                return false
            }
            usleep(1_000)
        }
        return true
    }

    @Test("Writes nothing and says so, without hanging, while another holds the lock of the folder, and reads as before; once let go, the next change goes in")
    func givesUpOnHeldLock() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let store = Self.store(folders.store)
        let a = try Self.site("A")
        let b = try Self.site("B")
        let x = RecentEntry(choice: .typed("x"), account: nil, seconds: 1)
        _ = try store.apply(.put(a))
        _ = try store.updateRecents { $0.note(x) }
        let sites = try Data(contentsOf: folders.store.appendingPathComponent(SiteStore.sitesName))
        let recents = try Data(contentsOf: folders.store.appendingPathComponent(SiteStore.recentsName))
        let held = try Self.holdLock(folders.store)

        let changed = Latch<[SiteStoreError?]>()
        Thread.detachNewThread {
            var errors: [SiteStoreError?] = []
            do {
                _ = try store.apply(.put(b))
                errors.append(nil)
            } catch {
                errors.append(error as? SiteStoreError)
            }
            do {
                _ = try store.updateRecents { $0.removeAll() }
                errors.append(nil)
            } catch {
                errors.append(error as? SiteStoreError)
            }
            changed.set(errors)
        }
        let errors = changed.wait(until: Date().addingTimeInterval(10))
        let read = store.loadSites()
        let readRecents = store.loadRecents()
        close(held)
        _ = changed.wait(until: Date().addingTimeInterval(10))

        #expect(errors == [.busy, .busy])
        #expect(read.sites == [a])
        #expect(read.state == .read(skipped: 0))
        #expect(readRecents.entries == [x])
        #expect(try Data(contentsOf: folders.store.appendingPathComponent(SiteStore.sitesName)) == sites)
        #expect(try Data(contentsOf: folders.store.appendingPathComponent(SiteStore.recentsName)) == recents)
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName, SiteStore.recentsName])
        #expect(try store.apply(.put(b)).sites == [a, b])
        #expect(try store.updateRecents { $0.removeAll() }.entries.isEmpty)
    }

    @Test("Keeps the lock in a file of the folder only its owner can read, and refuses a lock file that is a link or not a regular file")
    func keepsLockFile() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let store = Self.store(folders.store)
        let lock = folders.store.appendingPathComponent(SiteStore.lockName)
        _ = try store.apply(.put(try Self.site("A")))
        #expect(Self.permissions(lock.path) == 0o600)

        try FileManager.default.removeItem(at: lock)
        let elsewhere = folders.parent.appendingPathComponent("elsewhere")
        try #require(symlink(elsewhere.path, lock.path) == 0)
        #expect(throws: SiteStoreError.cannotWrite(errno: ELOOP)) {
            try store.apply(.put(try Self.site("B")))
        }
        #expect(!FileManager.default.fileExists(atPath: elsewhere.path))

        try FileManager.default.removeItem(at: lock)
        try #require(mkfifo(lock.path, 0o600) == 0)
        #expect(throws: SiteStoreError.cannotWrite(errno: EFTYPE)) {
            try store.updateRecents { $0.removeAll() }
        }
        #expect(store.loadSites().sites.map(\.name) == ["A"])
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    @Test("Loses no recent entry that two stores of the same folder note at once: each is in the file, or its store said it was not written")
    func keepsRecentsNotedAtOnce() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let outcomes = OSAllocatedUnfairLock(initialState: [(choice: RecentEntry.Choice, written: Bool)]())
        let done = DispatchGroup()
        for store in [Self.store(folders.store), Self.store(folders.store)] {
            done.enter()
            Thread.detachNewThread {
                for _ in 0..<(RecentList.limit / 2) {
                    let choice = RecentEntry.Choice.site(UUID())
                    let written = (try? store.updateRecents { $0.note(RecentEntry(choice: choice, account: nil, seconds: 1)) }) != nil
                    outcomes.withLock { $0.append((choice, written)) }
                }
                done.leave()
            }
        }
        try #require(done.wait(timeout: .now() + 50) == .success)

        let all = outcomes.withLock { $0 }
        let inFile = Set(Self.store(folders.store).loadRecents().entries.map(\.choice))
        #expect(all.count == RecentList.limit)
        #expect(Set(all.filter(\.written).map(\.choice)).subtracting(inFile).isEmpty)
        #expect(try Self.contents(folders.store) == [SiteStore.recentsName])
    }

    // Writes the file as another program would while a store writes: a new file of the same size and time, or the same
    // file with another size and the old time, or with the same size and another second or nanosecond.
    private static func writeMeanwhile(_ how: String, file: URL, bytes: [UInt8]) {
        var old = stat()
        stat(file.path, &old)
        var times = [old.st_atimespec, old.st_mtimespec]
        if how == "inode" {
            let other = file.deletingLastPathComponent().appendingPathComponent("other")
            try! Data(bytes).write(to: other)
            utimensat(AT_FDCWD, other.path, &times, 0)
            rename(other.path, file.path)
            return
        }
        let descriptor = open(file.path, O_WRONLY | O_TRUNC)
        _ = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        if how == "seconds" {
            times[1].tv_sec += 1
        } else if how == "nanoseconds" {
            times[1].tv_nsec = (times[1].tv_nsec + 1) % 1_000_000_000
        }
        futimens(descriptor, &times)
        close(descriptor)
    }

    @Test("Makes a change again on what another program wrote between reading and writing: a new file, or the same with another size or time", arguments: [
        ("inode", false), ("size", true), ("seconds", false), ("nanoseconds", false),
    ])
    func makesChangeAgain(how: String, keepsFirst: Bool) throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let a = try Self.site("A")
        let b = try Self.site("B")
        let c = try Self.site("C")
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        _ = try Self.store(folders.store).apply(.put(a))
        let meanwhile = keepsFirst ? [a, b] : [b]
        try #require(keepsFirst || SiteFile.encode(meanwhile).count == SiteFile.encode([a]).count)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let store = SiteStore(folder: folders.store, now: { Self.now }, beforeReplacing: {
            if calls.withLock({ $0 += 1; return $0 }) == 1 {
                Self.writeMeanwhile(how, file: file, bytes: SiteFile.encode(meanwhile))
            }
        })

        let applied = try store.apply(.put(c))

        #expect(calls.withLock { $0 } == 2)
        #expect(applied.sites == meanwhile + [c])
        #expect(store.loadSites().sites == meanwhile + [c])
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    @Test("Makes a change of the recents again on what another program wrote between reading and writing")
    func makesRecentsChangeAgain() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let x = RecentEntry(choice: .typed("x"), account: nil, seconds: 1)
        let y = RecentEntry(choice: .typed("y"), account: nil, seconds: 2)
        let file = folders.store.appendingPathComponent(SiteStore.recentsName)
        _ = try Self.store(folders.store).updateRecents { $0.removeAll() }
        var written = RecentList()
        written.note(x)
        let meanwhile = written.encoded()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let store = SiteStore(folder: folders.store, now: { Self.now }, beforeReplacing: {
            if calls.withLock({ $0 += 1; return $0 }) == 1 {
                Self.writeMeanwhile("inode", file: file, bytes: meanwhile)
            }
        })

        #expect(try store.updateRecents { $0.note(y) }.entries == [y, x])
        #expect(calls.withLock { $0 } == 2)
        #expect(store.loadRecents().entries == [y, x])
    }

    @Test("Gives up, says so and leaves no file of its own when another program writes the file each time it is about to write")
    func givesUpWhenAlwaysChanged() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let a = try Self.site("A")
        let file = folders.store.appendingPathComponent(SiteStore.sitesName)
        _ = try Self.store(folders.store).apply(.put(a))
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let store = SiteStore(folder: folders.store, now: { Self.now }, beforeReplacing: {
            let call = calls.withLock { $0 += 1; return $0 }
            Self.writeMeanwhile("inode", file: file, bytes: SiteFile.encode([a, try! Self.site("Other \(call)")]))
        })

        #expect(throws: SiteStoreError.changedMeanwhile) {
            try store.apply(.put(try Self.site("C")))
        }
        #expect(calls.withLock { $0 } == SiteStore.retries + 1)
        #expect(store.loadSites().sites.map(\.name) == ["A", "Other \(SiteStore.retries + 1)"])
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    @Test("Writes the sites and the recents in the file a link leads to, and leaves the link", arguments: [SiteStore.sitesName, SiteStore.recentsName])
    func writesThroughLink(name: String) throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let elsewhere = folders.parent.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let target = elsewhere.appendingPathComponent("synced.json")
        let a = try Self.site("A")
        let b = try Self.site("B")
        let x = RecentEntry(choice: .typed("x"), account: nil, seconds: 1)
        let y = RecentEntry(choice: .typed("y"), account: nil, seconds: 2)
        var first = RecentList()
        first.note(x)
        try Data(name == SiteStore.sitesName ? SiteFile.encode([a]) : first.encoded()).write(to: target)
        let link = folders.store.appendingPathComponent(name)
        try #require(symlink(target.path, link.path) == 0)
        let store = Self.store(folders.store)

        if name == SiteStore.sitesName {
            #expect(try store.apply(.put(b)).sites == [a, b])
            #expect(try SiteFile.decode(Array(try Data(contentsOf: target))).sites == [a, b])
        } else {
            #expect(try store.updateRecents { $0.note(y) }.entries == [y, x])
            #expect(try RecentList.decode(Array(try Data(contentsOf: target))).list.entries == [y, x])
        }

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(try Self.contents(folders.store) == [name])
        #expect(try Self.contents(elsewhere) == ["synced.json"])
    }

    @Test("Sets aside, beside itself, the file a link leads to when it cannot be read whole, and writes there")
    func setsAsideThroughLink() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let elsewhere = folders.parent.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let target = elsewhere.appendingPathComponent("synced.json")
        try Data("{".utf8).write(to: target)
        let link = folders.store.appendingPathComponent(SiteStore.sitesName)
        try #require(symlink(target.path, link.path) == 0)
        let a = try Self.site("A")

        let applied = try Self.store(folders.store).apply(.put(a))

        let aside = elsewhere.appendingPathComponent(Self.setAsideName.replacingOccurrences(of: SiteStore.sitesName, with: "synced.json"))
        #expect(applied.setAside == aside.path)
        #expect(try Data(contentsOf: aside) == Data("{".utf8))
        #expect(try SiteFile.decode(Array(try Data(contentsOf: target))).sites == [a])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(try Self.contents(folders.store) == [SiteStore.sitesName])
    }

    @Test("Writes over a link that leads to nothing, or to what is not a regular file, as it did, and leaves what it led to")
    func writesOverLinkToNothing() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let folder = folders.parent.appendingPathComponent("a-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let link = folders.store.appendingPathComponent(SiteStore.recentsName)
        let x = RecentEntry(choice: .typed("x"), account: nil, seconds: 1)

        for target in [folders.parent.appendingPathComponent("nothing"), folder] {
            try? FileManager.default.removeItem(at: link)
            try #require(symlink(target.path, link.path) == 0)

            #expect(try Self.store(folders.store).updateRecents { $0.note(x) }.entries == [x])

            #expect(Self.permissions(link.path) == 0o600)
            #expect(try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType == .typeRegular)
        }
        #expect(!FileManager.default.fileExists(atPath: folders.parent.appendingPathComponent("nothing").path))
        #expect(try Self.contents(folder).isEmpty)
    }

    @Test("Keeps the sites two stores of the same folder put, one after the other, without loading in between")
    func keepsWhatAnotherStorePut() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let first = Self.store(folders.store)
        let second = Self.store(folders.store)
        let a = try Self.site("A")
        let b = try Self.site("B")

        _ = try first.apply(.put(a))
        let applied = try second.apply(.put(b))

        #expect(applied.sites == [a, b])
        #expect(first.loadSites().sites == [a, b])
    }

    @Test("Keeps the recent entries two stores of the same folder noted")
    func keepsWhatAnotherStoreNoted() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let first = Self.store(folders.store)
        let second = Self.store(folders.store)
        let x = RecentEntry(choice: .typed("x"), account: nil, seconds: 1)
        let y = RecentEntry(choice: .site(UUID()), account: ServerAccount(text: "u@y:22"), seconds: 2)

        _ = try first.updateRecents { $0.note(x) }
        let updated = try second.updateRecents { $0.note(y) }

        #expect(updated.entries == [y, x])
        #expect(first.loadRecents().entries == [y, x])
        #expect(Self.permissions(folders.store.appendingPathComponent(SiteStore.recentsName).path) == 0o600)
        #expect(try Self.contents(folders.store) == [SiteStore.recentsName])
    }

    @Test("Writes over an unreadable recents file without setting it aside")
    func overwritesUnreadableRecents() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        try Data("{".utf8).write(to: folders.store.appendingPathComponent(SiteStore.recentsName))
        let store = Self.store(folders.store)
        let x = RecentEntry(choice: .typed("x"), account: nil, seconds: 1)

        #expect(store.loadRecents() == RecentList())
        let updated = try store.updateRecents { $0.note(x) }

        #expect(updated.entries == [x])
        #expect(store.loadRecents().entries == [x])
        #expect(try Self.contents(folders.store) == [SiteStore.recentsName])
    }

    @Test("Never touches a recents file of a newer version")
    func leavesNewerRecents() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        try FileManager.default.createDirectory(at: folders.store, withIntermediateDirectories: false)
        let file = folders.store.appendingPathComponent(SiteStore.recentsName)
        let bytes = Data(#"{"version": 2, "recents": []}"#.utf8)
        try bytes.write(to: file)
        let store = Self.store(folders.store)

        #expect(throws: SiteStoreError.newerVersion) {
            try store.updateRecents { $0.removeAll() }
        }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try Self.contents(folders.store) == [SiteStore.recentsName])
    }

    @Test("Writes no text of a password a person typed as a user, since no site could be made with it")
    func writesNoPassword() throws {
        let folders = try Self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.parent) }
        let store = Self.store(folders.store)
        let password = "hunter2 correct horse"

        #expect(throws: ConnectionTargetError.invalidUser) {
            _ = try SavedSite(name: "Web", target: try ConnectionTarget(user: password, host: "h", port: 22))
        }
        _ = try store.apply(.put(try Self.site("Web")))
        _ = try store.updateRecents { $0.note(RecentEntry(choice: .typed("h"), account: nil, seconds: 1)) }

        for name in try Self.contents(folders.store) {
            let bytes = try Data(contentsOf: folders.store.appendingPathComponent(name))
            #expect(bytes.range(of: Data(password.utf8)) == nil)
            #expect(bytes.range(of: Data("hunter2".utf8)) == nil)
        }
    }
}
