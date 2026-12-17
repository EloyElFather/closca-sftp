// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Server catalog", .timeLimit(.minutes(2)))
@MainActor
struct ServerCatalogTests {
    private static func site(_ name: String, id: UUID = UUID(), target: String = "eloy@host:22") throws -> SavedSite {
        try SavedSite(id: id, name: name, target: try ConnectionTarget(parsing: target))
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

    // How many descriptors of this program are open on a path.
    private static func descriptors(at url: URL) -> Int {
        var found = 0
        for descriptor in 0..<getdtablesize() {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else {
                continue
            }
            let length = buffer.firstIndex(of: 0) ?? buffer.count
            if String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self) == url.path {
                found += 1
            }
        }
        return found
    }

    private static func inode(_ url: URL) -> UInt64? {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            return nil
        }
        return info.st_ino
    }

    @Test("Starts with nothing, no notice and room for sites when there are no files")
    func startsEmpty() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog

        await catalog.start()

        #expect(catalog.sites.isEmpty)
        #expect(catalog.recents.isEmpty)
        #expect(catalog.aliases.isEmpty)
        #expect(catalog.notice == nil)
        #expect(catalog.canAddSites)
        #expect(!FileManager.default.fileExists(atPath: temporary.storeFolder.path))
    }

    @Test("Keeps the saved sites by name, as the Finder does, and by id when two have the same name; another catalog of the folder sees them")
    func savesSites() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

        for site in [try Self.site("web10"), try Self.site("same", id: second), try Self.site("web2"), try Self.site("same", id: first)] {
            #expect(await catalog.save(site))
        }

        #expect(catalog.sites.map(\.name) == ["same", "same", "web2", "web10"])
        #expect(catalog.sites.prefix(2).map(\.id) == [first, second])
        let other = ServerCatalog(store: SiteStore(folder: temporary.storeFolder), sshFolder: temporary.sshFolder.path, home: temporary.folder.path)
        defer { other.stop() }
        await other.start()
        #expect(other.sites == catalog.sites)
        #expect(catalog.notice == nil)
    }

    @Test("Puts a site saved again in place of the one with its id, and takes one away")
    func replacesAndRemovesSites() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let a = try Self.site("a")
        #expect(await catalog.save(a))
        #expect(await catalog.save(try Self.site("b")))

        #expect(await catalog.save(try Self.site("z", id: a.id)))
        #expect(catalog.sites.map(\.name) == ["b", "z"])

        #expect(await catalog.remove(a.id))
        #expect(catalog.sites.map(\.name) == ["b"])
        #expect(temporary.store.loadSites().sites.map(\.name) == ["b"])
    }

    @Test("Saves and removes on a thread of its own, so the main thread stays free meanwhile")
    func keepsMainThreadFree() async throws {
        let answered = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        // The store asks the time only when it sets a file aside; then it waits for the main thread to run something.
        let temporary = try TemporaryCatalog(now: {
            let ran = Latch<Bool>()
            DispatchQueue.main.async { ran.set(true) }
            let result = ran.wait(until: Date().addingTimeInterval(30)) ?? false
            answered.withLock { $0.append(result) }
            return Date(timeIntervalSince1970: 1_796_800_000)
        })
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let a = try Self.site("a")

        try temporary.writeSites("{")
        #expect(await catalog.save(a))
        try temporary.writeSites("{")
        #expect(await catalog.remove(a.id))

        #expect(answered.withLock { $0 } == [true, true])
    }

    @Test("Says how many sites were skipped, and where the file went once it is set aside on saving")
    func tellsSkippedSites() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let good = try Self.site("good")
        try temporary.writeSites(#"{"version": 1, "sites": [{"id": "\#(good.id.uuidString)", "name": "good", "host": "h"}, {"id": "x"}]}"#)
        let catalog = temporary.catalog

        await catalog.start()

        #expect(catalog.notice == .sitesSkipped(1))
        #expect(catalog.sites.map(\.name) == ["good"])
        #expect(catalog.canAddSites)

        #expect(await catalog.save(try Self.site("new")))

        guard case .setAside(let path) = catalog.notice else {
            Issue.record("The notice is \(String(describing: catalog.notice))")
            return
        }
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(catalog.sites.map(\.name) == ["good", "new"])
    }

    @Test("Says a file of sites could not be read, shows no site, and sets it aside on saving", arguments: ["", "{", "[1,2]"])
    func tellsUnreadableFile(text: String) async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        try temporary.writeSites(text)
        let catalog = temporary.catalog

        await catalog.start()

        #expect(catalog.notice == .unreadable)
        #expect(catalog.sites.isEmpty)
        #expect(catalog.canAddSites)

        #expect(await catalog.save(try Self.site("new")))
        guard case .setAside(let path) = catalog.notice else {
            Issue.record("The notice is \(String(describing: catalog.notice))")
            return
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(text.utf8))
    }

    @Test("Leaves a file of a newer app alone: no site, no room for one, and nothing saved or removed")
    func leavesNewerFileAlone() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        try temporary.writeSites(#"{"version": 2, "sites": []}"#)
        let before = temporary.sitesBytes()
        let catalog = temporary.catalog

        await catalog.start()

        #expect(catalog.notice == .newerVersion)
        #expect(!catalog.canAddSites)
        #expect(catalog.sites.isEmpty)
        #expect(await catalog.save(try Self.site("a")) == false)
        #expect(await catalog.remove(UUID()) == false)
        #expect(catalog.sites.isEmpty)
        #expect(temporary.sitesBytes() == before)
    }

    @Test("Leaves alone a file that a newer app wrote after it was read, saves nothing and says so at once")
    func leavesFileMadeNewerAlone() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        try temporary.writeSites(SiteFile.encode([try Self.site("a")]))
        let catalog = temporary.catalog
        await catalog.start()
        try temporary.writeSites(#"{"version": 2, "sites": []}"#)
        let before = temporary.sitesBytes()

        #expect(await catalog.save(try Self.site("b")) == false)

        #expect(catalog.notice == .newerVersion)
        #expect(!catalog.canAddSites)
        #expect(catalog.sites.isEmpty)
        #expect(temporary.sitesBytes() == before)
    }

    @Test("Keeps until the app quits a site it could not save, and hides one it could not remove, saying why")
    func keepsChangesItCouldNotSave() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let kept = try Self.site("kept")
        let other = try Self.site("other")
        #expect(await catalog.save(kept))
        #expect(chmod(temporary.storeFolder.path, 0o500) == 0)

        let unsaved = try Self.site("unsaved")
        #expect(await catalog.save(unsaved) == false)
        #expect(await catalog.save(other) == false)

        #expect(catalog.notice == .cannotSave(.cannotWrite(errno: EACCES)))
        #expect(catalog.sites.map(\.name) == ["kept", "other", "unsaved"])
        #expect(await catalog.remove(kept.id) == false)
        #expect(await catalog.remove(other.id) == false)
        #expect(catalog.sites.map(\.name) == ["unsaved"])
        await catalog.reloadSites()
        #expect(catalog.sites.map(\.name) == ["unsaved"])
        #expect(temporary.store.loadSites().sites.map(\.name) == ["kept"])

        #expect(chmod(temporary.storeFolder.path, 0o700) == 0)
        #expect(await catalog.save(try Self.site("saved", id: unsaved.id)))
        #expect(catalog.sites.map(\.name) == ["saved"])
        #expect(await catalog.save(kept))
        #expect(catalog.sites.map(\.name) == ["kept", "saved"])
        await catalog.reloadSites()
        #expect(catalog.sites.map(\.name) == ["kept", "saved"])
        #expect(temporary.store.loadSites().sites.map(\.name) == ["kept", "saved"])
    }

    @Test("Shows again a site it could not remove once it could not save it either")
    func showsSiteSavedAfterFailedRemoval() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let site = try Self.site("site")
        #expect(await catalog.save(site))
        #expect(chmod(temporary.storeFolder.path, 0o500) == 0)
        #expect(await catalog.save(try Self.site("changed", id: site.id)) == false)
        #expect(catalog.sites.map(\.name) == ["changed"])
        #expect(await catalog.remove(site.id) == false)
        #expect(catalog.sites.isEmpty)

        #expect(await catalog.save(try Self.site("renamed", id: site.id)) == false)

        #expect(catalog.sites.map(\.name) == ["renamed"])
    }

    @Test("Notes a connection in memory when the recents cannot be written, in their order")
    func notesRecentsInMemory() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        for text in ["a", "b"] {
            await catalog.noteConnected(ServerEntry(typed: try TypedDestination(parsing: text), section: .typed), account: nil)
        }
        #expect(chmod(temporary.storeFolder.path, 0o500) == 0)

        await catalog.noteConnected(ServerEntry(typed: try TypedDestination(parsing: "c"), section: .typed), account: nil)
        #expect(catalog.recents.map(\.choice) == [.typed("c"), .typed("b"), .typed("a")])
        await catalog.removeRecent(.typed("b"))
        #expect(catalog.recents.map(\.choice) == [.typed("c"), .typed("a")])

        #expect(temporary.store.loadRecents().entries.map(\.choice) == [.typed("b"), .typed("a")])
    }

    @Test("Looks at the keychain for a connection noted only in memory, when the recents cannot be written")
    func looksAtPasswordOfRecentInMemory() async throws {
        let secrets = MemorySecretStore()
        let account = try Self.account("root@other:2222")
        try secrets.put("x", key: nil, for: .password(account))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        _ = try temporary.store.updateRecents { $0.removeAll() }
        let catalog = temporary.catalog
        await catalog.start()
        try #require(chmod(temporary.storeFolder.path, 0o500) == 0)

        await catalog.noteConnected(ServerEntry(typed: try TypedDestination(parsing: "root@other:2222"), section: .typed), account: account)

        #expect(catalog.notice == .cannotSaveRecents(.cannotWrite(errno: EACCES)))
        #expect(await Self.eventually { catalog.savedPasswords == [account] })
    }

    @Test("Forgets what it said of a file of sites once the file is fine again, but not where a file was set aside")
    func forgetsNoticeOfFileFixed() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        try temporary.writeSites("{")
        let catalog = temporary.catalog
        await catalog.start()
        #expect(catalog.notice == .unreadable)

        try temporary.writeSites(SiteFile.encode([try Self.site("fixed")]))

        #expect(await Self.eventually { catalog.sites.map(\.name) == ["fixed"] })
        #expect(catalog.notice == nil)

        try temporary.writeSites(#"{"version": 2, "sites": []}"#)
        #expect(await Self.eventually { catalog.notice == .newerVersion })
        try FileManager.default.removeItem(at: temporary.storeFolder.appendingPathComponent(SiteStore.sitesName))
        #expect(await Self.eventually { catalog.notice == nil })
        #expect(catalog.canAddSites)

        try temporary.writeSites("{")
        #expect(await Self.eventually { catalog.notice == .unreadable })
        #expect(await catalog.save(try Self.site("new")))
        guard case .setAside = catalog.notice else {
            Issue.record("The notice is \(String(describing: catalog.notice))")
            return
        }
        await catalog.reloadSites()
        guard case .setAside = catalog.notice else {
            Issue.record("The notice is \(String(describing: catalog.notice))")
            return
        }
    }

    @Test("Does not keep a site that does not fit in a full file, and says so")
    func refusesSiteWhenFull() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        try temporary.writeSites(SiteFile.encode(try (0..<SiteFile.maxSites).map { try Self.site("s\($0)") }))
        let catalog = temporary.catalog
        await catalog.start()
        #expect(catalog.sites.count == SiteFile.maxSites)

        #expect(await catalog.save(try Self.site("one more")) == false)

        #expect(catalog.notice == .cannotSave(.full))
        #expect(catalog.sites.count == SiteFile.maxSites)
        #expect(!catalog.sites.contains { $0.name == "one more" })
        await catalog.reloadSites()
        #expect(!catalog.sites.contains { $0.name == "one more" })
    }

    @Test("Notes a connection to a site first in the recents, and the account it resolved to in the site")
    func notesSiteConnection() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let site = try Self.site("web")
        #expect(await catalog.save(site))
        await catalog.noteConnected(ServerEntry(typed: try TypedDestination(parsing: "other"), section: .typed), account: nil)
        let account = try #require(ServerAccount(text: "eloy@host:22"))

        await catalog.noteConnected(ServerEntry(site: site, section: .saved), account: account)

        #expect(catalog.recents.map(\.choice) == [.site(site.id), .typed("other")])
        #expect(catalog.recents.first?.account == account)
        #expect(catalog.sites.first?.lastAccount == account)
        #expect(temporary.store.loadSites().sites.first?.lastAccount == account)
        #expect(temporary.store.loadRecents().entries.map(\.choice) == [.site(site.id), .typed("other")])
        let other = ServerCatalog(store: SiteStore(folder: temporary.storeFolder), sshFolder: temporary.sshFolder.path, home: temporary.folder.path)
        defer { other.stop() }
        await other.start()
        #expect(other.recents == catalog.recents)
    }

    @Test("Notes the account in the site as it is now, and not in a site that is gone")
    func notesAccountInSiteOfNow() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let site = try Self.site("old name")
        let gone = try Self.site("gone")
        #expect(await catalog.save(site))
        #expect(await catalog.save(gone))
        let entry = ServerEntry(site: site, section: .recents)
        #expect(await catalog.save(try Self.site("new name", id: site.id)))
        #expect(await catalog.remove(gone.id))
        let account = try #require(ServerAccount(text: "eloy@host:22"))

        await catalog.noteConnected(entry, account: account)
        await catalog.noteConnected(ServerEntry(site: gone, section: .saved), account: account)

        #expect(temporary.store.loadSites().sites.map(\.name) == ["new name"])
        #expect(temporary.store.loadSites().sites.first?.lastAccount == account)
        #expect(catalog.sites.map(\.name) == ["new name"])
        #expect(catalog.recents.map(\.choice) == [.site(gone.id), .site(site.id)])
    }

    @Test("Writes the file of sites again only when the account of a site changes, and never without an account")
    func writesSitesOnlyForNewAccount() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let site = try Self.site("web")
        #expect(await catalog.save(site))
        let file = temporary.storeFolder.appendingPathComponent(SiteStore.sitesName)
        let account = try #require(ServerAccount(text: "eloy@host:22"))
        await catalog.noteConnected(ServerEntry(site: site, section: .saved), account: account)
        let written = Self.inode(file)

        await catalog.noteConnected(ServerEntry(site: site, section: .saved), account: account)
        await catalog.noteConnected(ServerEntry(site: site, section: .saved), account: nil)

        #expect(Self.inode(file) == written)
        #expect(temporary.store.loadSites().sites.first?.lastAccount == account)
        #expect(catalog.recents.first?.account == nil)
    }

    @Test("Notes a connection to a place typed, with no account")
    func notesTypedConnection() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()

        await catalog.noteConnected(ServerEntry(typed: try TypedDestination(parsing: "sftp://eloy@host/srv"), section: .typed), account: nil)
        await catalog.noteConnected(try #require(ServerEntry(alias: "raspi", section: .config)), account: nil)

        #expect(catalog.recents.map(\.choice) == [.typed("raspi"), .typed("eloy@host")])
        #expect(catalog.recents.allSatisfy { $0.account == nil })
        #expect(temporary.store.loadRecents().entries.map(\.choice) == [.typed("raspi"), .typed("eloy@host")])
        #expect(catalog.sites.isEmpty)
        #expect(temporary.sitesBytes() == nil)
    }

    @Test("Takes recents away from the file, one or all")
    func removesRecents() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        for text in ["a", "b", "c"] {
            await catalog.noteConnected(ServerEntry(typed: try TypedDestination(parsing: text), section: .typed), account: nil)
        }

        await catalog.removeRecent(.typed("b"))
        #expect(catalog.recents.map(\.choice) == [.typed("c"), .typed("a")])
        #expect(temporary.store.loadRecents().entries.map(\.choice) == [.typed("c"), .typed("a")])

        await catalog.clearRecents()
        #expect(catalog.recents.isEmpty)
        #expect(temporary.store.loadRecents().entries.isEmpty)
    }

    @Test("Sees a file of sites that another program writes, without being asked")
    func watchesStore() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        try temporary.writeSites(SiteFile.encode([try Self.site("first")]))
        let catalog = temporary.catalog
        await catalog.start()
        #expect(catalog.sites.map(\.name) == ["first"])

        try temporary.writeSites(SiteFile.encode([try Self.site("second")]))
        #expect(await Self.eventually { catalog.sites.map(\.name) == ["second"] })

        try temporary.writeSites(SiteFile.encode([try Self.site("third")]))
        #expect(await Self.eventually { catalog.sites.map(\.name) == ["third"] })
    }

    @Test("Watches the folder of the store from the first time it makes it")
    func watchesStoreOnceMade() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        #expect(await catalog.save(try Self.site("mine")))

        try temporary.writeSites(SiteFile.encode([try Self.site("theirs")]))

        #expect(await Self.eventually { catalog.sites.map(\.name) == ["theirs"] })
    }

    @Test("Sees a configuration of ssh made later, and reads it at once when asked")
    func watchesConfig() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let config = temporary.sshFolder.appendingPathComponent("config")

        try Data("Host x\n".utf8).write(to: config, options: .atomic)
        #expect(await Self.eventually { catalog.aliases == ["x"] })
        try Data("Host w\n".utf8).write(to: config, options: .atomic)
        #expect(await Self.eventually { catalog.aliases == ["w"] })

        try Data("Include ~/more\nHost y\n".utf8).write(to: config)
        try Data("Host z\n".utf8).write(to: temporary.folder.appendingPathComponent("more"))
        await catalog.refreshAliases()
        #expect(catalog.aliases == ["z", "y"])
    }

    @Test("Has no names and fails nowhere when the folder of ssh is not there, and watches it once it is")
    func readsNoConfig() async throws {
        let temporary = try TemporaryCatalog(makingSSHFolder: false)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        #expect(catalog.aliases.isEmpty)
        #expect(catalog.notice == nil)

        try FileManager.default.createDirectory(at: temporary.sshFolder, withIntermediateDirectories: false)
        await catalog.refreshAliases()
        #expect(catalog.aliases.isEmpty)
        try Data("Host x\n".utf8).write(to: temporary.sshFolder.appendingPathComponent("config"), options: .atomic)

        #expect(await Self.eventually { catalog.aliases == ["x"] })
    }

    @Test("Stops watching and ends its four workers once stopped")
    func stops() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        try temporary.writeSites(SiteFile.encode([try Self.site("first")]))
        let catalog = temporary.catalog
        await catalog.start()
        #expect(Self.descriptors(at: temporary.storeFolder) == 1)
        #expect(Self.descriptors(at: temporary.sshFolder) == 1)

        catalog.stop()
        try temporary.writeSites(SiteFile.encode([try Self.site("second")]))
        try Data("Host x\n".utf8).write(to: temporary.sshFolder.appendingPathComponent("config"), options: .atomic)
        try? await Task.sleep(for: .seconds(1))

        #expect(catalog.sites.map(\.name) == ["first"])
        #expect(catalog.aliases.isEmpty)
        #expect(await Self.eventually {
            catalog.storeWorker.thread.isFinished && catalog.configWorker.thread.isFinished && catalog.keychainWorker.thread.isFinished
                && catalog.editsWorker.thread.isFinished
        })
        #expect(await Self.eventually { Self.descriptors(at: temporary.storeFolder) == 0 && Self.descriptors(at: temporary.sshFolder) == 0 })
        #expect(await catalog.save(try Self.site("after")) == false)
    }

    @Test("Forgets a notice once it is dismissed")
    func dismissesNotice() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        try temporary.writeSites("{")
        let catalog = temporary.catalog
        await catalog.start()
        #expect(catalog.notice == .unreadable)

        catalog.dismissNotice()

        #expect(catalog.notice == nil)
        await catalog.reloadSites()
        #expect(catalog.notice == nil)
    }

    // MARK: - Saved passwords

    private static func account(_ text: String) throws -> ServerAccount {
        try #require(ServerAccount(text: text))
    }

    private static func site(_ name: String, account text: String?, id: UUID = UUID()) throws -> SavedSite {
        let site = try Self.site(name, id: id)
        return site.with(lastAccount: try text.map { try Self.account($0) })
    }

    @Test("Tells which rows went last to an account with a password saved: the last one of a site, or that of a recent")
    func tellsSavedPasswords() async throws {
        let secrets = MemorySecretStore()
        try secrets.put("x", key: nil, for: .password(try Self.account("eloy@host:22")))
        try secrets.put("x", key: nil, for: .password(try Self.account("root@other:2222")))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let saved = try Self.site("saved", account: "eloy@host:22")
        let unsaved = try Self.site("unsaved", account: "eloy@host:2200")
        let unknown = try Self.site("unknown", account: nil)
        for site in [saved, unsaved, unknown] {
            #expect(await catalog.save(site))
        }
        await catalog.noteConnected(ServerEntry(typed: try TypedDestination(parsing: "root@other:2222"), section: .typed), account: try Self.account("root@other:2222"))
        let accounts: Set = [try Self.account("eloy@host:22"), try Self.account("root@other:2222")]
        #expect(await Self.eventually { catalog.savedPasswords == accounts })

        let rows = ServerPicker.rows(query: "", sites: catalog.sites, recents: catalog.recents, aliases: [])
        let shown = rows.sections.flatMap(\.entries).map { ($0.title, catalog.hasSavedPassword($0)) }

        #expect(shown.map(\.0) == ["root@other:2222", "saved", "unknown", "unsaved"])
        #expect(shown.map(\.1) == [true, true, false, false])
        #expect(!secrets.touchedOnMainThread)
    }

    @Test("Looks at the keychain when it starts, for the sites the file already has")
    func looksWhenStarting() async throws {
        let secrets = MemorySecretStore()
        let account = try Self.account("eloy@host:22")
        try secrets.put("x", key: nil, for: .password(account))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        try temporary.writeSites(SiteFile.encode([try Self.site("web", account: "eloy@host:22")]))

        await temporary.catalog.start()

        #expect(await Self.eventually { temporary.catalog.savedPasswords == [account] })
    }

    @Test("Looks again at the keychain when a connection is noted, and when the sites change")
    func looksAgainOnChanges() async throws {
        let secrets = MemorySecretStore()
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let account = try Self.account("eloy@host:22")
        let site = try Self.site("web")
        #expect(await catalog.save(site))
        try secrets.put("x", key: nil, for: .password(account))

        await catalog.noteConnected(ServerEntry(site: site, section: .saved), account: account)
        #expect(await Self.eventually { catalog.savedPasswords == [account] })
        try secrets.remove(.password(account))
        #expect(await catalog.save(try Self.site("other")))

        #expect(await Self.eventually { catalog.savedPasswords.isEmpty })
    }

    @Test("Forgets the password of a row on the worker of the keychain, and looks again")
    func forgetsPasswordOfRow() async throws {
        let secrets = MemorySecretStore()
        let account = try Self.account("eloy@host:22")
        try secrets.put("x", key: nil, for: .password(account))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let site = try Self.site("web", account: "eloy@host:22")
        #expect(await catalog.save(site))
        let entry = ServerEntry(site: site, section: .saved)
        #expect(await Self.eventually { catalog.savedPasswords == [account] })

        let request = try #require(catalog.forgetRequest(for: entry))
        let forgotten = await catalog.forget(request)

        #expect(request.passwords == ["eloy@host:22"])
        #expect(request.passphrases.isEmpty)
        #expect(forgotten)
        #expect(secrets.bytes(.password(account)) == nil)
        #expect(!catalog.hasSavedPassword(entry))
        #expect(catalog.forgetRequest(for: entry) == nil)
        #expect(!secrets.touchedOnMainThread)
    }

    @Test("Forgets under the lock the connections write with: a password a connection is writing back when it is forgotten does not come back")
    func forgetsUnderLockOfConnections() async throws {
        let entered = Latch<Bool>()
        let release = Latch<Bool>()
        let saves = OSAllocatedUnfairLock(initialState: 0)
        let secrets = MemorySecretStore(onSave: { _ in
            if saves.withLock({ $0 += 1; return $0 }) == 2 {
                entered.set(true)
                _ = release.wait(until: Date().addingTimeInterval(30))
            }
        })
        let account = try Self.account("eloy@host:22")
        let key = try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array("SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc".utf8))
        try secrets.put("x", key: key, for: .password(account))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let site = try Self.site("web", account: "eloy@host:22")
        #expect(await catalog.save(site))
        #expect(await Self.eventually { catalog.savedPasswords == [account] })
        let request = try #require(catalog.forgetRequest(for: ServerEntry(site: site, section: .saved)))
        let connection = ConnectionSecrets(
            store: secrets, accounts: [.destination: account], canSendUnasked: true, asksPasswordAgain: [.destination], onNote: { _ in }
        )
        _ = connection.decide(.password(account: Array("eloy@host".utf8)), from: .destination, presented: key)

        Thread.detachNewThread {
            connection.connectionEstablished()
        }
        #expect(await Self.eventually { entered.wait(until: Date()) == true })
        let forgetting = Task { await catalog.forget(request) }
        try await Task.sleep(for: .seconds(1))
        release.set(true)

        #expect(await forgetting.value)
        #expect(secrets.bytes(.password(account)) == nil)
    }

    @Test("Says it could not forget a password the keychain kept")
    func tellsForgetFailure() async throws {
        let secrets = MemorySecretStore()
        let account = try Self.account("eloy@host:22")
        try secrets.put("x", key: nil, for: .password(account))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let site = try Self.site("web", account: "eloy@host:22")
        #expect(await catalog.save(site))
        #expect(await Self.eventually { catalog.savedPasswords == [account] })
        let request = try #require(catalog.forgetRequest(for: ServerEntry(site: site, section: .saved)))
        secrets.failsRemoving = true

        #expect(await catalog.forget(request) == false)
        #expect(catalog.savedPasswords == [account])
    }

    @Test("Says which password deleting a site leaves behind: only one saved that no other site nor a recent of something else went to")
    func tellsOrphanedPassword() async throws {
        let secrets = MemorySecretStore()
        try secrets.put("x", key: nil, for: .password(try Self.account("eloy@host:22")))
        try secrets.put("x", key: nil, for: .password(try Self.account("eloy@shared:22")))
        try secrets.put("x", key: nil, for: .password(try Self.account("eloy@recent:22")))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let alone = try Self.site("alone", account: "eloy@host:22")
        let shared = try Self.site("shared", account: "eloy@shared:22")
        let sharer = try Self.site("sharer", account: "eloy@shared:22")
        let recent = try Self.site("recent", account: "eloy@recent:22")
        let unsaved = try Self.site("unsaved", account: "eloy@nothing:22")
        for site in [alone, shared, sharer, recent, unsaved] {
            #expect(await catalog.save(site))
        }
        await catalog.noteConnected(ServerEntry(site: alone, section: .saved), account: try Self.account("eloy@host:22"))
        await catalog.noteConnected(ServerEntry(typed: try TypedDestination(parsing: "eloy@recent"), section: .typed), account: try Self.account("eloy@recent:22"))
        #expect(await Self.eventually { catalog.savedPasswords.count == 3 })

        #expect(catalog.orphanedPassword(removing: ServerEntry(site: alone, section: .saved))?.passwords == ["eloy@host:22"])
        #expect(catalog.orphanedPassword(removing: ServerEntry(site: alone, section: .recents))?.passwords == ["eloy@host:22"])
        #expect(catalog.orphanedPassword(removing: ServerEntry(site: shared, section: .saved)) == nil)
        #expect(catalog.orphanedPassword(removing: ServerEntry(site: recent, section: .saved)) == nil)
        #expect(catalog.orphanedPassword(removing: ServerEntry(site: unsaved, section: .saved)) == nil)
        #expect(catalog.orphanedPassword(removing: ServerEntry(typed: try TypedDestination(parsing: "eloy@host:22"), section: .typed)) == nil)
    }

    @Test("Takes the account of a site as it is now when it says what deleting the site leaves behind")
    func tellsOrphanedPasswordOfSiteNow() async throws {
        let secrets = MemorySecretStore()
        try secrets.put("x", key: nil, for: .password(try Self.account("eloy@host:22")))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let old = try Self.site("web", account: nil)
        #expect(await catalog.save(old))
        let row = ServerEntry(site: old, section: .saved)
        #expect(await catalog.save(old.with(lastAccount: try Self.account("eloy@host:22"))))
        #expect(await Self.eventually { catalog.savedPasswords == [try! Self.account("eloy@host:22")] })

        #expect(catalog.orphanedPassword(removing: row)?.passwords == ["eloy@host:22"])
    }

    @Test("Says no row has a password, and forgets nothing, without a store of secrets")
    func hasNoPasswordsWithoutStore() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        let site = try Self.site("web", account: "eloy@host:22")
        #expect(await catalog.save(site))
        let entry = ServerEntry(site: site, section: .saved)

        #expect(catalog.savedPasswords.isEmpty)
        #expect(!catalog.hasSavedPassword(entry))
        #expect(catalog.forgetRequest(for: entry) == nil)
        #expect(catalog.orphanedPassword(removing: entry) == nil)
    }

    @Test("Shows the sites and the names, and saves a site, while the keychain does not answer, and tells which have a password once it does")
    func doesNotWaitForTheKeychain() async throws {
        let release = Latch<Bool>()
        let gaveUp = Latch<Bool>()
        let secrets = MemorySecretStore(onExists: { _ in
            if release.wait(until: Date().addingTimeInterval(60)) == nil {
                gaveUp.set(true)
            }
        })
        let account = try Self.account("eloy@host:22")
        try secrets.put("x", key: nil, for: .password(account))
        let temporary = try TemporaryCatalog(secrets: secrets)
        defer { temporary.remove() }
        try temporary.writeSites(SiteFile.encode([try Self.site("web", account: "eloy@host:22")]))
        try Data("Host prod\n".utf8).write(to: temporary.sshFolder.appendingPathComponent("config"))
        let catalog = temporary.catalog

        // Whatever waited for the keychain would come back only once the keychain gave up waiting to be let go.
        await catalog.start()
        #expect(catalog.sites.map(\.name) == ["web"])
        #expect(catalog.aliases == ["prod"])
        #expect(await catalog.save(try Self.site("other")))
        #expect(catalog.sites.map(\.name) == ["other", "web"])
        let typed = ServerEntry(typed: try TypedDestination(parsing: "eloy@host:22"), section: .typed)
        await catalog.noteConnected(typed, account: account)
        #expect(catalog.recents.map(\.choice) == [typed.choice])
        #expect(catalog.savedPasswords.isEmpty)
        #expect(gaveUp.wait(until: .distantPast) == nil)

        release.set(true)

        #expect(await Self.eventually { catalog.savedPasswords == [account] })
        catalog.stop()
        #expect(await Self.eventually { catalog.keychainWorker.thread.isFinished })
    }

    @Test("Waits for the lock of the folder off the main thread, and says the site was not saved while another copy of the app holds it")
    func tellsHeldLock() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        try FileManager.default.createDirectory(at: temporary.storeFolder, withIntermediateDirectories: true)
        let held = open(temporary.storeFolder.appendingPathComponent(SiteStore.lockName).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(held >= 0)
        defer { close(held) }
        try #require(SiteStoreTests.takesLock(held))
        let site = try Self.site("web")

        let saved = Latch<Bool>()
        Task {
            saved.set(await catalog.save(site))
        }
        var turns = 0
        #expect(await Self.eventually {
            turns += 1
            return saved.wait(until: .distantPast) != nil
        })

        // On the main thread it would take two: one before the wait and one after. A loaded Mac makes each turn long.
        #expect(turns > 2)
        #expect(saved.wait(until: .distantPast) == false)
        #expect(catalog.notice == .cannotSave(.busy))
        #expect(catalog.sites.map(\.name) == ["web"])
    }

    @Test("Says a site was not saved, and does not keep it, when the file with it would be larger than it reads")
    func refusesSiteTooLarge() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let (sites, extra) = try SiteStoreTests.filling()
        try temporary.writeSites(SiteFile.encode(sites))
        let catalog = temporary.catalog
        await catalog.start()

        #expect(await catalog.save(extra) == false)

        #expect(catalog.notice == .cannotSave(.tooLarge))
        #expect(catalog.sites.count == sites.count)
        #expect(!catalog.sites.contains { $0.id == extra.id })
    }

    @Test("Says the recents were not saved when their file cannot be written: noting one, taking one away or taking all")
    func tellsRecentsNotSaved() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let first = ServerEntry(typed: try TypedDestination(parsing: "eloy@host:22"), section: .typed)
        let second = ServerEntry(typed: try TypedDestination(parsing: "eloy@other:22"), section: .typed)
        _ = try temporary.store.updateRecents { $0.note(RecentEntry(choice: first.choice, account: nil, seconds: 1)) }
        let catalog = temporary.catalog
        await catalog.start()
        #expect(catalog.recents.map(\.choice) == [first.choice])
        try #require(chmod(temporary.storeFolder.path, 0o500) == 0)
        let refused = ServerCatalog.Notice.cannotSaveRecents(.cannotWrite(errno: EACCES))

        await catalog.noteConnected(second, account: nil)
        #expect(catalog.notice == refused)
        #expect(catalog.recents.map(\.choice) == [second.choice, first.choice])
        catalog.dismissNotice()
        await catalog.removeRecent(second.choice)
        #expect(catalog.notice == refused)
        #expect(catalog.recents.map(\.choice) == [first.choice])
        catalog.dismissNotice()
        await catalog.clearRecents()
        #expect(catalog.notice == refused)
        #expect(catalog.recents.isEmpty)
    }

    // MARK: - Copies of files being edited

    private static func web() throws -> ServerAccount {
        try #require(ServerAccount(text: "web@intranet:22"))
    }

    @Test("Tells how many copies of files being edited differ from their base, by account, and how many cannot be read; again once a window says one changed")
    func tellsUnsentEdits() async throws {
        let parent = try EditFixtures.parent("catalog-edits")
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let first = try EditFixtures.copy(in: store, "a.conf")
        let second = try EditFixtures.copy(in: store, "b.conf")
        let same = try EditFixtures.copy(in: store, "c.conf")
        let other = try EditFixtures.copy(in: store, "d.conf", server: try EditFixtures.identity("root@db:22"))
        let broken = try EditFixtures.copy(in: store, "e.conf")
        defer { [first, second, same, other, broken].forEach { $0.release() } }
        for copy in [first, second, other] {
            try Data("changed".utf8).write(to: EditFixtures.file(of: copy))
        }
        try Data("{".utf8).write(to: EditFixtures.folder(of: broken).appendingPathComponent("record.json"))
        let temporary = try TemporaryCatalog(editing: store)
        defer { temporary.remove() }
        let catalog = temporary.catalog

        await catalog.start()

        let db = try #require(ServerAccount(text: "root@db:22"))
        #expect(catalog.unsentEdits == Summary(unsent: [Summary.Server(account: try Self.web()): 2, Summary.Server(account: db): 1], unreadable: 1))
        try Data("hola".utf8).write(to: EditFixtures.file(of: first))
        catalog.editsChanged()
        #expect(await Self.eventually { catalog.unsentEdits == Summary(unsent: [Summary.Server(account: try! Self.web()): 1, Summary.Server(account: db): 1], unreadable: 1) })
    }

    @Test("Reads the copies of files being edited again by itself when one is made or removed in their folder")
    func readsEditsAgainWhenTheFolderChanges() async throws {
        let parent = try EditFixtures.parent("catalog-edits")
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let temporary = try TemporaryCatalog(editing: store)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        #expect(catalog.unsentEdits == Summary())

        let copy = try EditFixtures.copy(in: store)
        defer { copy.release() }
        try Data("changed".utf8).write(to: EditFixtures.file(of: copy))

        #expect(await Self.eventually { catalog.unsentEdits == Summary(unsent: [Summary.Server(account: try! Self.web()): 1]) })
        try copy.remove()
        #expect(await Self.eventually { catalog.unsentEdits == Summary() })
    }

    // Waits until nothing holds the lock of a copy, as a process another test forks may for a moment.
    private static func waitUntilLoose(_ copy: URL) -> Bool {
        EditFixtures.eventually {
            let lock = open(copy.appendingPathComponent("lock").path, O_RDWR | O_CLOEXEC)
            guard lock >= 0 else {
                return false
            }
            defer { close(lock) }
            return flock(lock, LOCK_EX | LOCK_NB) == 0
        }
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    @Test("Discards on the worker of the copies those of an account nobody holds, whatever their state, and reads the copies again")
    func discardsUnsentEdits() async throws {
        let parent = try EditFixtures.parent("catalog-edits")
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let holder = try EditFixtures.store(parent)
        let db = try #require(ServerAccount(text: "root@db:22"))
        let changed = try EditFixtures.copy(in: store, "a.conf")
        let uploading = try EditFixtures.copy(
            in: store, "b.conf", state: .uploading(before: FileAttributes(size: 4), after: FileAttributes(size: 5))
        )
        let other = try EditFixtures.copy(in: store, "c.conf", server: try EditFixtures.identity("root@db:22"))
        let held = try EditFixtures.copy(in: holder, "d.conf")
        defer { held.release() }
        for copy in [changed, other, held] {
            try Data("changed".utf8).write(to: EditFixtures.file(of: copy))
        }
        let loose = [changed, uploading, other].map(EditFixtures.folder(of:))
        [changed, uploading, other].forEach { $0.release() }
        #expect(loose.allSatisfy(Self.waitUntilLoose))
        let temporary = try TemporaryCatalog(editing: store)
        defer { temporary.remove() }
        let catalog = temporary.catalog
        await catalog.start()
        #expect(catalog.unsentEdits == Summary(unsent: [Summary.Server(account: try Self.web()): 3, Summary.Server(account: db): 1]))
        let started = Latch<Bool>()
        let gate = Latch<Bool>()
        let busy = Task {
            try? await catalog.editsWorker.run {
                started.set(true)
                _ = gate.wait(until: Date().addingTimeInterval(30))
            }
        }
        #expect(await Self.eventually { started.wait(until: Date()) == true })

        let web = try Self.web()
        let discarding = Task { await catalog.discardUnsentEdits(of: Summary.Server(account: web)) }
        try? await Task.sleep(for: .milliseconds(300))
        let whileBusy = loose.map(Self.exists)
        gate.set(true)
        let report = await discarding.value
        await busy.value

        #expect(whileBusy == [true, true, true])
        #expect(report == DiscardReport(removed: 2, held: 1, failed: 0, overLimit: false, uploading: 1))
        #expect(loose.map(Self.exists) == [false, false, true])
        #expect(Self.exists(EditFixtures.folder(of: held)))
        #expect(catalog.unsentEdits == Summary(unsent: [Summary.Server(account: try Self.web()): 1, Summary.Server(account: db): 1]))
    }

    @Test("Discards nothing, and tells nothing, without a folder of copies or once stopped")
    func discardsNothingWithoutStore() async throws {
        let without = try TemporaryCatalog()
        defer { without.remove() }
        await without.catalog.start()
        #expect(await without.catalog.discardUnsentEdits(of: Summary.Server(account: try Self.web())) == nil)

        let parent = try EditFixtures.parent("catalog-edits")
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let folder = EditFixtures.folder(of: copy)
        copy.release()
        let stopped = try TemporaryCatalog(editing: store)
        defer { stopped.remove() }
        await stopped.catalog.start()
        stopped.catalog.stop()

        #expect(await stopped.catalog.discardUnsentEdits(of: Summary.Server(account: try Self.web())) == nil)
        #expect(Self.exists(folder))
    }

    @Test("Reads no copies, and has nothing to tell, without a folder of copies")
    func tellsNoEditsWithoutStore() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let catalog = temporary.catalog

        await catalog.start()
        catalog.editsChanged()
        try? await Task.sleep(for: .milliseconds(500))

        #expect(catalog.unsentEdits == Summary())
    }
}
