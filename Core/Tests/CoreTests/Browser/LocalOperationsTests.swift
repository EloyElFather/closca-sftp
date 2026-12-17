// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Local file operations", .timeLimit(.minutes(1)), .onOwnThreads)
struct LocalOperationsTests {
    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func name(_ text: String) throws -> FileName {
        try #require(FileName(bytes(text)))
    }

    private static func path(_ url: URL) throws -> FilePath {
        try #require(FilePath(absolute: bytes(url.path)))
    }

    // A directory of its own for each test, under its real path: the temporary folder is behind a link.
    private static func makeDirectory() throws -> URL {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-operations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        let real = try #require(realpath(made.path, nil))
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }

    private static func names(in directory: URL) throws -> Set<[UInt8]> {
        var names: Set<[UInt8]> = []
        try LocalDirectory().list(path(directory)) { batch in
            names.formUnion(batch.map(\.name.bytes))
        }
        return names
    }

    // The descriptors of this program open on the file at this path.
    private static func descriptors(at path: String) -> Int {
        var count = 0
        for descriptor in 0..<getdtablesize() {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else {
                continue
            }
            let length = buffer.firstIndex(of: 0) ?? buffer.count
            if String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self) == path {
                count += 1
            }
        }
        return count
    }

    private static func mode(of url: URL) -> UInt32? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return nil
        }
        return UInt32(info.st_mode)
    }

    @Test("Refuses to rename onto a file that exists, and leaves both as they were")
    func refusesRenameOntoFile() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = directory.appendingPathComponent("a")
        let new = directory.appendingPathComponent("b")
        try Data("a".utf8).write(to: old)
        try Data("b".utf8).write(to: new)

        #expect(throws: OperationFailure.alreadyExists) {
            try LocalDirectory().rename(Self.path(old), to: Self.name("b"))
        }
        #expect(try Data(contentsOf: old) == Data("a".utf8))
        #expect(try Data(contentsOf: new) == Data("b".utf8))
    }

    @Test("Refuses to rename onto a broken link, and leaves the link")
    func refusesRenameOntoBrokenLink() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = directory.appendingPathComponent("a")
        let broken = directory.appendingPathComponent("broken")
        try Data().write(to: old)
        try FileManager.default.createSymbolicLink(atPath: broken.path, withDestinationPath: "nowhere")

        #expect(throws: OperationFailure.alreadyExists) {
            try LocalDirectory().rename(Self.path(old), to: Self.name("broken"))
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: broken.path) == "nowhere")
    }

    @Test("Renames a file within its directory")
    func renamesFile() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("x".utf8).write(to: directory.appendingPathComponent("a"))

        try LocalDirectory().rename(Self.path(directory.appendingPathComponent("a")), to: Self.name("año"))

        #expect(try Self.names(in: directory) == [Self.bytes("año")])
        #expect(try Data(contentsOf: directory.appendingPathComponent("año")) == Data("x".utf8))
    }

    @Test("Renames a file changing only capitals, which APFS takes for the same file")
    func renamesChangingOnlyCapitals() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("x".utf8).write(to: directory.appendingPathComponent("Foo"))

        try LocalDirectory().rename(Self.path(directory.appendingPathComponent("Foo")), to: Self.name("foo"))

        #expect(try Self.names(in: directory) == [Self.bytes("foo")])
    }

    @Test("Refuses to rename onto a name that APFS takes for one that exists, and replaces nothing")
    func refusesRenameOntoEquivalentName() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let composed = directory.appendingPathComponent("caf\u{E9}")
        try Data("kept".utf8).write(to: composed)
        try Data().write(to: directory.appendingPathComponent("a"))

        #expect(throws: OperationFailure.alreadyExists) {
            try LocalDirectory().rename(Self.path(directory.appendingPathComponent("a")), to: Self.name("cafe\u{301}"))
        }
        #expect(try Data(contentsOf: composed) == Data("kept".utf8))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("a").path))
    }

    @Test("Makes a directory, and refuses to make one where something exists")
    func makesDirectory() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let new = directory.appendingPathComponent("new")

        let reference = directory.appendingPathComponent("reference")
        #expect(mkdir(reference.path, 0o777) == 0)

        try LocalDirectory().makeDirectory(Self.path(new))

        #expect(Self.mode(of: new).map { $0 & 0o170000 } == 0o040000)
        #expect(Self.mode(of: new) == Self.mode(of: reference))
        #expect(throws: OperationFailure.alreadyExists) {
            try LocalDirectory().makeDirectory(Self.path(new))
        }
    }

    @Test("Makes an empty file, and never one where something is, a broken link included")
    func makesFile() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let new = directory.appendingPathComponent("new.txt")
        let broken = directory.appendingPathComponent("broken")
        #expect(symlink("nowhere", broken.path) == 0)
        let reference = directory.appendingPathComponent("reference")
        let made = open(reference.path, O_WRONLY | O_CREAT | O_EXCL, 0o666)
        try #require(made >= 0)
        close(made)

        try LocalDirectory().makeFile(Self.path(new))

        #expect(Self.descriptors(at: new.path) == 0)
        #expect(Self.mode(of: new).map { $0 & 0o170000 } == 0o100000)
        #expect(Self.mode(of: new) == Self.mode(of: reference))
        #expect(try FileManager.default.attributesOfItem(atPath: new.path)[.size] as? Int == 0)
        #expect(throws: OperationFailure.alreadyExists) {
            try LocalDirectory().makeFile(Self.path(new))
        }
        #expect(throws: OperationFailure.alreadyExists) {
            try LocalDirectory().makeFile(Self.path(broken))
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("nowhere").path))
    }

    @Test("Refuses to make a file without permission to write in its parent")
    func refusesFileWithoutPermission() throws {
        let directory = try Self.makeDirectory()
        let locked = directory.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        chmod(locked.path, 0o555)
        defer {
            chmod(locked.path, 0o755)
            try? FileManager.default.removeItem(at: directory)
        }

        do {
            try LocalDirectory().makeFile(Self.path(locked.appendingPathComponent("new")))
            Issue.record("Making a file without permission did not fail")
        } catch {
            #expect(OperationFailure(error) == .browse(.accessDenied))
        }
        #expect(try Self.names(in: locked).isEmpty)
    }

    @Test("Gives the disk of what a link to a directory leads to, as for the directory a pane reached through it")
    func deviceFollowsLink() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("to-dev")
        #expect(symlink("/dev", link.path) == 0)
        let local = LocalDirectory()

        let throughLink = try local.device(of: Self.path(link))

        #expect(throughLink == (try local.device(of: try #require(FilePath(absolute: Array("/dev".utf8))))))
        #expect(throughLink != (try local.device(of: Self.path(directory))))
    }

    @Test("Refuses to make a directory without permission to write in its parent")
    func refusesDirectoryWithoutPermission() throws {
        let directory = try Self.makeDirectory()
        let locked = directory.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        chmod(locked.path, 0o555)
        defer {
            chmod(locked.path, 0o755)
            try? FileManager.default.removeItem(at: directory)
        }

        do {
            try LocalDirectory().makeDirectory(Self.path(locked.appendingPathComponent("new")))
            Issue.record("Making a directory without permission did not fail")
        } catch {
            #expect(OperationFailure(error) == .browse(.accessDenied))
        }
        #expect(try Self.names(in: locked).isEmpty)
    }

    @Test("Sets the permissions of a link itself, and never of the file it points to")
    func setsPermissionsWithoutFollowingLinks() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("file")
        let link = directory.appendingPathComponent("link")
        try Data().write(to: file)
        chmod(file.path, 0o644)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "file")

        try LocalDirectory().setPermissions(0o600, of: Self.path(link))

        #expect(Self.mode(of: file) == 0o100644)
        #expect(Self.mode(of: link) == 0o120600)

        try LocalDirectory().setPermissions(0o100640, of: Self.path(file))

        #expect(Self.mode(of: file) == 0o100640)

        try LocalDirectory().setPermissions(0xFFFF_0000 | 0o600, of: Self.path(file))

        #expect(Self.mode(of: file) == 0o100600)
    }

    @Test("Removes a link to a directory and leaves what is inside the directory")
    func removesLinkNotItsDirectory() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target")
        let inside = target.appendingPathComponent("kept")
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data().write(to: inside)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target")

        try LocalDirectory().removeFile(Self.path(link))

        #expect(Self.mode(of: link) == nil)
        #expect(FileManager.default.fileExists(atPath: inside.path))
    }

    @Test("Refuses to remove a directory as if it were a file")
    func refusesDirectoryAsFile() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let empty = directory.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)

        #expect(throws: (any Error).self) {
            try LocalDirectory().removeFile(Self.path(empty))
        }
        #expect(Self.mode(of: empty) != nil)
    }

    @Test("Removes an empty directory, and refuses one that is not empty")
    func removesDirectory() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let empty = directory.appendingPathComponent("empty")
        let full = directory.appendingPathComponent("full")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: full, withIntermediateDirectories: false)
        try Data().write(to: full.appendingPathComponent("x"))

        try LocalDirectory().removeDirectory(Self.path(empty))
        do {
            try LocalDirectory().removeDirectory(Self.path(full))
            Issue.record("Removing a full directory did not fail")
        } catch {
            #expect(OperationFailure(error) == .notEmptied)
        }

        #expect(Self.mode(of: empty) == nil)
        #expect(Self.mode(of: full) != nil)
    }

    @Test("Gives the attributes of a link itself, and says when there is nothing")
    func givesLinkAttributes() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")

        let attributes = try LocalDirectory().linkAttributes(of: Self.path(link))

        #expect(attributes.permissions.map { $0 & 0o170000 } == 0o120000)
        #expect(attributes.size == 7)
        do {
            _ = try LocalDirectory().linkAttributes(of: Self.path(directory.appendingPathComponent("missing")))
            Issue.record("Asking for nothing did not fail")
        } catch {
            #expect(OperationFailure(error) == .browse(.notFound))
        }
    }

    @Test("Reads where a link points, and tells the disk of a directory")
    func readsLinkAndDevice() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("link")
        // With symlink itself: FileManager writes the destination with its accents taken apart.
        #expect(symlink("../año", link.path) == 0)
        var info = stat()
        #expect(lstat(directory.path, &info) == 0)

        #expect(try LocalDirectory().linkDestination(of: Self.path(link)) == Self.bytes("../año"))
        #expect(throws: POSIXError(.EINVAL)) {
            try LocalDirectory().linkDestination(of: Self.path(directory))
        }
        #expect(try LocalDirectory().device(of: Self.path(directory)) == UInt64(UInt32(bitPattern: info.st_dev)))
        #expect(try LocalDirectory().device(of: .root) != nil)
    }

    @Test("Refuses to remove a file locked in the Finder")
    func refusesLockedFile() throws {
        let directory = try Self.makeDirectory()
        let file = directory.appendingPathComponent("locked")
        try Data().write(to: file)
        #expect(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        defer {
            chflags(file.path, 0)
            try? FileManager.default.removeItem(at: directory)
        }

        do {
            try LocalDirectory().removeFile(Self.path(file))
            Issue.record("Removing a locked file did not fail")
        } catch {
            #expect(OperationFailure(error) == .notAllowedByMacOS)
        }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("Moves to the Trash the file at exactly the bytes of the path")
    func movesToTrash() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("año")
        try Data().write(to: file)
        let asked = Latch<[UInt8]>()
        let source = LocalDirectory(trash: { url in
            asked.set(url.withUnsafeFileSystemRepresentation { Array(UnsafeBufferPointer(
                start: UnsafeRawPointer($0!).assumingMemoryBound(to: UInt8.self), count: strlen($0!)
            )) })
        })

        #expect(try source.moveToTrash(Self.path(file)) == .trashed)
        #expect(asked.wait(until: Date()) == Self.bytes(file.path))
    }

    @Test("Tells when the disk has no Trash, and passes on any other failure")
    func tellsNoTrash() throws {
        let unsupported = LocalDirectory(trash: { _ in throw CocoaError(.featureUnsupported) })
        let denied = LocalDirectory(trash: { _ in throw CocoaError(.fileWriteNoPermission) })
        let file = try #require(FilePath(absolute: Self.bytes("/nowhere/file")))

        #expect(try unsupported.moveToTrash(file) == .noTrash)
        #expect(throws: CocoaError(.fileWriteNoPermission)) {
            try denied.moveToTrash(file)
        }
    }

    @Test("Says that what is no longer there to move to the Trash is not found")
    func trashesWhatIsGone() throws {
        let gone = LocalDirectory(trash: { _ in throw CocoaError(.fileNoSuchFile) })
        let file = try #require(FilePath(absolute: Self.bytes("/nowhere/file")))

        #expect(throws: POSIXError(.ENOENT)) {
            try gone.moveToTrash(file)
        }
        #expect(OperationFailure(POSIXError(.ENOENT)) == .browse(.notFound))
    }
}
