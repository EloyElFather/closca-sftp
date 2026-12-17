// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

private func relative(_ text: String) -> RelativePath {
    RelativePath(text.split(separator: "/").map { name(String($0)) })
}

@Suite("Walking a tree a part at a time", .timeLimit(.minutes(1)), .onOwnThreads)
struct TreeWalkTests {
    // Walks to the end and returns everything it gave.
    private func walk(_ walk: TreeWalk, on source: any DirectorySource) throws -> [WalkItem] {
        var walk = walk
        var items: [WalkItem] = []
        while let item = try walk.next(on: source) {
            items.append(item)
        }
        return items
    }

    private func text(_ path: RelativePath) -> String {
        path.components.map { String(decoding: $0.bytes, as: UTF8.self) }.joined(separator: "/")
    }

    // Writes each item as text, for comparing: "d a", "f a/x", "s a/l link".
    private func described(_ items: [WalkItem]) -> [String] {
        items.map {
            switch $0 {
            case .folder(let path):
                "d \(text(path))"
            case .file(let path, _):
                "f \(text(path))"
            case .skipped(let path, let reason):
                "s \(text(path)) \(reason)"
            }
        }
    }

    private func source(_ build: (MemorySource) -> Void) -> MemorySource {
        let source = MemorySource()
        source.addDirectory("/src")
        build(source)
        return source
    }

    // MARK: Order

    @Test("Gives each folder before what is inside it, and each file once with its row")
    func givesFoldersBeforeTheirContents() throws {
        let source = source {
            $0.addFile("/src/a/f1")
            $0.addFile("/src/a/b/f2")
            $0.addFile("/src/a/b/c/f3")
            $0.addFile("/src/a/f4")
            $0.addFile("/src/top.txt", mode: 0o600)
        }

        let items = try walk(TreeWalk(roots: [(name("a"), .directory), (name("top.txt"), .file)], in: MemorySource.path("/src"), direction: .download), on: source)

        #expect(described(items) == ["d a", "f a/f1", "d a/b", "f a/b/f2", "d a/b/c", "f a/b/c/f3", "f a/f4", "f top.txt"])
        guard case .file(_, let row) = items.last else {
            Issue.record("The last item is not a file")
            return
        }
        #expect(row.name == name("top.txt") && row.permissions == 0o100600)
    }

    @Test("Walks a tree of this Mac the same way")
    func walksATreeOfThisMac() throws {
        let folder = try Fixtures.folder("walk")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("a/f1"))
        try Data().write(to: folder.appendingPathComponent("a/b/f2"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("a/link").path, withDestinationPath: "/etc")
        #expect(mkfifo(folder.appendingPathComponent("a/pipe").path, 0o600) == 0)

        let items = try walk(TreeWalk(roots: [(name("a"), .directory)], in: FilePath(absolute: Array(folder.path.utf8))!, direction: .upload), on: LocalDirectory())

        #expect(Set(described(items)) == ["d a", "f a/f1", "d a/b", "f a/b/f2", "s a/link link", "s a/pipe special"])
        #expect(described(items).firstIndex(of: "d a/b")! < described(items).firstIndex(of: "f a/b/f2")!)
        #expect(described(items).first == "d a")
    }

    // MARK: Links and what is not a file

    @Test("Skips a link inside a folder without listing it, also when the listing calls it a folder")
    func skipsALinkInside() throws {
        for lies in [false, true] {
            let source = source {
                $0.addFile("/outside/secret")
                $0.addLink("/src/d/l", to: "/outside")
                $0.addFile("/src/d/f")
                $0.listsLinksAsDirectories = lies
            }

            let items = try walk(TreeWalk(roots: [(name("d"), .directory)], in: MemorySource.path("/src"), direction: .download), on: source)

            #expect(described(items) == ["d d", "s d/l link", "f d/f"])
            #expect(!source.log.contains(.openListing(MemorySource.path("/src/d/l"))))
            #expect(!source.log.contains(.openListing(MemorySource.path("/outside"))))
        }
    }

    @Test("Follows a link chosen directly once: into a folder, without following the links inside, or to a file")
    func followsAChosenLinkOnce() throws {
        let source = source {
            $0.addFile("/target/t1")
            $0.addLink("/target/inner", to: "/elsewhere")
            $0.addFile("/elsewhere/e")
            $0.addFile("/file", mode: 0o640)
            $0.addLink("/src/to-folder", to: "/target")
            $0.addLink("/src/to-file", to: "/file")
        }

        source.addLink("/src/broken", to: "/nowhere")
        source.addSpecial("/pipe")
        source.addLink("/src/to-pipe", to: "/pipe")

        let items = try walk(TreeWalk(
            roots: [(name("to-folder"), .link), (name("broken"), .link), (name("to-pipe"), .link), (name("to-file"), .link)],
            in: MemorySource.path("/src"), direction: .download
        ), on: source)

        #expect(described(items).filter { !$0.hasPrefix("s broken") } == ["d to-folder", "f to-folder/t1", "s to-folder/inner link", "s to-pipe special", "f to-file"])
        #expect(items.contains(.skipped(relative("broken"), .failed(.browse(.notFound)))))
        guard case .file(_, let row) = items.last else {
            Issue.record("The link to a file is not a file")
            return
        }
        #expect(row.kind == .file && row.permissions == 0o100640)
        #expect(!source.log.contains(.openListing(MemorySource.path("/src/to-folder/inner"))))
    }

    @Test("Never follows a root that has become a link since it was chosen as something else")
    func neverFollowsARootThatBecameALink() throws {
        let source = source {
            $0.addFile("/target/t1")
            $0.addLink("/src/was-folder", to: "/target")
        }

        let items = try walk(TreeWalk(roots: [(name("was-folder"), .directory)], in: MemorySource.path("/src"), direction: .upload), on: source)

        #expect(described(items) == ["s was-folder link"])
    }

    @Test("Skips named pipes, sockets and devices")
    func skipsWhatIsNotAFile() throws {
        let source = source {
            $0.addSpecial("/src/d/pipe")
            $0.addFile("/src/d/f")
        }

        let items = try walk(TreeWalk(roots: [(name("d"), .directory)], in: MemorySource.path("/src"), direction: .download), on: source)

        #expect(described(items) == ["d d", "s d/pipe special", "f d/f"])
    }

    @Test("Takes a row without a kind for what LSTAT says it is")
    func asksWhatARowWithoutAKindIs() throws {
        let source = source {
            $0.addFile("/src/d/f")
            $0.addDirectory("/src/d/e")
            $0.addFile("/src/d/e/g")
            $0.addLink("/src/d/l", to: "/src")
            $0.addSpecial("/src/d/p")
            $0.addFile("/src/d/silent")
            $0.listsWithoutTypes = true
            $0.hidesPermissions = [MemorySource.path("/src/d/silent")]
        }

        let items = try walk(TreeWalk(roots: [(name("d"), .directory)], in: MemorySource.path("/src"), direction: .download), on: source)

        #expect(described(items) == ["d d", "f d/f", "d d/e", "f d/e/g", "s d/l link", "s d/p special", "s d/silent special"])
    }

    // MARK: Names

    @Test("Leaves out .DS_Store and ._ files when uploading, and not when downloading")
    func excludesTheFilesOfTheMac() throws {
        let source = source {
            $0.addFile("/src/d/.DS_Store")
            $0.addFile("/src/d/._photo.jpg")
            $0.addFile("/src/d/.htaccess")
        }
        let roots: [(name: FileName, kind: FileItem.Kind)] = [(name("d"), .directory), (name(".DS_Store"), .file)]

        let up = try walk(TreeWalk(roots: roots, in: MemorySource.path("/src"), direction: .upload), on: source)
        let down = try walk(TreeWalk(roots: [(name("d"), .directory)], in: MemorySource.path("/src"), direction: .download), on: source)

        #expect(described(up) == ["d d", "s d/.DS_Store excluded", "s d/._photo.jpg excluded", "f d/.htaccess", "s .DS_Store excluded"])
        #expect(described(down) == ["d d", "f d/.DS_Store", "f d/._photo.jpg", "f d/.htaccess"])
    }

    @Test("Skips names the app marks as suspicious, both ways, roots included", arguments: [TreeWalk.Direction.download, .upload])
    func skipsSuspiciousNames(direction: TreeWalk.Direction) throws {
        let source = source {
            $0.addFile("/src/d/invoice\u{202E}fdp.exe")
            $0.addFile("/src/d/esc\u{1B}[31m")
            $0.addFile("/src/d/space ")
            $0.addFile("/src/d/plain")
            $0.addFile("/src/e\u{200B}vil")
        }

        let items = try walk(TreeWalk(roots: [(name("d"), .directory), (name("e\u{200B}vil"), .file)], in: MemorySource.path("/src"), direction: direction), on: source)

        #expect(described(items) == [
            "d d", "s d/invoice\u{202E}fdp.exe suspiciousName", "s d/esc\u{1B}[31m suspiciousName",
            "s d/space  suspiciousName", "f d/plain", "s e\u{200B}vil suspiciousName",
        ])
    }

    @Test("Skips, when downloading, names this Mac does not take: not UTF-8, or longer than 255 units of UTF-16")
    func skipsNamesThisMacDoesNotTake() throws {
        let source = MemorySource()
        let folder = MemorySource.path("/src")
        let broken = FileName([0x62, 0x61, 0x64, 0xFF])!
        let long = String(repeating: "a", count: 256)
        let wide = String(repeating: "é", count: 255)
        source.addFile("/src/d/" + long)
        source.addFile("/src/d/" + wide)
        source.addFile("/src/d/ok")

        let items = try walk(TreeWalk(roots: [(name("d"), .directory), (broken, .file)], in: folder, direction: .download), on: source)

        #expect(described(items) == ["d d", "s d/\(long) notAllowedOnMac", "f d/\(wide)", "f d/ok", "s \(String(decoding: broken.bytes, as: UTF8.self)) notAllowedOnMac"])
    }

    // MARK: Depth, failures and memory

    @Test("Walks 64 levels and skips the folders below, going on with the rest")
    func stopsAtTheDeepestLevel() throws {
        let source = source { source in
            var path = "/src"
            for _ in 0..<70 {
                path += "/l"
                source.addFile(path + "/f")
            }
            source.addFile("/src/after")
        }

        let items = try walk(TreeWalk(roots: [(name("l"), .directory), (name("after"), .file)], in: MemorySource.path("/src"), direction: .download), on: source)

        let folders = items.compactMap { if case .folder(let path) = $0 { return path.components.count }; return nil }
        #expect(folders == Array(1...64))
        #expect(items.filter { if case .file = $0 { return true }; return false }.count == 65)
        #expect(items.contains(.skipped(relative(Array(repeating: "l", count: 65).joined(separator: "/")), .tooDeep)))
        #expect(described(items).last == "f after")
        #expect(source.count { if case .openListing(let path) = $0 { return path.bytes.count > "/src".count + 2 * 64 }; return false } == 0)
    }

    @Test("Skips a folder it cannot read, with why, and goes on with the rest")
    func skipsWhatItCannotRead() throws {
        let source = source {
            $0.addFile("/src/locked/inside")
            $0.addFile("/src/open/f")
            $0.unreadable = [MemorySource.path("/src/locked")]
        }

        let items = try walk(TreeWalk(roots: [(name("locked"), .directory), (name("open"), .directory)], in: MemorySource.path("/src"), direction: .download), on: source)

        #expect(items.first == .skipped(relative("locked"), .failed(.browse(.accessDenied))))
        #expect(described(items).dropFirst() == ["d open", "f open/f"])
    }

    @Test("Skips a folder that fails while it is read, closes it, and goes on with the rest")
    func skipsAFolderThatFailsWhileRead() throws {
        let source = source {
            $0.addFile("/src/breaks/inside")
            $0.addFile("/src/open/f")
            $0.failsReading = [MemorySource.path("/src/breaks")]
        }

        let items = try walk(TreeWalk(roots: [(name("breaks"), .directory), (name("open"), .directory)], in: MemorySource.path("/src"), direction: .download), on: source)

        #expect(items == [
            .folder(relative("breaks")), .skipped(relative("breaks"), .failed(.browse(.accessDenied))),
            .folder(relative("open")), .file(relative("open/f"), items.last.flatMap { if case .file(_, let row) = $0 { return row }; return nil }!),
        ])
        #expect(source.openListings == 0)
    }

    @Test("Skips a root that is no longer there")
    func skipsAMissingRoot() throws {
        let source = source { $0.addFile("/src/here") }

        let items = try walk(TreeWalk(roots: [(name("gone"), .file), (name("here"), .file)], in: MemorySource.path("/src"), direction: .upload), on: source)

        #expect(items.first == .skipped(relative("gone"), .failed(.browse(.notFound))))
        #expect(described(items).last == "f here")
    }

    @Test("Throws when the connection is lost, whatever it was doing")
    func throwsWhenTheConnectionIsLost() throws {
        for calls in 0..<6 {
            let source = source {
                $0.addFile("/src/d/e/f")
                $0.failAfter(calls: calls, with: SFTPError.connectionClosed)
            }
            var walk = TreeWalk(roots: [(name("d"), .directory)], in: MemorySource.path("/src"), direction: .download)

            #expect(throws: BrowseFailure.connectionLost) {
                while try walk.next(on: source) != nil {}
            }
        }
    }

    @Test("Never keeps more than one part of a large folder: what it was handed and has not given stays small")
    func keepsOnePartAtATime() throws {
        let source = source { source in
            for index in 0..<100_000 {
                source.addFile("/src/big/f-\(index)")
            }
        }
        var walk = TreeWalk(roots: [(name("big"), .directory)], in: MemorySource.path("/src"), direction: .download)
        var given = 0
        var most = 0

        while let item = try walk.next(on: source) {
            if case .file = item {
                given += 1
            }
            most = max(most, source.rowsHanded - given)
        }

        #expect(given == 100_000)
        #expect(most <= TreeWalk.partSize)
        #expect(source.openListings == 0)
    }

    @Test("Closes every listing it has open when it is given up")
    func closesItsListingsWhenGivenUp() throws {
        let source = source {
            $0.addFile("/src/a/b/c/f")
            $0.addFile("/src/a/b/c/g")
        }
        source.addFile("/src/z")
        var walk = TreeWalk(roots: [(name("a"), .directory), (name("z"), .file)], in: MemorySource.path("/src"), direction: .download)
        for _ in 0..<4 {
            _ = try walk.next(on: source)
        }
        let open = source.openListings

        walk.giveUp(on: source)

        #expect(open == 3)
        #expect(source.openListings == 0)
        #expect(try walk.next(on: source) == nil)
    }

    @Test("Leaves the folder it gave last without giving what is inside it, and closes its listing")
    func leavesAFolder() throws {
        let source = source {
            $0.addFile("/src/a/b/f")
            $0.addFile("/src/a/g")
            $0.addFile("/src/c/h")
        }
        var walk = TreeWalk(roots: [(name("a"), .directory), (name("c"), .directory)], in: MemorySource.path("/src"), direction: .upload)
        var items: [WalkItem] = []

        while let item = try walk.next(on: source) {
            items.append(item)
            if item == .folder(relative("a/b")) || item == .folder(relative("c")) {
                walk.leave(relative(item == .folder(relative("c")) ? "c" : "a/b"), on: source)
                #expect(source.openListings == (item == .folder(relative("c")) ? 0 : 1))
            }
        }

        #expect(Set(described(items)) == ["d a", "d a/b", "f a/g", "d c"])
        #expect(source.openListings == 0)
    }

    @Test("Leaves nothing when asked to leave a folder that is not the one it gave last")
    func leavesOnlyTheLastFolder() throws {
        let source = source {
            $0.addFile("/src/a/b/f")
        }
        var walk = TreeWalk(roots: [(name("a"), .directory)], in: MemorySource.path("/src"), direction: .upload)
        #expect(try walk.next(on: source) == .folder(relative("a")))
        #expect(try walk.next(on: source) == .folder(relative("a/b")))

        walk.leave(relative("a"), on: source)

        #expect(source.openListings == 2)
        #expect(try walk.next(on: source).map { described([$0]) } == ["f a/b/f"])
    }
}
