// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import Observation
import os
import Security
import Testing
@testable import Browser
@testable import Core

@Suite(
    "Measures of choosing and resolving a server",
    .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil),
    .serialized,
    .onOwnThreads,
    .timeLimit(.minutes(5))
)
struct ConnectionMeasureTests {
    private static let runs = 11
    private static let environment = SSHEnvironment.base(agentSocket: nil)
    private static let notInConfiguration = "root@127.0.0.1:1"
    private static let absentKnownName = "[absent.example.org]:2222"

    // The times of the runs of one measure.
    private struct Times {
        let first: Double
        let sorted: [Double]

        init(_ seconds: [Double]) {
            first = seconds[0]
            sorted = seconds.sorted()
        }

        var median: Double {
            sorted[sorted.count / 2]
        }

        var max: Double {
            sorted[sorted.count - 1]
        }

        var text: String {
            String(format: "median %.2f ms, max %.2f ms, first %.2f ms (%d runs)", median * 1000, max * 1000, first * 1000, sorted.count)
        }

        // The median and the maximum shared among the items of one run, in milliseconds.
        func each(of items: Int) -> String {
            String(format: "median %.3f ms, max %.3f ms each", median * 1000 / Double(items), max * 1000 / Double(items))
        }
    }

    // The calls that make, delete and list keychain files are deprecated: called through a protocol, they warn nothing.
    private protocol KeychainFiles: Sendable {
        func create(at path: String, password: String) -> (status: OSStatus, keychain: SecKeychain?)
        func delete(_ keychain: SecKeychain) -> OSStatus
        func searchList() -> [String]
    }

    private struct LegacyKeychainFiles: KeychainFiles {
        @available(macOS, deprecated: 10.10)
        func create(at path: String, password: String) -> (status: OSStatus, keychain: SecKeychain?) {
            var keychain: SecKeychain?
            let status = SecKeychainCreate(path, UInt32(password.utf8.count), password, false, nil, &keychain)
            return (status, keychain)
        }

        @available(macOS, deprecated: 10.10)
        func delete(_ keychain: SecKeychain) -> OSStatus {
            SecKeychainDelete(keychain)
        }

        @available(macOS, deprecated: 10.10)
        func searchList() -> [String] {
            var list: CFArray?
            guard SecKeychainCopySearchList(&list) == errSecSuccess else {
                return ["the search list could not be read"]
            }
            return ((list as NSArray?) as? [SecKeychain] ?? []).map { keychain in
                var length = UInt32(PATH_MAX)
                var path = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                return SecKeychainGetPath(keychain, &length, &path) == errSecSuccess ? String(cString: path) : "?"
            }
        }
    }

    private static let keychainFiles: any KeychainFiles = LegacyKeychainFiles()

    // A keychain in a folder of the measure, outside the list of keychains of the person, with a service nobody else uses.
    private struct TemporaryKeychain {
        let folder: URL
        let path: String
        let keychain: SecKeychain
        let service: String
        let searchListBefore: [String]

        init() throws {
            searchListBefore = ConnectionMeasureTests.keychainFiles.searchList()
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("keychain-measure-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            path = folder.appendingPathComponent("measure.keychain").path
            service = "SFTPClient-measure-\(UUID().uuidString)"
            let created = ConnectionMeasureTests.keychainFiles.create(at: path, password: UUID().uuidString)
            guard created.status == errSecSuccess, let keychain = created.keychain else {
                try? FileManager.default.removeItem(at: folder)
                throw KeychainError.notCreated(created.status)
            }
            self.keychain = keychain
        }

        var store: KeychainStore {
            KeychainStore(keychain: keychain, service: service)
        }

        // Deletes the keychain and its folder, and records an issue if anything of the service reached the
        // keychains of the person, or their list changed.
        func remove() {
            let deleted = ConnectionMeasureTests.keychainFiles.delete(keychain)
            try? FileManager.default.removeItem(at: folder)
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecReturnAttributes: true,
                kSecMatchLimit: kSecMatchLimitAll,
            ]
            var result: CFTypeRef?
            let inPersonsKeychains = SecItemCopyMatching(query as CFDictionary, &result)
            #expect(deleted == errSecSuccess)
            #expect(inPersonsKeychains == errSecItemNotFound, "an item of the measure is in the keychains of the person")
            #expect(ConnectionMeasureTests.keychainFiles.searchList() == searchListBefore)
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    private enum KeychainError: Error {
        case notCreated(OSStatus)
    }

    // When each of the properties a catalog was watched for first changed, in seconds since it was made.
    private final class Changes: Sendable {
        private let start: UInt64
        private let seen = OSAllocatedUnfairLock(initialState: [String: Double]())

        init(since start: UInt64) {
            self.start = start
        }

        func note(_ name: String) {
            let seconds = ConnectionMeasureTests.seconds(since: start)
            seen.withLock { $0[name] = $0[name] ?? seconds }
        }

        subscript(name: String) -> Double? {
            seen.withLock { $0[name] }
        }
    }

    // A folder of the measures, by its real path: a store of a thousand sites and a hundred recents, a folder of ssh whose
    // configuration names a thousand hosts over eleven files, and another whose configuration is empty.
    private final class Fixture {
        static let siteNames = ["Web", "Database", "Mail", "Backup", "Intranet", "Staging", "Raspberry", "Router", "Files", "Cámara"]

        let folder: URL
        let sites: [SavedSite]
        private(set) var sitesBytes = 0
        private(set) var recentsBytes = 0
        private(set) var configurationBytes = 0

        init() throws {
            let made = FileManager.default.temporaryDirectory.appendingPathComponent("connection-measure-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
            guard let real = realpath(made.path, nil) else {
                throw POSIXError(.ENOENT)
            }
            defer { free(real) }
            folder = URL(fileURLWithPath: String(cString: real))
            sites = try Self.sites(in: folder.path)

            let sitesFile = SiteFile.encode(sites)
            sitesBytes = sitesFile.count
            try write("store/\(SiteStore.sitesName)", sitesFile)
            let recentsFile = Self.recents(of: sites)
            recentsBytes = recentsFile.count
            try write("store/\(SiteStore.recentsName)", recentsFile)

            var main = "Include \(path("ssh/conf.d"))/*\n\n"
            for file in 0..<10 {
                let text = (file * 90..<(file + 1) * 90).map(Self.block).joined()
                try write("ssh/conf.d/hosts-\(file)", Array(text.utf8))
                configurationBytes += text.utf8.count
            }
            main += (900..<1_000).map(Self.block).joined()
            try write("ssh/config", Array(main.utf8))
            configurationBytes += main.utf8.count
            try write("bare-ssh/config", [])
        }

        var storeFolder: URL {
            folder.appendingPathComponent("store")
        }

        var home: String {
            folder.path
        }

        var sshFolder: String {
            path("ssh")
        }

        var configuration: String {
            path("ssh/config")
        }

        var bareSSHFolder: String {
            path("bare-ssh")
        }

        var emptyConfiguration: String {
            path("bare-ssh/config")
        }

        static func alias(_ index: Int) -> String {
            String(format: "alias-%04ld", index)
        }

        func path(_ name: String) -> String {
            folder.appendingPathComponent(name).path
        }

        @discardableResult
        func write(_ name: String, _ bytes: [UInt8]) throws -> String {
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(bytes).write(to: url)
            return url.path
        }

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }

        // A thousand sites with every field, a quarter with a key and a tenth through a jump, each with the account it last went to.
        private static func sites(in folder: String) throws -> [SavedSite] {
            try (0..<1_000).map { index in
                let user = "user\(index % 7)"
                let host = index.isMultiple(of: 3) ? "10.\(index / 250).\(index % 250).1" : "host-\(index).example.org"
                let port = UInt16(22 + index % 50)
                return try SavedSite(
                    name: "\(siteNames[index % siteNames.count]) \(index)",
                    target: try ConnectionTarget(user: user, host: host, port: port),
                    identityFile: index.isMultiple(of: 4) ? "\(folder)/keys/id_ed25519_\(index)" : nil,
                    jump: index.isMultiple(of: 10) ? try ConnectionTarget(user: "admin", host: "bastion-\(index % 3).example.org", port: 22) : nil,
                    remoteFolder: "/srv/www/site-\(index)",
                    localFolder: "\(folder)/local/site-\(index)",
                    color: SiteColor.allCases[index % SiteColor.allCases.count],
                    lastAccount: try ServerAccount(user: user, host: host, port: port)
                )
            }
        }

        // A hundred recents, one in five typed and the rest of distinct sites, the newest first.
        private static func recents(of sites: [SavedSite]) -> [UInt8] {
            let entries: [[String: Any]] = (0..<100).map { index in
                var fields: [String: Any] = ["seconds": NSNumber(value: 1_765_000_000 - index * 60)]
                if index.isMultiple(of: 5) {
                    fields["typed"] = "deploy@192.168.\(index).10:22"
                    fields["account"] = "deploy@192.168.\(index).10:22"
                } else {
                    let site = sites[index * 7 % sites.count]
                    fields["site"] = site.id.uuidString
                    fields["account"] = site.lastAccount?.text
                }
                return fields
            }
            return SiteFile.written(["version": SiteFile.version, "recents": entries])
        }

        private static func block(_ index: Int) -> String {
            """
            Host \(alias(index))
                HostName 127.0.0.1
                User user-\(index)
                Port 1


            """
        }
    }

    private static func seconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    }

    private static func times(runs count: Int = ConnectionMeasureTests.runs, _ body: () throws -> Void) rethrows -> Times {
        var seconds: [Double] = []
        for _ in 0..<count {
            let start = DispatchTime.now().uptimeNanoseconds
            try body()
            seconds.append(Self.seconds(since: start))
        }
        return Times(seconds)
    }

    // Waits, 30 seconds at most, for the catalog to know this many passwords.
    @MainActor
    private static func passwords(of catalog: ServerCatalog, count: Int) async {
        let deadline = Date().addingTimeInterval(30)
        while catalog.savedPasswords.count != count, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    // Stops a catalog and waits, 10 seconds at most, for its workers to end.
    @MainActor
    private static func stop(_ catalog: ServerCatalog) {
        catalog.stop()
        let deadline = Date().addingTimeInterval(10)
        let workers = [catalog.storeWorker, catalog.configWorker, catalog.keychainWorker]
        while !workers.allSatisfy(\.thread.isFinished), Date() < deadline {
            usleep(1_000)
        }
    }

    // Resolves as the connector does: what was asked, and then the server to go through, if there is one.
    private static func resolve(_ request: ConnectionRequest, with resolver: SSHResolver) throws -> [ResolvedHost] {
        let cancellation = ConnectionCancellation()
        let resolved = try resolver.resolve(request, cancellation: cancellation)
        guard let jump = resolved.jump else {
            return [resolved]
        }
        return [resolved, try resolver.resolve(ConnectionRequest(target: jump), cancellation: cancellation)]
    }

    // Makes catalogs of the sites and names of the fixture with these secrets, one after another, and notes when each first
    // showed its sites, knew which have a password saved, showed its names, and was started.
    @MainActor
    private static func catalogChanges(
        storeFolder: URL,
        sshFolder: String,
        home: String,
        secrets: any SecretStore,
        runs: Int
    ) async -> (sites: Times, passwords: Times, names: Times, started: Times) {
        var sites: [Double] = []
        var passwords: [Double] = []
        var names: [Double] = []
        var started: [Double] = []
        for _ in 0..<runs {
            let start = DispatchTime.now().uptimeNanoseconds
            let changes = Changes(since: start)
            let catalog = ServerCatalog(storeFolder: storeFolder, sshFolder: sshFolder, home: home, secrets: secrets)
            withObservationTracking { _ = catalog.sites } onChange: { changes.note("sites") }
            withObservationTracking { _ = catalog.savedPasswords } onChange: { changes.note("passwords") }
            withObservationTracking { _ = catalog.aliases } onChange: { changes.note("names") }
            await catalog.start()
            started.append(seconds(since: start))
            // Starting does not wait for the keychain: its answer comes when it comes.
            await Self.passwords(of: catalog, count: 1_000)

            #expect(catalog.sites.count == 1_000)
            #expect(catalog.savedPasswords.count == 1_000)
            #expect(catalog.aliases.count == 1_000)
            #expect(changes["sites"] != nil && changes["passwords"] != nil && changes["names"] != nil)
            sites.append(changes["sites"] ?? .infinity)
            passwords.append(changes["passwords"] ?? .infinity)
            names.append(changes["names"] ?? .infinity)
            stop(catalog)
        }
        return (Times(sites), Times(passwords), Times(names), Times(started))
    }

    private static func knownName(_ index: Int) -> String {
        "[host-\(index).example.org]:2222"
    }

    @Test("Measures reading a thousand sites and a hundred recents from disk")
    func measuresReadingTheStore() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = SiteStore(folder: fixture.storeFolder)
        var loaded: (sites: [SavedSite], state: SiteStore.SitesState) = ([], .missing)
        var recents = RecentList()

        let sites = Self.times { loaded = store.loadSites() }
        let recentTimes = Self.times { recents = store.loadRecents() }

        print("MEASURE reading 1,000 sites (\(fixture.sitesBytes) bytes) with SiteStore: \(sites.text)")
        print("MEASURE reading 100 recents (\(fixture.recentsBytes) bytes, \(RecentList.limit) kept) with SiteStore: \(recentTimes.text)")
        #expect(loaded.sites == fixture.sites)
        #expect(loaded.state == .read(skipped: 0))
        #expect(recents.entries.count == RecentList.limit)
    }

    @Test("Measures a catalog of a thousand sites from its creation to its rows")
    @MainActor
    func measuresStartingTheCatalog() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let secrets = MemorySecretStore()
        for site in fixture.sites {
            try secrets.put("not a password", key: nil, for: .password(try #require(site.lastAccount)))
        }
        let cases: [(title: String, sshFolder: String, secrets: MemorySecretStore?, names: Int)] = [
            ("without a store of secrets", fixture.bareSSHFolder, nil, 0),
            ("with 1,000 passwords saved", fixture.bareSSHFolder, secrets, 0),
            ("with 1,000 passwords saved and 1,000 names", fixture.sshFolder, secrets, 1_000),
        ]

        for (title, sshFolder, store, names) in cases {
            var seconds: [Double] = []
            for _ in 0..<Self.runs {
                let start = DispatchTime.now().uptimeNanoseconds
                let catalog = ServerCatalog(storeFolder: fixture.storeFolder, sshFolder: sshFolder, home: fixture.home, secrets: store)
                await catalog.start()
                let picker = ServerPicker(catalog: catalog)
                seconds.append(Self.seconds(since: start))

                await Self.passwords(of: catalog, count: store == nil ? 0 : 1_000)
                #expect(catalog.sites.count == 1_000)
                #expect(catalog.recents.count == RecentList.limit)
                #expect(catalog.aliases.count == names)
                #expect(catalog.savedPasswords.count == (store == nil ? 0 : 1_000))
                #expect(picker.rows.sections.map(\.entries.count).reduce(0, +) == ServerPicker.recentsShown + 1_000 + names)
                Self.stop(catalog)
            }
            print("MEASURE starting a catalog of 1,000 sites and 100 recents \(title), to its rows: \(Times(seconds).text)")
        }
    }

    @Test("Measures reading the names of a configuration of a thousand hosts over eleven files")
    func measuresReadingTheNames() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var names: [String] = []

        let times = Self.times {
            names = SSHConfigHosts.load(config: fixture.configuration, sshFolder: fixture.sshFolder, home: fixture.home)
        }

        print("MEASURE reading 1,000 names from a configuration and 10 included files (\(fixture.configurationBytes) bytes) with SSHConfigHosts: \(times.text)")
        #expect(names == (0..<1_000).map(Fixture.alias))
    }

    @Test("Measures the rows for what is typed, with a thousand sites, a hundred recents and a thousand names")
    @MainActor
    func measuresTyping() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let catalog = ServerCatalog(storeFolder: fixture.storeFolder, sshFolder: fixture.sshFolder, home: fixture.home)
        await catalog.start()
        defer { Self.stop(catalog) }
        let picker = ServerPicker(catalog: catalog)
        let queries = [
            (title: "one letter", text: "a"),
            (title: "three letters", text: "web"),
            (title: "a whole place not in the list", text: "deploy@203.0.113.7:2222"),
            (title: "nothing typed", text: ""),
        ]
        var seconds = Array(repeating: [Double](), count: queries.count)
        var rows = Array(repeating: 0, count: queries.count)
        var selected = Array(repeating: false, count: queries.count)

        for _ in 0..<Self.runs {
            for (index, query) in queries.enumerated() {
                let start = DispatchTime.now().uptimeNanoseconds
                picker.query = query.text
                seconds[index].append(Self.seconds(since: start))
                rows[index] = picker.rows.sections.map(\.entries.count).reduce(0, +)
                selected[index] = picker.selected != nil
            }
        }

        #expect(catalog.sites.count == 1_000)
        #expect(catalog.aliases.count == 1_000)
        for (index, query) in queries.enumerated() {
            print("MEASURE rows for \(query.title) (\"\(query.text)\", \(rows[index]) rows) with 1,000 sites, 100 recents and 1,000 names: \(Times(seconds[index]).text)")
            #expect(rows[index] > 0)
            #expect(selected[index])
        }
        #expect(Times(seconds[0]).median < 0.5)
    }

    @Test("Measures what resolving adds to a connection, with the real ssh")
    func measuresResolving() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let empty = SSHResolver(configFile: fixture.emptyConfiguration, environment: Self.environment)
        let full = SSHResolver(configFile: fixture.configuration, environment: Self.environment)
        let typed = try ConnectionTarget(parsing: Self.notInConfiguration)
        let last = try ConnectionTarget(user: nil, host: Fixture.alias(999), port: nil)
        let root = try ServerAccount(user: "root", host: "127.0.0.1", port: 1)
        let lastAccount = try ServerAccount(user: "user-999", host: "127.0.0.1", port: 1)
        let cases: [(title: String, resolver: SSHResolver, request: ConnectionRequest, account: ServerAccount)] = [
            ("a host with an empty configuration", empty, ConnectionRequest(target: typed), root),
            ("a host not among 1,000 names", full, ConnectionRequest(target: typed), root),
            ("the last of 1,000 names", full, ConnectionRequest(target: last), lastAccount),
            ("a host through a jump, with an empty configuration", empty, ConnectionRequest(target: typed, jump: typed), root),
            ("the last of 1,000 names through a jump", full, ConnectionRequest(target: last, jump: typed), lastAccount),
        ]

        for (title, resolver, request, account) in cases {
            var resolved: [ResolvedHost] = []
            let times = try Self.times { resolved = try Self.resolve(request, with: resolver) }

            print("MEASURE resolving \(title) (\(resolved.count * 2) ssh -G): \(times.text)")
            #expect(resolved.first?.account == account)
            #expect(resolved.count == (request.jump == nil ? 1 : 2))
            #expect(resolved.last?.account == (request.jump == nil ? account : root))
        }
    }

    @Test("Measures looking a key up among ten thousand known hosts, plain and hashed, with the real ssh-keygen")
    func measuresLookingKeysUp() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let keys = [HostKeyFixtures.first, HostKeyFixtures.second, HostKeyFixtures.ecdsa]
        let lines = Array((0..<10_000).map { "\(Self.knownName($0)) \(keys[$0 % keys.count].line)\n" }.joined().utf8)
        let plain = try fixture.write("known_hosts", lines)
        let hashed = try fixture.write("known_hosts_hashed", lines)
        let hashing = try Launched(KnownHostKeys.programURL, ["-q", "-H", "-f", hashed], environment: Self.environment).finish()
        #expect(hashing.status == 0)
        #expect(try String(contentsOfFile: hashed, encoding: .utf8).hasPrefix("|1|"))
        let lastKeys = KnownHostKeys(plain: [keys[9_999 % keys.count].fingerprint])
        let cases: [(title: String, path: String, name: String, expected: KnownHostKeys)] = [
            ("the last of 10,000 plain names", plain, Self.knownName(9_999), lastKeys),
            ("a name not among 10,000 plain ones", plain, Self.absentKnownName, KnownHostKeys()),
            ("the last of 10,000 hashed names", hashed, Self.knownName(9_999), lastKeys),
            ("a name not among 10,000 hashed ones", hashed, Self.absentKnownName, KnownHostKeys()),
        ]

        for (title, path, name, expected) in cases {
            let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            var found: KnownHostKeys?
            let times = Self.times {
                found = KnownHostKeys.lookUp(
                    name,
                    in: KnownHostsFiles(user: [path], global: []),
                    home: nil,
                    environment: Self.environment,
                    until: Date().addingTimeInterval(30)
                )
            }

            print("MEASURE looking up \(title) (\(bytes) bytes) with ssh-keygen: \(times.text); the connector allows \(Int(SSHConnector.exitWait)) s")
            #expect(found == expected)
            #expect(times.max < SSHConnector.exitWait)
        }
    }

    @Test("Measures a thousand passwords in a keychain of its own: saving them, asking for each, reading one, and a catalog that asks")
    func measuresTheKeychain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let keychain = try TemporaryKeychain()
        defer { keychain.remove() }
        let store = keychain.store
        let key = try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array(HostKeyFixtures.first.fingerprint.utf8))
        let saved = try fixture.sites.map { SecretAccount.password(try #require($0.lastAccount)) }
        let absent = try (0..<1_000).map { SecretAccount.password(try ServerAccount(user: "nobody", host: "absent-\($0).example.org", port: 22)) }

        var each: [Double] = []
        for (index, account) in saved.enumerated() {
            let start = DispatchTime.now().uptimeNanoseconds
            try store.save(try SavedSecret(secret: Array("password \(index)".utf8), hostKey: key, isPending: false), for: account)
            each.append(Self.seconds(since: start))
        }
        let saving = each.reduce(0, +)
        let firstSaves = Times(Array(each.prefix(100)))
        let lastSaves = Times(Array(each.suffix(100)))
        var found = 0
        let asking = Self.times(runs: 5) { found = saved.filter(store.exists).count }
        var foundAbsent = -1
        let askingAbsent = Self.times(runs: 5) { foundAbsent = absent.filter(store.exists).count }
        var read: SavedSecret?
        let reading = try Self.times { read = try store.read(saved[500]) }
        let catalog = await Self.catalogChanges(
            storeFolder: fixture.storeFolder, sshFolder: fixture.sshFolder, home: fixture.home, secrets: store, runs: 5
        )

        print(String(format: "MEASURE saving 1,000 passwords in a keychain of its own: %.2f s, %.2f ms each (1 run)", saving, saving))
        print("MEASURE saving each of the first 100 of them: \(firstSaves.text)")
        print("MEASURE saving each of the last 100 of them: \(lastSaves.text)")
        print("MEASURE asking whether each of 1,000 saved accounts has a password, in a keychain of its own: \(asking.text); \(asking.each(of: 1_000))")
        print("MEASURE asking whether each of 1,000 accounts without one has a password, in a keychain of its own with 1,000: \(askingAbsent.text); \(askingAbsent.each(of: 1_000))")
        print("MEASURE reading one password among 1,000, in a keychain of its own: \(reading.text)")
        print("MEASURE a catalog of 1,000 sites, 100 recents and 1,000 names asking a keychain of its own with 1,000, from its creation to its sites shown: \(catalog.sites.text)")
        print("MEASURE the same catalog, to knowing which have a password saved: \(catalog.passwords.text)")
        print("MEASURE the same catalog, to its names shown: \(catalog.names.text)")
        print("MEASURE the same catalog, to the end of start(): \(catalog.started.text)")
        #expect(found == 1_000)
        #expect(foundAbsent == 0)
        #expect(read?.secret == Array("password 500".utf8))
        #expect(read?.hostKey?.fingerprint == HostKeyFixtures.first.fingerprint)
    }
}
