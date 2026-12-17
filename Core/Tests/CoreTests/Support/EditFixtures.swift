// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

/// Folders, records and copies for the tests of the copies of files being edited.
enum EditFixtures {
    static let fingerprint = "SHA256:tVa9q0uTYBKZ+Mauxhplv8hRNZyAmqReLHZLms3ZlRc"
    static let otherFingerprint = "SHA256:NuVYGFUv/vD+XeTuc7QadktiYL/rn9jB7dSQucnO1ns"

    /// Makes an empty folder in the temporary folder of the user, and returns it under its real path.
    static func parent(_ label: String = "edit-store") throws -> URL {
        let made = try Fixtures.folder(label)
        let real = try #require(realpath(made.path, nil))
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }

    static func store(_ parent: URL) throws -> EditStore {
        try EditStore(parent: Array(parent.path.utf8))
    }

    static func identity(_ account: String = "web@intranet:22", jump: String? = nil, fingerprint: String? = fingerprint) throws -> ServerIdentity {
        ServerIdentity(
            account: try #require(ServerAccount(text: account)),
            jump: try jump.map { try #require(ServerAccount(text: $0)) },
            hostKey: try fingerprint.map { try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array($0.utf8)) }
        )
    }

    static func record(_ name: String = "nginx.conf", server: ServerIdentity? = nil, state: EditRecord.State = .open) throws -> EditRecord {
        EditRecord(
            server: try server ?? identity(),
            remotePath: Array("/etc/nginx/\(name)".utf8),
            name: Fixtures.name(name),
            state: state,
            remote: FileAttributes(size: 4, permissions: 0o100644, times: .init(accessed: 1, modified: 2)),
            uploadsOnSave: true,
            opened: Date(timeIntervalSinceReferenceDate: 818_965_552)
        )
    }

    /// Makes a copy whose file holds these bytes and whose base is a clone of it.
    static func copy(
        in store: EditStore, _ name: String = "nginx.conf", bytes: [UInt8] = Array("hola".utf8),
        server: ServerIdentity? = nil, state: EditRecord.State = .open
    ) throws -> EditCopy {
        let copy = try store.create(try record(name, server: server, state: state))
        try Data(bytes).write(to: file(of: copy))
        try copy.makeBase()
        return copy
    }

    static func url(_ path: [UInt8]) -> URL {
        URL(fileURLWithPath: String(decoding: path, as: UTF8.self))
    }

    static func file(of copy: EditCopy) -> URL {
        url(copy.filePath)
    }

    static func folder(of copy: EditCopy) -> URL {
        file(of: copy).deletingLastPathComponent().deletingLastPathComponent()
    }

    static func bytes(_ url: URL) -> [UInt8]? {
        (try? Data(contentsOf: url)).map { Array($0) }
    }

    /// The names in `Editing.noindex`.
    static func entries(_ store: EditStore) -> [String] {
        Fixtures.names(in: url(store.path))
    }

    /// Asks again for ten seconds while the answer is not the one wanted: a process another test is launching keeps a
    /// copy of the descriptor of a lock just let go, and with it the lock, from its fork to its exec.
    static func eventually(_ body: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while try !body() {
            guard Date() < deadline else {
                return false
            }
            usleep(1_000)
        }
        return true
    }

    /// Takes the loose copies of a server, asking again until there are as many as expected.
    static func takeLoose(_ count: Int, of server: ServerIdentity, from store: EditStore) -> [EditCopy] {
        var taken: [EditCopy] = []
        _ = eventually {
            taken.forEach { $0.release() }
            taken = store.takeLoose(of: server)
            return taken.count >= count
        }
        return taken
    }
}
