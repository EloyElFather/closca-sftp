// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
@testable import Core

/// A store of secrets in memory, for the tests: it keeps each one as the bytes the keychain would keep.
final class MemorySecretStore: SecretStore {
    private struct State {
        var items: [SecretAccount: [UInt8]] = [:]
        var failsReading = false
        var failsSaving = false
        var failsRemoving = false
        var reads = 0
        var saves = 0
        var touchedOnMainThread = false
    }

    /// The status it fails with when told to.
    static let failure = SecretStoreError.keychain(status: -25293)

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let onRead: @Sendable (SecretAccount) -> Void
    private let onSave: @Sendable (SecretAccount) -> Void
    private let onExists: @Sendable (SecretAccount) -> Void

    /// Creates an empty store that calls `onRead` before each read, `onSave` before each save and `onExists` before each
    /// look, on the thread that does it.
    init(
        onRead: @escaping @Sendable (SecretAccount) -> Void = { _ in },
        onSave: @escaping @Sendable (SecretAccount) -> Void = { _ in },
        onExists: @escaping @Sendable (SecretAccount) -> Void = { _ in }
    ) {
        self.onRead = onRead
        self.onSave = onSave
        self.onExists = onExists
    }

    func read(_ account: SecretAccount) throws(SecretStoreError) -> SavedSecret? {
        onRead(account)
        let (bytes, fails) = state.withLock { state in
            state.touchedOnMainThread = state.touchedOnMainThread || Thread.isMainThread
            state.reads += 1
            return (state.items[account], state.failsReading)
        }
        if fails {
            throw Self.failure
        }
        guard let bytes else {
            return nil
        }
        return try SavedSecret(decoding: bytes)
    }

    func save(_ secret: SavedSecret, for account: SecretAccount) throws(SecretStoreError) {
        onSave(account)
        let fails = state.withLock { state in
            state.touchedOnMainThread = state.touchedOnMainThread || Thread.isMainThread
            if !state.failsSaving {
                state.items[account] = secret.encoded()
                state.saves += 1
            }
            return state.failsSaving
        }
        if fails {
            throw Self.failure
        }
    }

    func remove(_ account: SecretAccount) throws(SecretStoreError) {
        let fails = state.withLock { state in
            state.touchedOnMainThread = state.touchedOnMainThread || Thread.isMainThread
            if !state.failsRemoving {
                state.items[account] = nil
            }
            return state.failsRemoving
        }
        if fails {
            throw Self.failure
        }
    }

    func exists(_ account: SecretAccount) -> Bool {
        onExists(account)
        return state.withLock { state in
            state.touchedOnMainThread = state.touchedOnMainThread || Thread.isMainThread
            return state.items[account] != nil
        }
    }

    /// Saves a secret as if an earlier connection had; it counts as no use of the store.
    func put(_ secret: String, key: PresentedHostKey?, isPending: Bool = false, for account: SecretAccount) throws {
        let saved = try SavedSecret(secret: Array(secret.utf8), hostKey: key, isPending: isPending)
        state.withLock { $0.items[account] = saved.encoded() }
    }

    /// Leaves these bytes as the item of the account, whatever they are.
    func plant(_ bytes: [UInt8], for account: SecretAccount) {
        state.withLock { $0.items[account] = bytes }
    }

    /// What is saved for the account, read without counting, or `nil` if nothing is or it is not understood.
    func saved(_ account: SecretAccount) -> SavedSecret? {
        state.withLock { $0.items[account] }.flatMap { try? SavedSecret(decoding: $0) }
    }

    /// The bytes kept for the account, or `nil` if nothing is.
    func bytes(_ account: SecretAccount) -> [UInt8]? {
        state.withLock { $0.items[account] }
    }

    /// The secret saved for the account as text, or `nil` if nothing is.
    func secret(_ account: SecretAccount) -> String? {
        saved(account).map { String(decoding: $0.secret, as: UTF8.self) }
    }

    /// Every item it keeps, as bytes.
    var allBytes: [[UInt8]] {
        state.withLock { Array($0.items.values) }
    }

    /// Whether it was ever read, saved, removed or looked at on the main thread.
    var touchedOnMainThread: Bool {
        state.withLock { $0.touchedOnMainThread }
    }

    /// How many times it was read.
    var reads: Int {
        state.withLock { $0.reads }
    }

    /// How many times something was saved.
    var saves: Int {
        state.withLock { $0.saves }
    }

    /// Whether reading fails.
    var failsReading: Bool {
        get { state.withLock { $0.failsReading } }
        set { state.withLock { $0.failsReading = newValue } }
    }

    /// Whether saving fails.
    var failsSaving: Bool {
        get { state.withLock { $0.failsSaving } }
        set { state.withLock { $0.failsSaving = newValue } }
    }

    /// Whether removing fails.
    var failsRemoving: Bool {
        get { state.withLock { $0.failsRemoving } }
        set { state.withLock { $0.failsRemoving = newValue } }
    }
}
