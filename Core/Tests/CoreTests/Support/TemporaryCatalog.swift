// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Browser
@testable import Core

/// A catalog of servers whose files are all in a temporary folder of its own: the store, the folder of `ssh` and the home directory.
///
/// Nothing of it touches `~/.ssh` or `~/Library/Application Support`.
@MainActor
final class TemporaryCatalog {
    /// The folder everything is in, by its real path; it stands for the home directory.
    let folder: URL

    /// The folder of the store, which the store makes when it first writes.
    let storeFolder: URL

    /// The folder that stands for `~/.ssh`.
    let sshFolder: URL

    let store: SiteStore
    let catalog: ServerCatalog

    /// Makes the folders, with the folder of `ssh` only if asked, and a catalog that is not started.
    init(
        makingSSHFolder: Bool = true, secrets: (any SecretStore)? = nil, editing: EditStore? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        guard let real = realpath(made.path, nil) else {
            throw POSIXError(.ENOENT)
        }
        defer { free(real) }
        folder = URL(fileURLWithPath: String(cString: real))
        storeFolder = folder.appendingPathComponent("store")
        sshFolder = folder.appendingPathComponent("ssh")
        if makingSSHFolder {
            try FileManager.default.createDirectory(at: sshFolder, withIntermediateDirectories: false)
        }
        store = SiteStore(folder: storeFolder, now: now)
        catalog = ServerCatalog(store: store, sshFolder: sshFolder.path, home: folder.path, secrets: secrets, editing: editing)
    }

    /// Stops the catalog and removes the folder, whatever permissions a test left on it.
    ///
    /// It waits, 10 seconds at most, for the job a worker may be running, such as noting a recent connection, which would
    /// make the folder of the store again.
    func remove() {
        catalog.stop()
        let deadline = Date().addingTimeInterval(10)
        let workers = [catalog.storeWorker, catalog.configWorker, catalog.keychainWorker, catalog.editsWorker]
        while !workers.allSatisfy(\.thread.isFinished), Date() < deadline {
            usleep(1_000)
        }
        for url in [storeFolder, sshFolder, folder] {
            chmod(url.path, 0o700)
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Writes the file of sites by hand, as another program would: a new file in place of the old one.
    func writeSites(_ text: String) throws {
        try writeSites(Array(text.utf8))
    }

    /// Writes these bytes as the file of sites, as another program would: a new file in place of the old one.
    func writeSites(_ bytes: [UInt8]) throws {
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        try Data(bytes).write(to: storeFolder.appendingPathComponent(SiteStore.sitesName), options: .atomic)
    }

    /// The bytes of the file of sites, or `nil` if there is none.
    func sitesBytes() -> Data? {
        try? Data(contentsOf: storeFolder.appendingPathComponent(SiteStore.sitesName))
    }
}
