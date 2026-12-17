// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security
import Testing
@testable import Core

@Suite("Keychain store, on a keychain of its own", .timeLimit(.minutes(1)), .onOwnThreads)
struct KeychainStoreTests {
    // The calls that make, delete and list keychain files are deprecated: called through a protocol, they warn nothing.
    private protocol KeychainFiles: Sendable {
        func create(at path: String, password: String) -> (status: OSStatus, keychain: SecKeychain?)
        func delete(_ keychain: SecKeychain) -> OSStatus
        func searchList() -> [String]
        func path(of keychain: SecKeychain) -> String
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
            return ((list as NSArray?) as? [SecKeychain] ?? []).map(path)
        }

        @available(macOS, deprecated: 10.10)
        func path(of keychain: SecKeychain) -> String {
            var length = UInt32(PATH_MAX)
            var path = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            return SecKeychainGetPath(keychain, &length, &path) == errSecSuccess ? String(cString: path) : "?"
        }
    }

    // What a store asks of the keychain, each dictionary whole. Only what names the keychain of a trial, alone, goes on
    // to the keychain: a store that lost its keychain, as a sweep makes it, would otherwise search or write those of the person.
    private final class GuardedCalls: KeychainCalls, @unchecked Sendable {
        private let path: String
        private let lock = NSLock()
        private var recorded: [(call: String, dictionary: NSDictionary, passed: Bool)] = []

        init(path: String) {
            self.path = path
        }

        var calls: [(call: String, dictionary: NSDictionary)] {
            lock.withLock { recorded.map { ($0.call, $0.dictionary) } }
        }

        var strays: [String] {
            lock.withLock { recorded.filter { !$0.passed }.map { "\($0.call): \($0.dictionary)" } }
        }

        func copyMatching(_ query: [CFString: Any], _ result: inout CFTypeRef?) -> OSStatus {
            note("copy", query, passed: names(query, as: kSecMatchSearchList)) ? SecItemCopyMatching(query as CFDictionary, &result) : errSecParam
        }

        func add(_ attributes: [CFString: Any]) -> OSStatus {
            note("add", attributes, passed: names(attributes, as: kSecUseKeychain)) ? SecItemAdd(attributes as CFDictionary, nil) : errSecParam
        }

        func delete(_ query: [CFString: Any]) -> OSStatus {
            note("delete", query, passed: names(query, as: kSecMatchSearchList)) ? SecItemDelete(query as CFDictionary) : errSecParam
        }

        // Whether the dictionary names the keychain of the trial under this key, and no keychain under the other.
        private func names(_ dictionary: [CFString: Any], as key: CFString) -> Bool {
            let other = key == kSecUseKeychain ? kSecMatchSearchList : kSecUseKeychain
            let named: [SecKeychain]? = key == kSecUseKeychain
                ? dictionary[key].map { [$0 as! SecKeychain] }
                : dictionary[key] as? [SecKeychain]
            return dictionary[other] == nil && named.map { $0.map(KeychainStoreTests.files.path) == [path] } == true
        }

        private func note(_ call: String, _ dictionary: [CFString: Any], passed: Bool) -> Bool {
            lock.withLock { recorded.append((call, dictionary as NSDictionary, passed)) }
            return passed
        }
    }

    private static let files: any KeychainFiles = LegacyKeychainFiles()

    // A keychain in a folder of the test, a service nobody else uses, and what the keychains of the person were before.
    private struct Trial {
        let folder: URL
        let path: String
        let keychain: SecKeychain
        let service: String
        let searchListBefore: [String]
        let calls: GuardedCalls

        init() throws {
            searchListBefore = KeychainStoreTests.files.searchList()
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("keychain-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            path = folder.appendingPathComponent("trial.keychain").path
            service = "SFTPClient-test-\(UUID().uuidString)"
            let created = KeychainStoreTests.files.create(at: path, password: UUID().uuidString)
            guard created.status == errSecSuccess, let keychain = created.keychain else {
                try? FileManager.default.removeItem(at: folder)
                throw TrialError.notCreated(created.status)
            }
            self.keychain = keychain
            calls = GuardedCalls(path: KeychainStoreTests.files.path(of: keychain))
        }

        var store: KeychainStore {
            KeychainStore(keychain: keychain, service: service, calls: calls)
        }

        // A store of a keychain opened by its path, as the app opens one, under the service given or that of the trial.
        func opened(at path: String? = nil, service: String? = nil) -> KeychainStore? {
            KeychainStore(keychainAt: path ?? self.path, service: service ?? self.service, opener: KeychainStore.systemOpener, calls: calls)
        }

        // The attributes of every item of a service in this keychain, that of the trial unless another is given, asking for no data.
        func attributes(of service: String? = nil) -> [[String: Any]] {
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service ?? self.service,
                kSecMatchSearchList: [keychain],
                kSecReturnAttributes: true,
                kSecMatchLimit: kSecMatchLimitAll,
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else {
                return []
            }
            return (result as? [[String: Any]]) ?? []
        }

        // The data of the item of an account, read as this test, which wrote it.
        func data(of name: String) -> [UInt8]? {
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: name,
                kSecMatchSearchList: [keychain],
                kSecReturnData: true,
                kSecMatchLimit: kSecMatchLimitOne,
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else {
                return nil
            }
            return (result as? Data).map { [UInt8]($0) }
        }

        // Adds an item as another program could, with whatever data.
        func plant(_ data: [UInt8], as name: String, comment: String? = nil) -> OSStatus {
            var item: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: name,
                kSecUseKeychain: keychain,
                kSecValueData: Data(data),
            ]
            item[kSecAttrComment] = comment
            return SecItemAdd(item as CFDictionary, nil)
        }

        // Deletes the keychain and its folder, and records an issue if anything of the service reached the
        // keychains of the person, or their list changed.
        func remove() {
            let deleted = KeychainStoreTests.files.delete(keychain)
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
            #expect(calls.strays.isEmpty, "the store asked for keychains other than its own: \(calls.strays)")
            #expect(inPersonsKeychains == errSecItemNotFound, "an item of the test is in the keychains of the person")
            #expect(KeychainStoreTests.files.searchList() == searchListBefore)
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    private enum TrialError: Error {
        case notCreated(OSStatus)
    }

    private static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"

    private static func account() throws -> SecretAccount {
        .password(try ServerAccount(user: "root", host: "h", port: 2222))
    }

    private static func saved(_ secret: String, isPending: Bool = false) throws -> SavedSecret {
        try SavedSecret(
            secret: Array(secret.utf8),
            hostKey: try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array(fingerprint.utf8)),
            isPending: isPending
        )
    }

    @Test("Makes a keychain of its own for each test, outside the list of keychains of the person, and leaves nothing of it")
    func makesOwnKeychain() throws {
        let trial = try Trial()
        defer { trial.remove() }

        #expect(!Self.files.searchList().contains(trial.path))
        #expect(Self.files.searchList() == trial.searchListBefore)
        #expect(FileManager.default.fileExists(atPath: trial.path))
    }

    @Test("Reads back what it saved, and nothing for an account with nothing saved")
    func readsBack() throws {
        let trial = try Trial()
        defer { trial.remove() }
        let store = trial.store

        let before = try store.read(try Self.account())
        try store.save(try Self.saved("hunter2", isPending: true), for: try Self.account())
        let read = try #require(try store.read(try Self.account()))

        #expect(before == nil)
        #expect(read.secret == Array("hunter2".utf8))
        #expect(read.hostKey?.fingerprint == Self.fingerprint)
        #expect(read.isPending)
    }

    @Test("Saves in the place of what was saved for the account, in one item")
    func replaces() throws {
        let trial = try Trial()
        defer { trial.remove() }
        let store = trial.store

        try store.save(try Self.saved("first", isPending: true), for: try Self.account())
        try store.save(try Self.saved("second"), for: try Self.account())
        let read = try #require(try store.read(try Self.account()))

        #expect(read.secret == Array("second".utf8))
        #expect(!read.isPending)
        #expect(trial.attributes().count == 1)
    }

    @Test("Saves a new item in the place of one made before with the name of the account, which keeps nothing of the old one")
    func replacesItemMadeBefore() throws {
        let trial = try Trial()
        defer { trial.remove() }
        #expect(trial.plant(Array("planted".utf8), as: "password:root@h:2222", comment: "made by another program") == errSecSuccess)

        try trial.store.save(try Self.saved("hunter2"), for: try Self.account())

        let attributes = trial.attributes()
        #expect(attributes.count == 1)
        #expect(attributes.first?[kSecAttrComment as String] == nil)
        #expect(attributes.first?[kSecAttrLabel as String] as? String == "SFTPClient: root@h")
        #expect(try trial.store.read(try Self.account())?.secret == Array("hunter2".utf8))
    }

    @Test("Removes what was saved, and removing what is not there is no failure")
    func removes() throws {
        let trial = try Trial()
        defer { trial.remove() }
        let store = trial.store
        try store.save(try Self.saved("hunter2"), for: try Self.account())

        try store.remove(try Self.account())
        try store.remove(try Self.account())

        #expect(try store.read(try Self.account()) == nil)
        #expect(trial.attributes().isEmpty)
    }

    @Test("Tells whether something is saved for an account")
    func tellsExistence() throws {
        let trial = try Trial()
        defer { trial.remove() }
        let store = trial.store

        let before = store.exists(try Self.account())
        try store.save(try Self.saved("hunter2"), for: try Self.account())
        let saved = store.exists(try Self.account())
        try store.remove(try Self.account())

        #expect(!before)
        #expect(saved)
        #expect(!store.exists(try Self.account()))
    }

    @Test("Keeps apart the items of two accounts and of two services")
    func keepsApart() throws {
        let trial = try Trial()
        defer { trial.remove() }
        let other = SecretAccount.passphrase(keyPath: "/Users/u/.ssh/id")
        let otherService = KeychainStore(keychain: trial.keychain, service: trial.service + "-other", calls: trial.calls)

        try trial.store.save(try Self.saved("one"), for: try Self.account())
        try trial.store.save(try Self.saved("two"), for: other)

        #expect(try trial.store.read(try Self.account())?.secret == Array("one".utf8))
        #expect(try trial.store.read(other)?.secret == Array("two".utf8))
        #expect(try otherService.read(try Self.account()) == nil)
        #expect(!otherService.exists(other))
    }

    @Test("Names the item by the account, labels it with the user and the host, and keeps everything else in its protected data")
    func keepsEverythingInData() throws {
        let trial = try Trial()
        defer { trial.remove() }
        let account = try Self.account()

        try trial.store.save(try Self.saved("hunter2-recognizable", isPending: true), for: account)

        let attributes = try #require(trial.attributes().first)
        #expect(attributes[kSecAttrAccount as String] as? String == "password:root@h:2222")
        #expect(attributes[kSecAttrService as String] as? String == trial.service)
        #expect(attributes[kSecAttrLabel as String] as? String == "SFTPClient: root@h")
        #expect(attributes[kSecAttrComment as String] == nil)
        #expect(attributes[kSecAttrDescription as String] == nil)
        #expect(attributes[kSecAttrGeneric as String] == nil)
        #expect((attributes[kSecAttrSynchronizable as String] as? Bool) != true)
        let shown = attributes.values.map { "\($0)" }
        #expect(!shown.contains { $0.contains("hunter2") || $0.contains(Self.fingerprint) })
        #expect(trial.data(of: "password:root@h:2222") == (try Self.saved("hunter2-recognizable", isPending: true)).encoded())
    }

    @Test("Does not understand an item whose data is not what this app writes, and leaves it as it is")
    func leavesMalformedItem() throws {
        let trial = try Trial()
        defer { trial.remove() }
        #expect(trial.plant(Array("plain password".utf8), as: "password:root@h:2222") == errSecSuccess)

        #expect(throws: SecretStoreError.malformed) {
            try trial.store.read(try Self.account())
        }
        #expect(trial.store.exists(try Self.account()))
        #expect(trial.data(of: "password:root@h:2222") == Array("plain password".utf8))
    }

    @Test("Refuses the passphrase of a key whose path names no item, and finds nothing for it")
    func refusesInvalidAccount() throws {
        let trial = try Trial()
        defer { trial.remove() }
        let account = SecretAccount.passphrase(keyPath: "/" + String(repeating: "k", count: 99))

        #expect(throws: SecretStoreError.invalidAccount) {
            try trial.store.save(try Self.saved("hunter2"), for: account)
        }
        #expect(throws: SecretStoreError.invalidAccount) {
            try trial.store.read(account)
        }
        #expect(throws: SecretStoreError.invalidAccount) {
            try trial.store.remove(account)
        }
        #expect(!trial.store.exists(account))
        #expect(trial.attributes().isEmpty)
    }

    // The paths a store was asked to open, which it never opens.
    private final class RecordedOpener: KeychainOpener, @unchecked Sendable {
        private let lock = NSLock()
        private var opened: [String] = []

        var paths: [String] {
            lock.withLock { opened }
        }

        func open(_ path: String) -> SecKeychain? {
            lock.withLock { opened.append(path) }
            return nil
        }
    }

    @Test("Names its keychain in every search and every new item, and asks nothing else: each dictionary it gives the keychain, whole")
    func namesItsKeychainAlways() throws {
        let trial = try Trial()
        defer { trial.remove() }
        let store = trial.store
        let account = try Self.account()
        let saved = try Self.saved("hunter2")

        _ = try store.read(account)
        _ = store.exists(account)
        try store.save(saved, for: account)
        try store.remove(account)

        let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: trial.service, kSecAttrAccount: "password:root@h:2222"]
        let search = item.merging([kSecMatchSearchList: [trial.keychain]]) { $1 }
        let expected: [(call: String, dictionary: [CFString: Any])] = [
            ("copy", search.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }),
            ("copy", search.merging([kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }),
            ("delete", search),
            ("add", item.merging([
                kSecUseKeychain: trial.keychain, kSecValueData: Data(saved.encoded()), kSecAttrLabel: "SFTPClient: root@h",
                kSecAttrSynchronizable: false,
            ]) { $1 }),
            ("delete", search),
        ]
        let calls = trial.calls.calls
        #expect(calls.map(\.call) == expected.map(\.call))
        for (made, wanted) in zip(calls, expected) {
            #expect(made.dictionary.isEqual(wanted.dictionary as NSDictionary), "\(made.call): \(made.dictionary)")
        }
    }

    @Test("Opens a keychain file by its full path, and keeps what it saves there and nowhere else")
    func opensKeychainByPath() throws {
        let trial = try Trial()
        defer { trial.remove() }
        let store = try #require(trial.opened())

        try store.save(try Self.saved("hunter2"), for: try Self.account())

        #expect(try store.read(try Self.account())?.secret == Array("hunter2".utf8))
        #expect(trial.attributes().count == 1)
        #expect(try trial.store.read(try Self.account())?.secret == Array("hunter2".utf8))
    }

    @Test("Opens no store where there is no keychain: a file that is missing, one that is not a keychain, an empty one, or a folder", arguments: [
        "missing", "garbage", "empty", "folder",
    ])
    func opensNothingWithoutKeychain(kind: String) throws {
        let trial = try Trial()
        defer { trial.remove() }
        let path = trial.folder.appendingPathComponent("\(kind).keychain-db").path
        switch kind {
        case "garbage":
            try Data("not a keychain".utf8).write(to: URL(fileURLWithPath: path))
        case "empty":
            try Data().write(to: URL(fileURLWithPath: path))
        case "folder":
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        default:
            break
        }

        #expect(KeychainStore(keychainAt: path, service: trial.service) == nil)
        #expect(trial.opened(at: path) == nil)
    }

    @Test("Opens, as the app does, a keychain file by its full path")
    func opensAsTheAppDoes() throws {
        let trial = try Trial()
        defer { trial.remove() }

        #expect(KeychainStore(keychainAt: trial.path, service: trial.service) != nil)
    }

    @Test("Opens nothing for a path that is not full, which the keychain would take from the folder of keychains of the person", arguments: [
        "login.keychain-db", "./login.keychain-db", "~/Library/Keychains/login.keychain-db", "",
    ])
    func opensNothingRelative(path: String) {
        let opener = RecordedOpener()

        #expect(KeychainStore(keychainAt: path, service: "SFTPClient-test", opener: opener) == nil)
        #expect(opener.paths.isEmpty)
    }

    @Test("Keeps apart what two keychains hold for the same account and service: what one store saves, the other does not see, replace or remove")
    func keepsKeychainsApart() throws {
        let first = try Trial()
        defer { first.remove() }
        let second = try Trial()
        defer { second.remove() }
        let one = try #require(first.opened())
        let other = try #require(second.opened(service: first.service))
        let account = try Self.account()

        try one.save(try Self.saved("one"), for: account)
        let seenByOther = try other.read(account)
        let existsForOther = other.exists(account)
        try other.save(try Self.saved("other"), for: account)
        let afterOtherSaved = try one.read(account)?.secret
        try other.remove(account)

        #expect(seenByOther == nil)
        #expect(!existsForOther)
        #expect(afterOtherSaved == Array("one".utf8))
        #expect(try one.read(account)?.secret == Array("one".utf8))
        #expect(try other.read(account) == nil)
        #expect(first.attributes().count == 1)
        #expect(second.attributes(of: first.service).isEmpty)
    }

    @Test("Says where the login keychain of the account is, in the home the system has for it, without opening it")
    func tellsLoginKeychainPath() throws {
        let home = String(cString: try #require(getpwuid(getuid())).pointee.pw_dir)

        #expect(KeychainStore.loginKeychainPath() == home + "/Library/Keychains/login.keychain-db")
    }

    @Test("Saves under the service of the app in the keychains of the person, which no test reaches")
    func usesServiceOfApp() {
        #expect(KeychainStore.service == "SFTPClient")
    }
}
