// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Testing
@testable import Core

@Suite("Folder of the copies of files being edited", .timeLimit(.minutes(2)), .onOwnThreads)
struct EditStoreTests {
    enum Loose: String, CaseIterable, Sendable {
        case downloading, sameIdle, sameRecent, differs, noBase, unreadable, linkToBase, lockIsLink, uploadingSame

        var removed: Bool {
            self == .downloading || self == .sameIdle
        }

        var idle: TimeInterval {
            [.downloading, .sameRecent].contains(self) ? 3_600 : 25 * 3_600
        }
    }

    static func make(_ loose: Loose, in store: EditStore, parent: URL) throws -> URL {
        let state: EditRecord.State = switch loose {
        case .downloading, .lockIsLink: .downloading
        case .uploadingSame: .uploading(before: FileAttributes(size: 4), after: FileAttributes(size: 5))
        default: .open
        }
        let copy = try EditFixtures.copy(in: store, state: state)
        let folder = EditFixtures.folder(of: copy)
        let file = EditFixtures.file(of: copy)
        switch loose {
        case .sameIdle, .sameRecent, .uploadingSame:
            break
        case .downloading, .differs:
            try Data("adios".utf8).write(to: file)
        case .noBase:
            try FileManager.default.removeItem(at: folder.appendingPathComponent("base"))
        case .unreadable:
            try Data("{".utf8).write(to: folder.appendingPathComponent("record.json"))
        case .linkToBase:
            let outside = parent.appendingPathComponent("same")
            try Data("hola".utf8).write(to: outside)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        case .lockIsLink:
            let outside = parent.appendingPathComponent("lock")
            try Data().write(to: outside)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("lock"))
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("lock"), withDestinationURL: outside)
        }
        copy.release()
        return folder
    }

    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    @Test("Refuses an Editing.noindex that is a link, even to a private folder")
    func refusesLink() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let real = parent.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: parent.appendingPathComponent(EditStore.folderName), withDestinationURL: real)

        #expect(throws: EditStoreError.isLink) {
            try EditFixtures.store(parent)
        }
    }

    @Test("Refuses an Editing.noindex that is a file")
    func refusesFile() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        try Data().write(to: parent.appendingPathComponent(EditStore.folderName))

        #expect(throws: EditStoreError.notFolder) {
            try EditFixtures.store(parent)
        }
    }

    @Test("Refuses an Editing.noindex others can read")
    func refusesOpenFolder() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = parent.appendingPathComponent(EditStore.folderName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try #require(chmod(folder.path, 0o755) == 0)

        #expect(throws: EditStoreError.notPrivate) {
            try EditFixtures.store(parent)
        }
        #expect(Fixtures.permissions(folder) == 0o755)
    }

    @Test("Refuses an Editing.noindex of another user")
    func refusesOtherOwner() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        _ = try EditFixtures.store(parent)

        #expect(throws: EditStoreError.notOwned) {
            try EditStore(parent: Array(parent.path.utf8), owner: geteuid() + 1)
        }
    }

    @Test("Says when the folder it goes in cannot be opened")
    func refusesMissingParent() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }

        #expect(throws: EditStoreError.cannotCreate(ENOENT)) {
            try EditFixtures.store(parent.appendingPathComponent("missing"))
        }
        #expect(throws: EditStoreError.cannotCreate(EINVAL)) {
            try EditStore(parent: Array(parent.path.utf8) + [0] + Array("missing".utf8))
        }
        #expect(Fixtures.names(in: parent).isEmpty)
    }

    @Test("Makes Editing.noindex in 700 and out of backups, opens it again, and marks one that was not marked")
    func makesFolder() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = parent.appendingPathComponent(EditStore.folderName)
        let other = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: other) }
        let unmarked = other.appendingPathComponent(EditStore.folderName)
        try FileManager.default.createDirectory(at: unmarked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        let store = try EditFixtures.store(parent)
        _ = try EditFixtures.store(parent)
        _ = try EditFixtures.store(other)

        #expect(store.path == Array(folder.path.utf8))
        #expect(Fixtures.permissions(folder) == 0o700)
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try unmarked.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test("Gives each new copy a folder of its own, named with 32 lowercase hex digits")
    func givesNewFolders() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)

        let first = try store.create(try EditFixtures.record())
        let second = try store.create(try EditFixtures.record())

        #expect(first.id != second.id)
        for id in [first.id, second.id] {
            #expect(id.count == 32)
            #expect(id.allSatisfy { "0123456789abcdef".contains($0) })
        }
        #expect(EditFixtures.entries(store) == [first.id, second.id].sorted())
        #expect(first.filePath == store.path + Array("/\(first.id)/file/nginx.conf".utf8))
    }

    @Test("Leaves no folder behind when the record cannot be written")
    func leavesNothingForBadRecord() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        var record = try EditFixtures.record()
        record.remotePath = []

        #expect(throws: EditRecordError.emptyPath) {
            try store.create(record)
        }
        #expect(EditFixtures.entries(store).isEmpty)
    }

    @Test("Gives no copy another store holds, and gives it once let go, with its record and its files")
    func lockKeepsOthersOut() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let first = try EditFixtures.store(parent)
        let second = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: first)
        let server = try EditFixtures.identity()

        #expect(second.takeLoose(of: server).isEmpty)

        copy.release()
        let taken = EditFixtures.takeLoose(1, of: server, from: second)

        #expect(taken.map(\.id) == [copy.id])
        #expect(taken.first?.record == copy.record)
        #expect(EditFixtures.bytes(EditFixtures.file(of: copy)) == Array("hola".utf8))
        #expect(first.takeLoose(of: server).isEmpty)
    }

    @Test("Gives the loose copies of that account and jump whatever the key, and none being downloaded or unreadable")
    func takesThatAccount() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let jump = "eloy@bastion:22"
        let server = try EditFixtures.identity(jump: jump)
        let made: [(String, ServerIdentity, EditRecord.State)] = [
            ("same.conf", server, .open),
            ("otherKey.conf", try EditFixtures.identity(jump: jump, fingerprint: EditFixtures.otherFingerprint), .open),
            ("noKey.conf", try EditFixtures.identity(jump: jump, fingerprint: nil), .uploading(before: FileAttributes(), after: FileAttributes())),
            ("otherAccount.conf", try EditFixtures.identity("www@intranet:22", jump: jump), .open),
            ("noJump.conf", try EditFixtures.identity(), .open),
            ("otherJump.conf", try EditFixtures.identity(jump: "eloy@bastion:2222"), .open),
            ("downloading.conf", server, .downloading),
            ("unreadable.conf", server, .open),
        ]
        for (name, identity, state) in made {
            let copy = try EditFixtures.copy(in: store, name, server: identity, state: state)
            if name == "unreadable.conf" {
                try Data("[]".utf8).write(to: EditFixtures.folder(of: copy).appendingPathComponent("record.json"))
            }
            copy.release()
        }

        let taken = EditFixtures.takeLoose(3, of: server, from: store)

        #expect(Set(taken.map { String(decoding: $0.record.name.bytes, as: UTF8.self) }) == ["same.conf", "otherKey.conf", "noKey.conf"])
        #expect(EditFixtures.entries(store).count == made.count)
    }

    @Test("Sweeps each kind of loose copy by its rule", arguments: Loose.allCases)
    func sweeps(loose: Loose) throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let folder = try Self.make(loose, in: store, parent: parent)

        var report = SweepReport()
        if loose.removed {
            #expect(EditFixtures.eventually {
                report = store.sweep(now: Date().addingTimeInterval(loose.idle))
                return report.removed == 1
            })
            #expect(!Self.exists(folder))
            #expect(report == SweepReport(removed: 1, kept: 0, overLimit: false))
        } else {
            report = store.sweep(now: Date().addingTimeInterval(loose.idle))
            #expect(Self.exists(folder))
            #expect(report == SweepReport(removed: 0, kept: 1, overLimit: false))
        }
        #expect(EditFixtures.bytes(parent.appendingPathComponent("same")) == (loose == .linkToBase ? Array("hola".utf8) : nil))
    }

    @Test("Removes a copy equal to its base once 24 hours pass since it was last touched, not a second before")
    func sweepsAfterADay() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let touched = try copy.lastTouched()
        let folder = EditFixtures.folder(of: copy)
        copy.release()

        let early = store.sweep(now: touched.addingTimeInterval(24 * 3_600 - 1))

        #expect(early.removed == 0)
        #expect(Self.exists(folder))
        #expect(EditFixtures.eventually {
            store.sweep(now: touched.addingTimeInterval(24 * 3_600 + 1)).removed == 1
        })
        #expect(!Self.exists(folder))
    }

    @Test("Leaves alone a copy another store holds, whatever it holds")
    func sweepLeavesHeld() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let first = try EditFixtures.store(parent)
        let second = try EditFixtures.store(parent)
        let downloading = try EditFixtures.copy(in: first, state: .downloading)
        let same = try EditFixtures.copy(in: first)

        let report = second.sweep(now: Date().addingTimeInterval(25 * 3_600))

        #expect(report == SweepReport(removed: 0, kept: 2, overLimit: false))
        #expect(Self.exists(EditFixtures.folder(of: downloading)))
        #expect(Self.exists(EditFixtures.folder(of: same)))
    }

    @Test("Leaves alone what is not a copy, and follows no link named like one")
    func leavesWhatIsNotACopy() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let folder = EditFixtures.url(store.path)
        let outsides = [("ab", EditRecord.State.downloading), ("ef", .open)].map { hex, state in
            (parent.appendingPathComponent("outside-\(hex)"), String(repeating: hex, count: 16), state)
        }
        for (outside, hex, state) in outsides {
            try FileManager.default.createDirectory(at: outside.appendingPathComponent("file"), withIntermediateDirectories: true)
            try Data(try EditFixtures.record(state: state).encoded()).write(to: outside.appendingPathComponent("record.json"))
            try Data().write(to: outside.appendingPathComponent("lock"))
            try Data("x".utf8).write(to: outside.appendingPathComponent("file/nginx.conf"))
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(hex), withDestinationURL: outside)
        }
        try Data().write(to: folder.appendingPathComponent(String(repeating: "cd", count: 16)))
        try Data().write(to: folder.appendingPathComponent(".DS_Store"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("notes"), withIntermediateDirectories: false)
        let before = EditFixtures.entries(store)

        let report = store.sweep(now: Date().addingTimeInterval(25 * 3_600))
        let summary = store.summary()
        let taken = store.takeLoose(of: try EditFixtures.identity())

        #expect(report == SweepReport(removed: 0, kept: 0, overLimit: false))
        #expect(summary == Summary(unsent: [:], unreadable: 0, overLimit: false))
        #expect(taken.isEmpty)
        #expect(EditFixtures.entries(store) == before)
        for (outside, _, _) in outsides {
            #expect(Fixtures.names(in: outside) == ["file", "lock", "record.json"])
        }
    }

    @Test("Looks at no more than 1,000 entries, says so, and removes nothing past them")
    func stopsAtLimit() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        var atLimit = Summary()
        let copy = try store.create(try EditFixtures.record(state: .downloading))
        let original = EditFixtures.folder(of: copy)
        copy.release()
        let folder = EditFixtures.url(store.path)
        for number in 1...EditStore.mostEntries {
            try #require(clonefile(original.path, folder.appendingPathComponent(String(format: "%032x", number)).path, 0) == 0)
            if number == EditStore.mostEntries - 1 {
                atLimit = store.summary()
            }
        }

        let summary = store.summary()
        let report = store.sweep(now: Date())

        let left = EditFixtures.entries(store).count
        #expect(atLimit == Summary(unsent: [:], unreadable: 0, overLimit: false))
        #expect(summary == Summary(unsent: [:], unreadable: 0, overLimit: true))
        #expect(report.overLimit)
        #expect(report.removed + report.kept == EditStore.mostEntries)
        #expect(left == EditStore.mostEntries + 1 - report.removed)
        #expect(left >= 1)
    }

    @Test("Counts by account the copies that differ from their base or were uploading, and those it cannot read, without taking any lock")
    func summarizes() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let first = try EditFixtures.store(parent)
        let second = try EditFixtures.store(parent)
        let web = try EditFixtures.identity()
        let other = try EditFixtures.identity("eloy@pi:2222", fingerprint: nil)
        let held = try EditFixtures.copy(in: first, "held.conf", server: web)
        let made: [(String, ServerIdentity, EditRecord.State, Bool)] = [
            ("loose.conf", web, .open, true),
            ("same.conf", web, .open, false),
            ("uploading.conf", web, .uploading(before: FileAttributes(size: 4), after: FileAttributes(size: 5)), false),
            ("downloading.conf", web, .downloading, true),
            ("other.conf", other, .open, true),
            ("unreadable.conf", web, .open, true),
        ]
        try Data("adios".utf8).write(to: EditFixtures.file(of: held))
        for (name, identity, state, changed) in made {
            let copy = try EditFixtures.copy(in: first, name, server: identity, state: state)
            if changed {
                try Data("adios".utf8).write(to: EditFixtures.file(of: copy))
            }
            if name == "unreadable.conf" {
                let encoded = copy.record.encoded()
                let padded = encoded + [UInt8](repeating: 0x20, count: EditRecord.maxBytes + 1 - encoded.count)
                try Data(padded).write(to: EditFixtures.folder(of: copy).appendingPathComponent("record.json"))
            }
            copy.release()
        }

        let summary = second.summary()

        #expect(summary == Summary(unsent: [Summary.Server(web): 3, Summary.Server(other): 1], unreadable: 1, overLimit: false))
        #expect(second.takeLoose(of: web).allSatisfy { $0.id != held.id })
    }

    @Test("Counts and discards the copies of an account by its jump: those through one jump are not those through another")
    func tellsJumpsApart() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let first = Summary.Server(try EditFixtures.identity(jump: "eloy@bastion-a:22"))
        let second = Summary.Server(try EditFixtures.identity(jump: "eloy@bastion-b:22"))
        let copies = try [
            EditFixtures.copy(in: store, "a.conf", server: try EditFixtures.identity(jump: "eloy@bastion-a:22")),
            EditFixtures.copy(in: store, "b.conf", server: try EditFixtures.identity(jump: "eloy@bastion-b:22")),
        ]
        for copy in copies {
            try Data("adios".utf8).write(to: EditFixtures.file(of: copy))
        }
        let folders = copies.map(EditFixtures.folder(of:))
        copies.forEach { $0.release() }

        let before = store.summary()
        var removed = 0
        #expect(EditFixtures.eventually {
            removed += store.discardLoose(of: first).removed
            return removed >= 1
        })

        #expect(before == Summary(unsent: [first: 1, second: 1]))
        #expect(removed == 1)
        #expect(!Self.exists(folders[0]))
        #expect(Self.exists(folders[1]))
        #expect(store.summary() == Summary(unsent: [second: 1]))
    }

    // MARK: - Discarding

    @Test("Discards every loose copy of an account and its jump, whatever its key or state, counts those that were uploading, and leaves those of other jumps, other accounts and those it cannot read")
    func discardsAccount() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let web = try EditFixtures.identity()
        let made: [(String, ServerIdentity, EditRecord.State, Bool)] = [
            ("same.conf", web, .open, true),
            ("changed.conf", web, .open, true),
            ("uploading.conf", web, .uploading(before: FileAttributes(size: 4), after: FileAttributes(size: 5)), true),
            ("downloading.conf", web, .downloading, true),
            ("otherJump.conf", try EditFixtures.identity(jump: "eloy@bastion:22"), .open, false),
            ("otherKey.conf", try EditFixtures.identity(fingerprint: EditFixtures.otherFingerprint), .open, true),
            ("noKey.conf", try EditFixtures.identity(fingerprint: nil), .open, true),
            ("otherAccount.conf", try EditFixtures.identity("www@intranet:22"), .open, false),
            ("otherPort.conf", try EditFixtures.identity("web@intranet:2222"), .open, false),
            ("unreadable.conf", web, .open, false),
        ]
        var folders: [String: URL] = [:]
        for (name, identity, state, _) in made {
            let copy = try EditFixtures.copy(in: store, name, server: identity, state: state)
            if name == "changed.conf" {
                try Data("adios".utf8).write(to: EditFixtures.file(of: copy))
            }
            if name == "unreadable.conf" {
                try Data("{".utf8).write(to: EditFixtures.folder(of: copy).appendingPathComponent("record.json"))
            }
            folders[name] = EditFixtures.folder(of: copy)
            copy.release()
        }

        var removed = 0
        var uploading = 0
        var last = DiscardReport()
        #expect(EditFixtures.eventually {
            last = store.discardLoose(of: Summary.Server(web))
            removed += last.removed
            uploading += last.uploading
            return removed >= 6
        })

        #expect(removed == 6)
        #expect(uploading == 1)
        #expect(last.held == 0 && last.failed == 0 && !last.overLimit)
        for (name, _, _, discarded) in made {
            #expect(Self.exists(try #require(folders[name])) == !discarded, "\(name)")
        }
        #expect(EditFixtures.entries(store).count == 4)
        #expect(EditFixtures.bytes(try #require(folders["otherAccount.conf"]).appendingPathComponent("file/otherAccount.conf")) == Array("hola".utf8))
    }

    @Test("Leaves a copy of the account another store holds, and counts it; one of another account held there is not counted")
    func discardLeavesHeld() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let first = try EditFixtures.store(parent)
        let second = try EditFixtures.store(parent)
        let held = try EditFixtures.copy(in: first, "held.conf")
        let otherHeld = try EditFixtures.copy(in: first, "other.conf", server: try EditFixtures.identity("root@db:22"))
        defer { [held, otherHeld].forEach { $0.release() } }
        try Data("adios".utf8).write(to: EditFixtures.file(of: held))

        let report = second.discardLoose(of: Summary.Server(try EditFixtures.identity()))

        #expect(report == DiscardReport(removed: 0, held: 1, failed: 0, overLimit: false))
        #expect(Self.exists(EditFixtures.folder(of: held)))
        #expect(Self.exists(EditFixtures.folder(of: otherHeld)))
        #expect(EditFixtures.bytes(EditFixtures.file(of: held)) == Array("adios".utf8))
        #expect(throws: Never.self) { try held.save(held.record) }
    }

    @Test("Follows no link named like a copy, nor one inside a copy, and removes nothing outside the folder of the copies")
    func discardFollowsNoLink() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let folder = EditFixtures.url(store.path)
        let outside = parent.appendingPathComponent("outside-copy")
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("file"), withIntermediateDirectories: true)
        try Data(try EditFixtures.record().encoded()).write(to: outside.appendingPathComponent("record.json"))
        try Data().write(to: outside.appendingPathComponent("lock"))
        try Data("x".utf8).write(to: outside.appendingPathComponent("file/nginx.conf"))
        let named = folder.appendingPathComponent(String(repeating: "ab", count: 16))
        try FileManager.default.createSymbolicLink(at: named, withDestinationURL: outside)
        let target = parent.appendingPathComponent("target.txt")
        try Data("keep".utf8).write(to: target)
        let outsideFolder = parent.appendingPathComponent("outside-folder")
        try FileManager.default.createDirectory(at: outsideFolder, withIntermediateDirectories: false)
        try Data("inside".utf8).write(to: outsideFolder.appendingPathComponent("inside.txt"))
        let copy = try EditFixtures.copy(in: store)
        let file = EditFixtures.file(of: copy)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        try FileManager.default.createSymbolicLink(
            at: file.deletingLastPathComponent().appendingPathComponent("folder"), withDestinationURL: outsideFolder
        )
        let copyFolder = EditFixtures.folder(of: copy)
        copy.release()

        let web = Summary.Server(try EditFixtures.identity())
        var removed = 0
        #expect(EditFixtures.eventually {
            removed += store.discardLoose(of: web).removed
            return removed >= 1
        })

        #expect(removed == 1)
        #expect(!Self.exists(copyFolder))
        #expect(Self.exists(named))
        #expect(EditFixtures.bytes(target) == Array("keep".utf8))
        #expect(Fixtures.names(in: outsideFolder) == ["inside.txt"])
        #expect(Fixtures.names(in: outside) == ["file", "lock", "record.json"])
        #expect(EditFixtures.bytes(outside.appendingPathComponent("file/nginx.conf")) == Array("x".utf8))
    }

    @Test("Looks at no more than 1,000 entries when discarding, says so, and discards nothing past them")
    func discardStopsAtLimit() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let elsewhere = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let source = try EditFixtures.copy(in: try EditFixtures.store(elsewhere))
        let original = EditFixtures.folder(of: source)
        source.release()
        let store = try EditFixtures.store(parent)
        let folder = EditFixtures.url(store.path)
        for number in 1...(EditStore.mostEntries + 1) {
            try #require(clonefile(original.path, folder.appendingPathComponent(String(format: "%032x", number)).path, 0) == 0)
        }

        let report = store.discardLoose(of: Summary.Server(try EditFixtures.identity()))

        #expect(report == DiscardReport(removed: EditStore.mostEntries, held: 0, failed: 0, overLimit: true))
        #expect(EditFixtures.entries(store).count == 1)
    }

    @Test("Counts a copy of the account it could not remove whole, keeps its record, and goes on with the others")
    func discardCountsFailures() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let stuck = try EditFixtures.copy(in: store, "stuck.conf")
        let locked = EditFixtures.file(of: stuck).deletingLastPathComponent().appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: locked.appendingPathComponent("inside"))
        try #require(chmod(locked.path, 0o500) == 0)
        defer { chmod(locked.path, 0o700) }
        let other = try EditFixtures.copy(in: store, "other.conf")
        let folders = [stuck, other].map(EditFixtures.folder(of:))
        [stuck, other].forEach { $0.release() }

        let web = Summary.Server(try EditFixtures.identity())
        var removed = 0
        var last = DiscardReport()
        #expect(EditFixtures.eventually {
            last = store.discardLoose(of: web)
            removed += last.removed
            return removed >= 1 && last.held == 0
        })

        #expect(removed == 1)
        #expect(last.failed == 1)
        #expect(Self.exists(folders[0].appendingPathComponent("record.json")))
        #expect(!Self.exists(folders[1]))
    }
}
