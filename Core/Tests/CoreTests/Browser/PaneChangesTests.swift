// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Pane model, when its directory changes", .timeLimit(.minutes(1)))
@MainActor
struct PaneChangesTests {
    private static func path(_ text: String) throws -> FilePath {
        try #require(FilePath(absolute: Array(text.utf8)))
    }

    private static func name(_ text: String) throws -> FileName {
        try #require(FileName(Array(text.utf8)))
    }

    private static func item(_ name: String, mode: UInt32, modified: UInt32 = 1_000, size: UInt64? = nil) throws -> FileItem {
        let times = FileAttributes.Times(accessed: modified, modified: modified)
        return FileItem(name: try Self.name(name), attributes: FileAttributes(size: size, permissions: mode, times: times))
    }

    private static func directory(_ name: String) throws -> FileItem {
        try item(name, mode: 0o040755)
    }

    private static func file(_ name: String) throws -> FileItem {
        try item(name, mode: 0o100644)
    }

    private static func link(_ name: String, modified: UInt32 = 1_000, size: UInt64? = nil) throws -> FileItem {
        try item(name, mode: 0o120777, modified: modified, size: size)
    }

    private static func names(_ pane: PaneModel) -> [String] {
        pane.items.map(\.displayName)
    }

    private static func attached(
        _ source: any DirectorySource & Sendable,
        at path: FilePath? = nil,
        nameBytesLimit: Int = PaneModel.nameBytesLimit
    ) async throws -> PaneModel {
        let worker = Worker(name: "pane-changes-test")
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker, nameBytesLimit: nameBytesLimit)
        await pane.attach(confined, at: path)
        return pane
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

    @Test("Lists its directory again when it changes, and shows nothing new until all the rows have come")
    func listsAgainWhenChanged() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, batches: [[try Self.file("a")], [try Self.file("b")]])
        let pane = try await Self.attached(source)
        #expect(Self.names(pane) == ["a", "b"])
        #expect(source.watched == [home])
        pane.selection = [try Self.name("a"), try Self.name("b")]
        source.set(home, batches: [[try Self.file("a")], [try Self.file("c")]])
        let gate = source.hold(home, beforeBatch: 1)

        source.changed(home)

        #expect(await Self.eventually { source.count(of: .list(home)) == 2 })
        #expect(source.waitUntilHeld(home, beforeBatch: 1))
        #expect(Self.names(pane) == ["a", "b"])
        #expect(pane.activity == .idle)
        gate.set(true)
        #expect(await Self.eventually { Self.names(pane) == ["a", "c"] })
        #expect(pane.selection == [try Self.name("a")])
        #expect(pane.path == home)
        #expect(!pane.canGoBack)
        #expect(pane.failure == nil)
        #expect(source.watched == [home])
    }

    @Test("Lists once for changes that come close together")
    func listsOnceForManyChanges() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        let pane = try await Self.attached(source)
        source.set(home, [try Self.file("a"), try Self.file("b")])

        for _ in 0..<50 {
            source.changed(home)
        }

        #expect(await Self.eventually { Self.names(pane) == ["a", "b"] })
        try await Task.sleep(for: .seconds(1))
        #expect(source.count(of: .list(home)) == 2)
    }

    @Test("Lists again once a navigation that a change came during is over, and not before")
    func waitsForNavigation() async throws {
        let home = try Self.path("/h")
        let inside = try Self.path("/h/d")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("d")])
        source.set(inside, [try Self.file("x")])
        let pane = try await Self.attached(source)
        let gate = source.hold(inside, beforeBatch: 1)
        let entering = Task { await pane.enter(try Self.name("d")) }
        #expect(await Self.eventually { source.count(of: .list(inside)) == 1 && source.watched.contains(inside) })

        source.changed(inside)
        try await Task.sleep(for: .seconds(1))

        #expect(source.count(of: .list(inside)) == 1)
        gate.set(true)
        _ = try await entering.value
        #expect(await Self.eventually { source.count(of: .list(inside)) == 2 })
        #expect(pane.path == inside)
        #expect(Self.names(pane) == ["x"])
    }

    @Test("Watches only the directory it shows, and nothing once it lets go of its source")
    func watchesWhatItShows() async throws {
        let home = try Self.path("/h")
        let inside = try Self.path("/h/d")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("d")])
        source.set(inside, [try Self.file("x")])
        source.fail(try Self.path("/h/gone"), with: .notFound)
        let pane = try await Self.attached(source)
        #expect(source.watched == [home])

        await pane.go(toTyped: "/h/gone")
        #expect(pane.failure == .notFound)
        #expect(source.watched == [home])
        await pane.enter(try Self.name("d"))
        #expect(source.watched == [inside])
        source.changed(home)
        try await Task.sleep(for: .seconds(1))
        #expect(source.count(of: .list(home)) == 1)

        pane.detach(keepingItems: false)
        #expect(source.watched.isEmpty)
    }

    @Test("Keeps the rows it shows and says why when a change finds its directory gone")
    func saysDirectoryIsGone() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        let pane = try await Self.attached(source)
        source.fail(home, with: .notFound)

        source.changed(home)

        #expect(await Self.eventually { pane.failure == .notFound })
        #expect(Self.names(pane) == ["a"])
        #expect(pane.path == home)
    }

    @Test("Keeps where a link leads when the link has not changed, and asks again about one that has")
    func keepsLinkTargets() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [
            try Self.link("kept"), try Self.link("remade"), try Self.link("resized", size: 4), try Self.link("turned"), try Self.file("f"),
        ])
        for name in ["kept", "remade", "resized", "turned"] {
            source.setLinkTarget(try Self.path("/h/" + name), .success(.directory))
        }
        let pane = try await Self.attached(source)
        #expect(await Self.eventually {
            pane.activity == .idle && source.linkCalls == 4 && Self.names(pane) == ["kept", "remade", "resized", "turned", "f"]
        })
        source.set(home, [
            try Self.link("kept"), try Self.link("remade", modified: 2_000), try Self.link("resized", size: 9),
            try Self.file("turned"), try Self.file("f"), try Self.file("g"),
        ])
        source.setLinkTarget(try Self.path("/h/remade"), .success(.notDirectory))
        source.setLinkTarget(try Self.path("/h/resized"), .success(.notDirectory))

        source.changed(home)

        #expect(await Self.eventually { Self.names(pane).contains("g") })
        #expect(pane.items.first { $0.displayName == "kept" }?.linkTarget == .directory)
        #expect(Self.names(pane).first == "kept")
        let turned = try #require(pane.items.first { $0.displayName == "turned" })
        #expect(turned.kind == .file)
        #expect(turned.linkTarget == nil)
        #expect(!turned.opensAsDirectory)
        #expect(await Self.eventually {
            pane.activity == .idle && pane.items.first { $0.displayName == "resized" }?.linkTarget == .notDirectory
        })
        #expect(pane.items.first { $0.displayName == "remade" }?.linkTarget == .notDirectory)
        #expect(source.count(of: .linkTarget(try Self.path("/h/kept"))) == 1)
        #expect(source.count(of: .linkTarget(try Self.path("/h/remade"))) == 2)
        #expect(source.count(of: .linkTarget(try Self.path("/h/resized"))) == 2)
    }

    @Test("Keeps the rows it shows when stopped while it lists them again")
    func stopsReload() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        let pane = try await Self.attached(source)
        source.set(home, batches: [[try Self.file("b")], [try Self.file("c")]])
        let gate = source.hold(home, beforeBatch: 1)

        let reloading = Task { await pane.reload() }
        #expect(await Self.eventually { source.count(of: .list(home)) == 2 })
        #expect(source.waitUntilHeld(home, beforeBatch: 1))
        pane.stop()
        gate.set(true)
        await reloading.value

        #expect(Self.names(pane) == ["a"])
        #expect(pane.incomplete == nil)
        #expect(pane.failure == nil)
    }

    @Test("Says what listing again leaves out, and that it leaves nothing out once all fits")
    func marksWhatReloadLeavesOut() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        let pane = try await Self.attached(source, nameBytesLimit: 4)
        #expect(pane.incomplete == nil)
        source.set(home, [try Self.file("aa"), try Self.file("bbb")])

        source.changed(home)

        #expect(await Self.eventually { pane.incomplete == .nameLimitReached })
        #expect(Self.names(pane) == ["aa"])
        source.set(home, [try Self.file("a"), try Self.file("b")])
        source.changed(home)
        #expect(await Self.eventually { Self.names(pane) == ["a", "b"] })
        #expect(pane.incomplete == nil)
    }

    @Test("Waits after listing again because of a change as long as that listing took, before the next")
    func waitsAsLongAsListingTook() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        let pane = try await Self.attached(source)
        source.setDelays(batch: 1)

        // Changes keep coming until two listings again have started: a busy machine may take a while to get there.
        let until = Date().addingTimeInterval(30)
        while source.listingSpans(of: home).count < 3, Date() < until {
            source.changed(home)
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(await Self.eventually { source.listingSpans(of: home).count == source.count(of: .list(home)) })
        let reloads = Array(source.listingSpans(of: home).dropFirst())
        #expect(reloads.count >= 2)
        for (before, after) in zip(reloads, reloads.dropFirst()) {
            #expect(after.start.timeIntervalSince(before.end) >= 0.8)
        }
        #expect(pane.path == home)
    }

    @Test("Asks once where a link leads when a change comes while it asks")
    func waitsForLinks() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("f")])
        let pane = try await Self.attached(source)
        let links = ["l1", "l2", "l3"]
        source.set(home, try links.map { try Self.link($0) } + [try Self.file("f")])
        for name in links {
            source.setLinkTarget(try Self.path("/h/" + name), .success(.directory))
        }
        source.setDelays(link: 1)

        source.changed(home)
        #expect(await Self.eventually { pane.items.count == 4 })
        source.changed(home)

        #expect(await Self.eventually { pane.activity == .idle && source.count(of: .list(home)) == 3 })
        #expect(pane.items.filter { $0.linkTarget == .directory }.count == 3)
        for name in links {
            #expect(source.count(of: .linkTarget(try Self.path("/h/" + name))) == 1)
        }
    }

    @Test("Says it asks where links lead as soon as it has listed again")
    func saysItAsksAfterReload() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("f")])
        let pane = try await Self.attached(source)
        source.set(home, [try Self.link("l1"), try Self.link("l2"), try Self.file("f")])

        await pane.reload()

        #expect(pane.activity == .resolvingLinks(left: 2))
        #expect(await Self.eventually { pane.activity == .idle })
    }

    @Test("Marks again the names that look like another when it lists again")
    func marksLookalikesAgain() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("factura.pdf")])
        let pane = try await Self.attached(source)
        source.set(home, [try Self.file("factura.pdf"), try Self.file("factura\u{200D}.pdf")])

        source.changed(home)

        #expect(await Self.eventually { pane.items.count == 2 })
        #expect(pane.items.allSatisfy { $0.warnings.contains(.looksLikeAnother) })
    }

    @Test("Says it is idle once it has listed again, also when that overtook a navigation")
    func idleAfterOvertaking() async throws {
        let home = try Self.path("/h")
        let inside = try Self.path("/h/d")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("d")])
        source.set(inside, [try Self.file("x")])
        let pane = try await Self.attached(source)
        let gate = source.hold(inside, beforeBatch: 1)
        let entering = Task { await pane.enter(try Self.name("d")) }
        #expect(await Self.eventually { pane.path == inside })

        let reloading = Task { await pane.reload() }
        #expect(await Self.eventually { source.count(of: .list(inside)) == 1 })
        gate.set(true)
        await reloading.value
        _ = try await entering.value

        #expect(source.count(of: .list(inside)) == 2)
        #expect(pane.activity == .idle)
        #expect(Self.names(pane) == ["x"])
    }

    @Test("Drops what listing again brings once the source was let go of")
    func dropsReloadAfterDetach() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        let pane = try await Self.attached(source)
        source.set(home, batches: [[try Self.file("b")]])
        let gate = source.hold(home, beforeBatch: 1)
        let reloading = Task { await pane.reload() }
        #expect(await Self.eventually { source.count(of: .list(home)) == 2 })
        #expect(source.waitUntilHeld(home, beforeBatch: 1))

        pane.detach(keepingItems: false)
        gate.set(true)
        await reloading.value

        #expect(pane.items.isEmpty)
        #expect(pane.path == nil)
        #expect(source.watched.isEmpty)
    }

    @Test("Lists again quietly when asked to, showing nothing new until all the rows have come")
    func reloadsQuietly() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        let pane = try await Self.attached(source)
        source.set(home, batches: [[try Self.file("b")], [try Self.file("c")]])
        let gate = source.hold(home, beforeBatch: 1)

        let reloading = Task { await pane.reload() }

        #expect(await Self.eventually { source.count(of: .list(home)) == 2 })
        #expect(source.waitUntilHeld(home, beforeBatch: 1))
        #expect(Self.names(pane) == ["a"])
        gate.set(true)
        await reloading.value
        #expect(Self.names(pane) == ["b", "c"])
    }

    @Test("Follows the directory of this Mac put in place of the one it showed")
    func followsReplacedDirectory() async throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("pane-changes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: made) }
        let real = try #require(made.path.withCString { realpath($0, nil) })
        defer { free(real) }
        let parent = URL(fileURLWithPath: String(cString: real))
        let shown = parent.appendingPathComponent("shown")
        try FileManager.default.createDirectory(at: shown, withIntermediateDirectories: false)
        try Data().write(to: shown.appendingPathComponent("old.txt"))
        let pane = try await Self.attached(LocalDirectory(), at: try Self.path(shown.path))
        #expect(Self.names(pane) == ["old.txt"])

        try FileManager.default.moveItem(at: shown, to: parent.appendingPathComponent("before"))
        try FileManager.default.createDirectory(at: shown, withIntermediateDirectories: false)
        #expect(await Self.eventually { pane.items.isEmpty })
        try Data().write(to: shown.appendingPathComponent("new.txt"))

        #expect(await Self.eventually { Self.names(pane) == ["new.txt"] })
    }

    @Test("Shows the files another program makes in, or takes from, the directory of this Mac it shows")
    func followsThisMac() async throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("pane-changes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: made) }
        let real = try #require(made.path.withCString { realpath($0, nil) })
        defer { free(real) }
        let directory = String(cString: real)
        let pane = try await Self.attached(LocalDirectory(), at: try Self.path(directory))
        #expect(pane.items.isEmpty)

        try Data("hola".utf8).write(to: URL(fileURLWithPath: directory).appendingPathComponent("nuevo.txt"))
        #expect(await Self.eventually { Self.names(pane) == ["nuevo.txt"] })
        try FileManager.default.removeItem(at: URL(fileURLWithPath: directory).appendingPathComponent("nuevo.txt"))
        #expect(await Self.eventually { pane.items.isEmpty })
    }
}
