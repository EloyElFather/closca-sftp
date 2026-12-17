// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security

/// Keeps secrets in one keychain file: one generic password for each account, of the service `SFTPClient`, not synchronized.
///
/// Every search names that keychain and every new item goes into it. Neither the list of keychains of the person nor
/// the default one counts: any program of the account changes them without a dialog, and a secret would follow them.
/// The item is named by the account and labelled for a person to read; the secret, the key of the server and the
/// mark go in its protected data and nowhere else, since another program can change attributes without reading them.
/// An item is never updated, always made anew, so that its access list is that of the app.
/// Reading or saving may wait for a dialog of macOS: it is never done on the main thread nor on those of `async` code.
///
/// Unchecked: a reference to a keychain does not change once it is made, so any thread may use it.
public struct KeychainStore: SecretStore, @unchecked Sendable {
    /// The service the items of the app are saved under.
    public static let service = "SFTPClient"

    /// Where the login keychain of an account is, in its home directory.
    static let loginKeychainName = "Library/Keychains/login.keychain-db"

    /// What opens a keychain file for the store of the app.
    static let systemOpener: any KeychainOpener = LegacyKeychainOpener()

    private let service: String
    // The only keychain items are searched in and added to.
    private let keychain: SecKeychain
    private let calls: any KeychainCalls

    /// Opens the keychain file at this full path, for the items of a service, without asking any setting which
    /// keychain to use; `nil` if there is no keychain there. Opening shows no dialog (measured).
    public init?(keychainAt path: String, service: String = KeychainStore.service) {
        self.init(keychainAt: path, service: service, opener: Self.systemOpener)
    }

    /// Opens the keychain file at this full path with the opener and the calls given, which a test records.
    init?(keychainAt path: String, service: String, opener: any KeychainOpener, calls: any KeychainCalls = SystemKeychainCalls()) {
        // The keychain takes any other path from the folder of keychains of the person (measured).
        guard path.hasPrefix("/"), let keychain = opener.open(path) else {
            return nil
        }
        self.init(keychain: keychain, service: service, calls: calls)
    }

    /// Creates a store of one keychain and one service, which a test makes its own, and may record the calls of.
    init(keychain: SecKeychain, service: String, calls: any KeychainCalls = SystemKeychainCalls()) {
        self.service = service
        self.keychain = keychain
        self.calls = calls
    }

    /// Returns the path of the login keychain of the account this program runs as, in the home the system has for
    /// it, not the one `HOME` says; `nil` if the system has none.
    public static func loginKeychainPath() -> String? {
        guard let entry = getpwuid(getuid()), let home = entry.pointee.pw_dir else {
            return nil
        }
        return String(cString: home) + "/" + loginKeychainName
    }

    public func read(_ account: SecretAccount) throws(SecretStoreError) -> SavedSecret? {
        var query = try query(for: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = calls.copyMatching(query, &result)
        guard status != errSecItemNotFound else {
            return nil
        }
        guard status == errSecSuccess else {
            throw .keychain(status: status)
        }
        guard let data = result as? Data else {
            throw .malformed
        }
        return try SavedSecret(decoding: [UInt8](data))
    }

    /// Saves the secret in a new item, in the place of whatever item had the name of the account.
    ///
    /// Never by updating one: an item keeps its access list, and one another program made before with that name
    /// would let that program read the secret without a dialog. If somebody makes the item again between removing
    /// and adding, saving fails and is not tried again.
    public func save(_ secret: SavedSecret, for account: SecretAccount) throws(SecretStoreError) {
        let query = try query(for: account)
        let removed = calls.delete(query)
        guard removed == errSecSuccess || removed == errSecItemNotFound else {
            throw .keychain(status: removed)
        }
        var item = query
        item[kSecMatchSearchList] = nil
        item[kSecValueData] = Data(secret.encoded())
        item[kSecAttrLabel] = account.label
        item[kSecAttrSynchronizable] = false
        item[kSecUseKeychain] = keychain
        let added = calls.add(item)
        guard added == errSecSuccess else {
            throw .keychain(status: added)
        }
    }

    public func remove(_ account: SecretAccount) throws(SecretStoreError) {
        let status = calls.delete(try query(for: account))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw .keychain(status: status)
        }
    }

    public func exists(_ account: SecretAccount) -> Bool {
        guard var query = try? query(for: account) else {
            return false
        }
        // The attributes and not the data: asking for them shows no dialog (measured).
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        return calls.copyMatching(query, &result) == errSecSuccess
    }

    // What finds the item of the account: generic password, service, its name, and only in the keychain of the store.
    private func query(for account: SecretAccount) throws(SecretStoreError) -> [CFString: Any] {
        guard let name = account.itemName else {
            throw .invalidAccount
        }
        return [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: name,
            kSecMatchSearchList: [keychain],
        ]
    }
}

/// The calls a store makes to the keychain, which a test records.
protocol KeychainCalls: Sendable {
    /// Finds what the query asks for, as `SecItemCopyMatching`.
    func copyMatching(_ query: [CFString: Any], _ result: inout CFTypeRef?) -> OSStatus

    /// Adds an item, as `SecItemAdd`.
    func add(_ attributes: [CFString: Any]) -> OSStatus

    /// Deletes what the query finds, as `SecItemDelete`.
    func delete(_ query: [CFString: Any]) -> OSStatus
}

/// The calls of the keychain of the system.
struct SystemKeychainCalls: KeychainCalls {
    func copyMatching(_ query: [CFString: Any], _ result: inout CFTypeRef?) -> OSStatus {
        SecItemCopyMatching(query as CFDictionary, &result)
    }

    func add(_ attributes: [CFString: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func delete(_ query: [CFString: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// Opens a keychain file by its path, which a test replaces.
protocol KeychainOpener: Sendable {
    /// Returns the keychain at this path, or `nil` if there is none that can be opened.
    func open(_ path: String) -> SecKeychain?
}

// The only calls that open a keychain file by its path are marked deprecated, with nothing in their place for a
// file: called through a protocol, as the tests do, they warn nothing.
private struct LegacyKeychainOpener: KeychainOpener {
    @available(macOS, deprecated: 10.10)
    func open(_ path: String) -> SecKeychain? {
        var keychain: SecKeychain?
        guard SecKeychainOpen(path, &keychain) == errSecSuccess, let keychain else {
            return nil
        }
        // Opening looks at nothing (measured): only the status says whether a keychain is there.
        var status: SecKeychainStatus = 0
        guard SecKeychainGetStatus(keychain, &status) == errSecSuccess else {
            return nil
        }
        return keychain
    }
}
