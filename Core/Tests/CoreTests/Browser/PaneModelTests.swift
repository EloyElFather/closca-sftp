// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Pane model", .timeLimit(.minutes(2)))
@MainActor
struct PaneModelTests {
    private static func path(_ text: String) throws -> FilePath {
        try #require(FilePath(absolute: Array(text.utf8)))
    }

    private static func name(_ text: String) throws -> FileName {
        try #require(FileName(Array(text.utf8)))
    }

    private static func item(_ name: String, mode: UInt32, size: UInt64? = nil) throws -> FileItem {
        FileItem(name: try Self.name(name), attributes: FileAttributes(size: size, permissions: mode))
    }

    private static func directory(_ name: String) throws -> FileItem {
        try item(name, mode: 0o040755)
    }

    private static func file(_ name: String, size: UInt64? = nil) throws -> FileItem {
        try item(name, mode: 0o100644, size: size)
    }

    private static func link(_ name: String) throws -> FileItem {
        try item(name, mode: 0o120777)
    }

    private static func names(_ pane: PaneModel) -> [String] {
        pane.items.map(\.displayName)
    }

    private static func attached(_ source: any DirectorySource & Sendable, at path: FilePath? = nil) async throws -> PaneModel {
        try await parts(source, at: path).pane
    }

    private static func parts(
        _ source: any DirectorySource & Sendable,
        at path: FilePath? = nil
    ) async throws -> (pane: PaneModel, worker: Worker, confined: Confined<any DirectorySource>) {
        let worker = Worker(name: "pane-test")
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)
        await pane.attach(confined, at: path)
        return (pane, worker, confined)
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

    @Test("Lists the home directory when attached without a path")
    func attachesAtHome() async throws {
        let home = try Self.path("/home/u")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a"), try Self.directory("c"), try Self.directory("b")])

        let pane = try await Self.attached(source)

        #expect(pane.path == home)
        #expect(pane.pathText == "/home/u")
        #expect(Self.names(pane) == ["b", "c", "a"])
        #expect(pane.activity == .idle)
        #expect(pane.isAttached)
        #expect(pane.failure == nil)
        #expect(pane.incomplete == nil)
        #expect(source.log == [.home, .list(home)])
    }

    @Test("Stays empty and says why when the home directory cannot be found")
    func failsAtHome() async throws {
        let source = ScriptedSource(home: try Self.path("/h"))
        source.failHome(with: .accessDenied)

        let pane = try await Self.attached(source)

        #expect(pane.path == nil)
        #expect(pane.items.isEmpty)
        #expect(pane.failure == .accessDenied)
        #expect(pane.activity == .idle)
    }

    @Test("Enters a directory or a link to one, at the path it was reached by, and nothing else")
    func enters() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("d"), try Self.file("f"), try Self.link("l"), try Self.link("u")])
        source.set(try Self.path("/h/d"), [try Self.file("in-d")])
        source.set(try Self.path("/h/l"), [try Self.file("in-l")])
        source.setLinkTarget(try Self.path("/h/l"), .success(.directory))
        source.setLinkTarget(try Self.path("/h/u"), .success(.notDirectory))
        let pane = try await Self.attached(source)
        #expect(await Self.eventually { pane.activity == .idle && pane.items.first { $0.displayName == "l" }?.linkTarget == .directory })
        let asked = source.log

        await pane.enter(try Self.name("f"))
        await pane.enter(try Self.name("u"))
        await pane.enter(try Self.name("missing"))

        #expect(pane.path == home)
        #expect(source.log == asked)

        await pane.enter(try Self.name("d"))
        #expect(pane.path == (try Self.path("/h/d")))
        #expect(Self.names(pane) == ["in-d"])

        await pane.back()
        await pane.enter(try Self.name("l"))
        #expect(pane.path == (try Self.path("/h/l")))
        #expect(Self.names(pane) == ["in-l"])
    }

    @Test("Asks where a link leads before entering it, if nobody has asked yet")
    func entersUnresolvedLink() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.link("x"), try Self.link("y"), try Self.link("z")])
        source.set(try Self.path("/h/z"), [try Self.file("in-z")])
        source.setLinkTarget(try Self.path("/h/z"), .success(.directory))
        source.setDelays(link: 0.3)
        let pane = try await Self.attached(source)
        #expect(pane.items.first { $0.displayName == "z" }?.linkTarget == .unresolved)

        await pane.enter(try Self.name("y"))
        #expect(pane.path == home)
        #expect(pane.items.first { $0.displayName == "y" }?.linkTarget == .broken)

        await pane.enter(try Self.name("z"))

        #expect(pane.path == (try Self.path("/h/z")))
        #expect(Self.names(pane) == ["in-z"])
    }

    @Test("Goes up to the parent with the directory it came from selected, and no further than the root")
    func goesUp() async throws {
        let source = ScriptedSource(home: try Self.path("/a/b"))
        source.set(try Self.path("/a/b"), [try Self.file("x")])
        source.set(try Self.path("/a"), [try Self.directory("b"), try Self.directory("c")])
        source.set(.root, [try Self.directory("a")])
        let pane = try await Self.attached(source)

        await pane.goUp()

        #expect(pane.path == (try Self.path("/a")))
        #expect(pane.selection == [try Self.name("b")])

        await pane.goUp()
        let asked = source.log
        await pane.goUp()

        #expect(pane.path == .root)
        #expect(source.log == asked)
    }

    @Test("Goes to a typed path as the source resolves it, and stays put if it cannot")
    func goesToTypedPath() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        source.setResolution("~/x", .success(try Self.path("/h/x")))
        source.set(try Self.path("/h/x"), [try Self.file("in-x")])
        source.setResolution("nope", .failure(.invalidPath))
        let pane = try await Self.attached(source)

        await pane.go(toTyped: "~/x")
        #expect(pane.path == (try Self.path("/h/x")))
        #expect(source.log.contains(.resolve("~/x")))

        await pane.go(toTyped: "nope")
        #expect(pane.failure == .invalidPath)
        #expect(pane.path == (try Self.path("/h/x")))
        #expect(Self.names(pane) == ["in-x"])

        await pane.go(toTyped: "/missing")
        #expect(pane.failure == .notFound)
        #expect(pane.path == (try Self.path("/h/x")))
        #expect(pane.canGoBack)
        await pane.back()
        #expect(pane.path == home)
        #expect(!pane.canGoBack)
    }

    @Test("Keeps a history to go back and forward, which refreshing does not add to")
    func keepsHistory() async throws {
        let home = try Self.path("/a")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("b"), try Self.directory("c")])
        source.set(try Self.path("/a/b"), [])
        source.set(try Self.path("/a/c"), [])
        let pane = try await Self.attached(source)
        #expect(!pane.canGoBack && !pane.canGoForward)

        await pane.enter(try Self.name("b"))
        #expect(pane.canGoBack && !pane.canGoForward)
        await pane.back()
        #expect(pane.path == home)
        #expect(!pane.canGoBack && pane.canGoForward)
        await pane.forward()
        #expect(pane.path == (try Self.path("/a/b")))
        #expect(pane.canGoBack && !pane.canGoForward)

        await pane.back()
        await pane.enter(try Self.name("c"))
        #expect(pane.path == (try Self.path("/a/c")))
        #expect(!pane.canGoForward)

        await pane.refresh()
        await pane.back()
        #expect(pane.path == home)
        #expect(!pane.canGoBack)

        await pane.go(toTyped: "/a")
        #expect(pane.path == home)
        #expect(!pane.canGoBack)
    }

    @Test("Clears the selection when it moves to another directory, even of a name that is there too")
    func clearsSelectionOnMove() async throws {
        let home = try Self.path("/h")
        let same = try Self.name("same")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("d"), try Self.file("same")])
        source.set(try Self.path("/h/d"), [try Self.file("same")])
        let pane = try await Self.attached(source)

        pane.selection = [same]
        await pane.enter(try Self.name("d"))
        #expect(pane.selection.isEmpty)

        pane.selection = [same]
        await pane.refresh()
        #expect(pane.selection == [same])
    }

    @Test("Stays where it was and says why when a directory cannot be opened")
    func staysOnFailure() async throws {
        let home = try Self.path("/a")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("denied"), try Self.directory("ok")])
        source.fail(try Self.path("/a/denied"), with: .accessDenied)
        source.set(try Self.path("/a/ok"), [])
        let pane = try await Self.attached(source)

        await pane.enter(try Self.name("denied"))

        #expect(pane.path == home)
        #expect(Self.names(pane) == ["denied", "ok"])
        #expect(pane.failure == .accessDenied)
        #expect(!pane.canGoBack)
        #expect(pane.activity == .idle)

        await pane.enter(try Self.name("ok"))
        #expect(pane.failure == nil)
        #expect(pane.path == (try Self.path("/a/ok")))
    }

    @Test("Shows the rows it had until the first batch of the next directory, or until an empty one ends")
    func keepsRowsUntilFirstBatch() async throws {
        let home = try Self.path("/a")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("b"), try Self.directory("e")])
        source.set(try Self.path("/a/b"), [try Self.file("x")])
        source.set(try Self.path("/a/e"), [])
        let pane = try await Self.attached(source)
        let inside = try Self.path("/a/b")
        let gate = source.hold(inside, beforeBatch: 0)

        let entering = Task { await pane.enter(try Self.name("b")) }
        #expect(await Self.eventually { source.log.contains(.list(inside)) })
        #expect(pane.path == home)
        #expect(Self.names(pane) == ["b", "e"])
        gate.set(true)
        try await entering.value
        #expect(pane.path == (try Self.path("/a/b")))
        #expect(Self.names(pane) == ["x"])

        await pane.back()
        let emptyPath = try Self.path("/a/e")
        let empty = source.hold(emptyPath, beforeBatch: 0)
        let enteringEmpty = Task { await pane.enter(try Self.name("e")) }
        #expect(await Self.eventually { source.log.contains(.list(emptyPath)) })
        #expect(pane.path == home)
        #expect(Self.names(pane) == ["b", "e"])
        empty.set(true)
        try await enteringEmpty.value
        #expect(pane.path == (try Self.path("/a/e")))
        #expect(pane.items.isEmpty)
    }

    @Test("Shows the rows as they come, sorted, with how many have come")
    func showsRowsAsTheyCome() async throws {
        let home = try Self.path("/a")
        let big = try Self.path("/a/big")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("big")])
        source.set(big, batches: [[try Self.file("f3"), try Self.file("f1")], [try Self.file("f2")]])
        let pane = try await Self.attached(source)
        let gate = source.hold(big, beforeBatch: 1)

        let entering = Task { await pane.enter(try Self.name("big")) }
        #expect(await Self.eventually { pane.items.count == 2 })
        #expect(Self.names(pane) == ["f1", "f3"])
        #expect(pane.path == big)
        #expect(pane.activity == .listing(count: 2))
        gate.set(true)
        try await entering.value

        #expect(Self.names(pane) == ["f1", "f2", "f3"])
        #expect(pane.activity == .idle)
        #expect(pane.incomplete == nil)
    }

    @Test("Keeps what came when stopped, marked as incomplete, and cuts the listing")
    func stops() async throws {
        let home = try Self.path("/a")
        let big = try Self.path("/a/big")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("big")])
        source.set(big, batches: [[try Self.file("f1"), try Self.file("f2"), try Self.link("l")], [try Self.file("f3")]])
        let pane = try await Self.attached(source)
        let gate = source.hold(big, beforeBatch: 1)
        let name = try Self.name("big")

        let entering = Task {
            await pane.enter(name)
            return pane.activity
        }
        #expect(await Self.eventually { pane.items.count == 3 })
        pane.stop()
        gate.set(true)
        let activity = await entering.value

        #expect(Self.names(pane) == ["f1", "f2", "l"])
        #expect(pane.incomplete == .stopped)
        #expect(activity == .idle)
        #expect(pane.activity == .idle)
        #expect(source.log.contains(.cut(big)))
        #expect(source.linkCalls == 0)
        #expect(pane.items.first { $0.displayName == "l" }?.linkTarget == .unresolved)

        let whole = source.hold(home, beforeBatch: 1)
        let goingUp = Task { await pane.goUp() }
        #expect(await Self.eventually { Self.names(pane) == ["big"] })
        #expect(pane.incomplete == nil)
        whole.set(true)
        await goingUp.value
    }

    @Test("Stays where it was when stopped before any row came")
    func stopsBeforeFirstBatch() async throws {
        let home = try Self.path("/a")
        let big = try Self.path("/a/big")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("big")])
        source.set(big, [try Self.file("f1")])
        let pane = try await Self.attached(source)
        let gate = source.hold(big, beforeBatch: 0)

        let entering = Task { await pane.enter(try Self.name("big")) }
        #expect(await Self.eventually { source.log.contains(.list(big)) })
        pane.stop()
        gate.set(true)
        try await entering.value

        #expect(pane.path == home)
        #expect(Self.names(pane) == ["big"])
        #expect(pane.incomplete == nil)
        #expect(pane.failure == nil)
        #expect(pane.activity == .idle)
        #expect(!pane.canGoBack)
    }

    @Test("Lists the directory shown again, without asking the source, for text that is the path as it is shown")
    func refreshesOnShownPath() async throws {
        let odd = try Self.path("/h/a\u{1B}b")
        let shown = try Self.path("/h/a\u{241B}b")
        let source = ScriptedSource(home: odd)
        source.set(odd, [try Self.file("in-odd")])
        source.set(shown, [try Self.file("in-shown")])
        let pane = try await Self.attached(source)
        #expect(pane.pathText == "/h/a\u{241B}b")

        await pane.go(toTyped: pane.pathText)

        #expect(pane.path == odd)
        #expect(Self.names(pane) == ["in-odd"])
        #expect(source.count(of: .list(odd)) == 2)
        #expect(!source.log.contains(.resolve("/h/a\u{241B}b")))
        #expect(!pane.canGoBack)

        await pane.go(toTyped: pane.pathText + "/")
        #expect(source.log.contains(.resolve("/h/a\u{241B}b/")))
    }

    @Test("Sends an empty text to the source when no directory is shown, though the path it shows is empty too")
    func resolvesEmptyTextWithNoDirectory() async throws {
        let found = try Self.path("/found")
        let source = ScriptedSource(home: try Self.path("/h"))
        source.failHome(with: .accessDenied)
        source.setResolution("", .success(found))
        source.set(found, [try Self.file("inside")])
        let pane = try await Self.attached(source)
        #expect(pane.path == nil)
        #expect(pane.pathText == "")

        await pane.go(toTyped: "")

        #expect(source.log.contains(.resolve("")))
        #expect(pane.path == found)
        #expect(Self.names(pane) == ["inside"])
    }

    @Test("Keeps names up to a number of bytes, says there are more, and cuts the listing; exactly that many is whole")
    func limitsNameBytes() async throws {
        let more = try Self.path("/more")
        let exact = try Self.path("/exact")
        let source = ScriptedSource(home: more)
        let first = [try Self.file("aaaa"), try Self.file("bbbb")]
        source.set(more, batches: [first, [try Self.file("cc"), try Self.file("dd"), try Self.file("e")]])
        source.set(exact, batches: [first, [try Self.file("cc")]])
        let worker = Worker(name: "pane-test")
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker, nameBytesLimit: 10)

        await pane.attach(confined, at: nil)

        #expect(Self.names(pane) == ["aaaa", "bbbb", "cc"])
        #expect(pane.incomplete == .nameLimitReached)
        #expect(source.log.contains(.cut(more)))

        await pane.go(toTyped: "/exact")
        #expect(Self.names(pane) == ["aaaa", "bbbb", "cc"])
        #expect(pane.incomplete == nil)
        #expect(!source.log.contains(.cut(exact)))
    }

    @Test("Keeps 16 MiB of names at most in a pane made as the app makes it")
    func limitsNameBytesAsShipped() async throws {
        let home = try Self.path("/long")
        let source = ScriptedSource(home: home)
        // Off the main thread, which every test of the window shares: names this long take a while to make.
        let rows = try await Task.detached {
            let pad = String(repeating: "n", count: FileName.maxLength - 6)
            return try (0..<16_385).map { number in
                let name = try #require(FileName(Array((String(format: "%06d", number) + pad).utf8)))
                return FileItem(name: name, attributes: FileAttributes(permissions: 0o100644))
            }
        }.value
        source.set(home, batches: stride(from: 0, to: rows.count, by: 1_000).map { Array(rows[$0..<min($0 + 1_000, rows.count)]) })
        #expect(PaneModel.nameBytesLimit == 16 * 1_024 * 1_024)

        let pane = try await Self.attached(source)

        #expect(pane.items.count == 16_384)
        #expect(pane.incomplete == .nameLimitReached)
    }

    @Test("Shows 100,000 rows at most, says there are more, and cuts the listing; exactly 100,000 is whole")
    func limitsRows() async throws {
        let rows = try (0..<100_000).map {
            $0 == 0 ? try Self.link("f000000") : try Self.file(String(format: "f%06d", $0))
        }
        let batches = stride(from: 0, to: rows.count, by: 1000).map { Array(rows[$0..<($0 + 1000)]) }
        let more = try Self.path("/more")
        let exact = try Self.path("/exact")
        let source = ScriptedSource(home: more)
        source.set(more, batches: batches.dropLast() + [batches[batches.count - 1] + [try Self.file("g1")]])
        source.set(exact, batches: batches)
        #expect(PaneModel.itemLimit == 100_000)

        let pane = try await Self.attached(source)

        #expect(pane.items.count == 100_000)
        #expect(pane.incomplete == .limitReached)
        #expect(source.log.contains(.cut(more)))
        #expect(!pane.items.contains { $0.displayName == "g1" })
        #expect(await Self.eventually { pane.items.first { $0.displayName == "f000000" }?.linkTarget == .broken })

        await pane.go(toTyped: "/exact")
        #expect(pane.items.count == 100_000)
        #expect(pane.incomplete == nil)
        #expect(!source.log.contains(.cut(exact)))
    }

    @Test("Keeps what came when the listing fails halfway, marked with the failure, and says where its links lead")
    func failsHalfway() async throws {
        let home = try Self.path("/a")
        let source = ScriptedSource(home: home)
        source.set(home, batches: [[try Self.file("x"), try Self.link("l")], [try Self.file("y")]], then: .invalidName)

        let pane = try await Self.attached(source)

        #expect(pane.path == home)
        #expect(Self.names(pane) == ["l", "x", "y"])
        #expect(pane.incomplete == .failed(.invalidName))
        #expect(pane.failure == nil)
        #expect(!pane.isStale)
        #expect(await Self.eventually { pane.activity == .idle })
        #expect(pane.items.first { $0.displayName == "l" }?.linkTarget == .broken)
    }

    @Test("Drops what a navigation that was overtaken brings, and cuts its listing")
    func dropsOvertakenNavigation() async throws {
        let home = try Self.path("/h")
        let first = try Self.path("/h/a")
        let second = try Self.path("/h/b")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("a"), try Self.directory("b")])
        source.set(first, batches: [[try Self.file("a1")], [try Self.file("a2")]])
        source.set(second, [try Self.file("b1")])
        let pane = try await Self.attached(source)
        let beforeAny = source.hold(first, beforeBatch: 0)

        let enteringA = Task { await pane.enter(try Self.name("a")) }
        #expect(await Self.eventually { source.log.contains(.list(first)) })
        let enteringB = Task { await pane.enter(try Self.name("b")) }
        try await Task.sleep(for: .milliseconds(100))
        beforeAny.set(true)
        try await enteringA.value
        try await enteringB.value

        #expect(pane.path == second)
        #expect(Self.names(pane) == ["b1"])
        #expect(source.count(of: .cut(first)) == 1)
        #expect(pane.incomplete == nil)

        let halfway = source.hold(first, beforeBatch: 1)
        let typingA = Task { await pane.go(toTyped: "/h/a") }
        #expect(await Self.eventually { Self.names(pane) == ["a1"] })
        let typingB = Task { await pane.go(toTyped: "/h/b") }
        try await Task.sleep(for: .milliseconds(100))
        halfway.set(true)
        await typingA.value
        await typingB.value

        #expect(pane.path == second)
        #expect(Self.names(pane) == ["b1"])
        #expect(source.count(of: .cut(first)) == 2)
        #expect(pane.incomplete == nil)
        await pane.back()
        #expect(pane.path == first)
        await pane.back()
        #expect(pane.path == second)
        await pane.back()
        #expect(pane.path == home)
        #expect(!pane.canGoBack)
    }

    @Test("Drops the end of a navigation that was overtaken, also of an empty directory that ends later")
    func dropsOvertakenEnd() async throws {
        let home = try Self.path("/h")
        let first = try Self.path("/h/a")
        let second = try Self.path("/h/b")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("a"), try Self.directory("b")])
        source.set(first, [])
        source.set(second, [try Self.file("b1")])
        let pane = try await Self.attached(source)
        let gate = source.hold(first, beforeBatch: 0)
        let a = try Self.name("a")
        let b = try Self.name("b")

        let enteringA = Task { await pane.enter(a) }
        #expect(await Self.eventually { source.log.contains(.list(first)) })
        let enteringB = Task { await pane.enter(b) }
        try await Task.sleep(for: .milliseconds(100))
        gate.set(true)
        await enteringA.value
        await enteringB.value

        #expect(pane.path == second)
        await pane.back()
        #expect(pane.path == home)
        #expect(!pane.canGoBack)
    }

    @Test("Never shows the rows that were on their way when detached, and cuts their listing")
    func dropsRowsOnTheirWay() async throws {
        let home = try Self.path("/h")
        let inside = try Self.path("/h/d")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("d")])
        source.set(inside, batches: [[try Self.file("x")], [try Self.file("y")], [try Self.file("z")]])
        let pane = try await Self.attached(source)
        let first = source.hold(inside, beforeBatch: 0)
        let third = source.hold(inside, beforeBatch: 2)
        let d = try Self.name("d")

        let entering = Task { await pane.enter(d) }
        #expect(await Self.eventually { source.log.contains(.list(inside)) })
        // The main thread waits here, so the rows that the first two batches bring cannot be shown yet.
        first.set(true)
        #expect(source.waitUntilHeld(inside, beforeBatch: 2))
        pane.detach(keepingItems: false)
        third.set(true)
        await entering.value
        try await Task.sleep(for: .milliseconds(300))

        #expect(pane.path == nil)
        #expect(pane.items.isEmpty)
        #expect(pane.activity == .idle)
        #expect(source.log.contains(.cut(inside)))
    }

    @Test("Lists the next directory at once while thousands of links wait to be resolved, and drops them")
    func leavesLinksBehind() async throws {
        let home = try Self.path("/h")
        let links = try Self.path("/h/links")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("links")])
        source.set(links, try (0..<5000).map { try Self.link(String(format: "l%04d", $0)) })
        source.setDelays(link: 0.002)
        let pane = try await Self.attached(source)
        await pane.enter(try Self.name("links"))
        #expect(await Self.eventually { source.linkCalls > 10 })
        guard case .resolvingLinks(let left) = pane.activity else {
            Issue.record("Not resolving links: \(pane.activity)")
            return
        }
        #expect(left <= 5000)

        let before = source.linkCalls
        let goingBack = Task { await pane.back() }
        #expect(await Self.eventually { source.count(of: .list(home)) == 2 })
        // Asked before listing: one round of 0.1 s, a few dozen; not the thousands left, which take ten seconds.
        #expect(source.linkCalls - before < 1_000)
        await goingBack.value
        let asked = source.linkCalls
        try await Task.sleep(for: .milliseconds(300))

        #expect(source.linkCalls == asked)
        #expect(asked < 5000)
        #expect(pane.activity == .idle)
    }

    @Test("Resolves the links after the listing, moves those that lead to a directory up, and takes a refusal as broken")
    func resolvesLinks() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a"), try Self.link("m"), try Self.link("n"), try Self.link("o"), try Self.directory("z")])
        source.setLinkTarget(try Self.path("/h/m"), .success(.directory))
        source.setLinkTarget(try Self.path("/h/n"), .success(.notDirectory))
        source.setLinkTarget(try Self.path("/h/o"), .failure(.refused(message: "no")))

        let pane = try await Self.attached(source)

        #expect(await Self.eventually { pane.activity == .idle })
        #expect(Self.names(pane) == ["m", "z", "a", "n", "o"])
        #expect(pane.items.map(\.linkTarget) == [.directory, nil, nil, .notDirectory, .broken])
        #expect(!pane.isStale)
    }

    @Test("Tells how many links are left while it asks where they lead")
    func countsLinksLeft() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.link("a"), try Self.link("b"), try Self.link("c")])
        source.setDelays(link: 0.2)

        let pane = try await Self.attached(source)

        #expect(pane.activity == .resolvingLinks(left: 3))
        #expect(await Self.eventually { pane.activity == .resolvingLinks(left: 2) })
        #expect(await Self.eventually { pane.activity == .idle })
        #expect(source.linkCalls == 3)
    }

    @Test("Enters a link soon while thousands of others wait to be asked about")
    func entersLinkWhileOthersWait() async throws {
        let home = try Self.path("/h")
        let last = try Self.path("/h/l4999")
        let source = ScriptedSource(home: home)
        source.set(home, try (0..<5000).map { try Self.link(String(format: "l%04d", $0)) })
        source.set(last, [try Self.file("inside")])
        source.setLinkTarget(last, .success(.directory))
        source.setDelays(link: 0.002)
        let pane = try await Self.attached(source)
        #expect(await Self.eventually { source.linkCalls > 10 })

        let before = source.linkCalls
        await pane.enter(try Self.name("l4999"))

        // Asked before entering: one round of 0.1 s, a few dozen; not the thousands left, which take ten seconds.
        #expect(source.linkCalls - before < 1_000)
        #expect(pane.path == last)
        #expect(Self.names(pane) == ["inside"])
    }

    @Test("Stops asking where links lead as soon as it is stopped")
    func stopsAskingAtOnce() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, try (0..<1000).map { try Self.link(String(format: "l%04d", $0)) })
        source.setDelays(link: 0.002)
        let pane = try await Self.attached(source)
        #expect(await Self.eventually { source.linkCalls > 10 })

        pane.stop()
        let asked = source.linkCalls

        #expect(await Self.eventually { pane.activity == .idle })
        #expect(source.linkCalls <= asked + 1)
    }

    @Test("Says the directory is gone when refreshed, and keeps showing what it had")
    func refreshesVanishedDirectory() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a"), try Self.file("b")])
        let pane = try await Self.attached(source)

        source.fail(home, with: .notFound)
        await pane.refresh()

        #expect(pane.failure == .notFound)
        #expect(pane.path == home)
        #expect(Self.names(pane) == ["a", "b"])
    }

    @Test("Hides, shows and sorts without listing again, and keeps the selection of rows still shown")
    func filtersAndSorts() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file(".hidden", size: 3), try Self.file("b", size: 1), try Self.file("a", size: 2)])
        let pane = try await Self.attached(source)
        #expect(Self.names(pane) == ["a", "b"])

        pane.showsHidden = true
        #expect(Self.names(pane) == [".hidden", "a", "b"])
        pane.sort = FileOrder(column: .size, ascending: false)
        #expect(Self.names(pane) == [".hidden", "a", "b"])
        pane.sort = FileOrder(column: .size, ascending: true)
        #expect(Self.names(pane) == ["b", "a", ".hidden"])
        #expect(source.count(of: .list(home)) == 1)

        pane.selection = [try Self.name("a"), try Self.name(".hidden")]
        pane.sort = FileOrder()
        #expect(pane.selection == [try Self.name("a"), try Self.name(".hidden")])
        pane.showsHidden = false
        #expect(pane.selection == [try Self.name("a")])

        pane.selection = [try Self.name("a"), try Self.name("b")]
        source.set(home, [try Self.file("b"), try Self.file("c")])
        await pane.refresh()
        #expect(pane.selection == [try Self.name("b")])
    }

    @Test("Marks the names that look like another once the listing ends")
    func marksLookalikes() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("factura.pdf"), try Self.file("factura\u{200D}.pdf"), try Self.file("otro")])

        let pane = try await Self.attached(source)

        let marked = pane.items.filter { $0.warnings.contains(.looksLikeAnother) }.map(\.name)
        #expect(Set(marked) == [try Self.name("factura.pdf"), try Self.name("factura\u{200D}.pdf")])
    }

    @Test("Keeps what it showed, as stale, when the connection is lost while listing")
    func losesConnectionWhileListing() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        let pane = try await Self.attached(source)

        source.fail(home, with: .connectionLost)
        await pane.refresh()

        #expect(pane.isStale)
        #expect(pane.failure == .connectionLost)
        #expect(Self.names(pane) == ["a"])

        let halfway = ScriptedSource(home: home)
        halfway.set(home, batches: [[try Self.file("a")]], then: .connectionLost)
        let broken = try await Self.attached(halfway)
        #expect(Self.names(broken) == ["a"])
        #expect(broken.incomplete == .failed(.connectionLost))
        #expect(broken.failure == nil)
        #expect(broken.isStale)
    }

    @Test("Keeps the rows of a lost connection stale when attached again at a directory that cannot be opened")
    func keepsStaleRowsOnFailedAttach() async throws {
        let home = try Self.path("/h")
        let gone = try Self.path("/h/gone")
        let first = ScriptedSource(home: home)
        first.set(home, [try Self.directory("gone")])
        first.set(gone, [try Self.file("old")])
        let (pane, worker, _) = try await Self.parts(first)
        await pane.enter(try Self.name("gone"))
        pane.detach(keepingItems: true)
        let second = ScriptedSource(home: home)
        second.fail(gone, with: .notFound)
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = second }

        await pane.attach(confined, at: gone)

        #expect(pane.isAttached)
        #expect(pane.isStale)
        #expect(pane.failure == .notFound)
        #expect(Self.names(pane) == ["old"])
        #expect(pane.path == gone)
    }

    @Test("Says the connection was lost once it is done with the request that found it, and not when it is let go of")
    func saysConnectionLost() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a"), try Self.link("l")])
        source.setLinkTarget(try Self.path("/h/l"), .failure(.connectionLost))
        let (pane, _, _) = try await Self.parts(source)
        var told: [(activity: PaneModel.Activity, isStale: Bool)] = []
        pane.onConnectionLost = { told.append((pane.activity, pane.isStale)) }
        #expect(await Self.eventually { told.count == 1 })

        source.fail(home, with: .connectionLost)
        await pane.refresh()
        #expect(told.count == 2)

        await pane.enter(try Self.name("l"))
        #expect(told.count == 3)

        let halfway = ScriptedSource(home: home)
        halfway.set(home, batches: [[try Self.link("l")]], then: .connectionLost)
        let (broken, _, _) = try await Self.parts(halfway)
        #expect(broken.isStale)
        #expect(halfway.linkCalls == 0)
        let (other, _, _) = try await Self.parts(halfway)
        var halfwayTold: [(activity: PaneModel.Activity, isStale: Bool)] = []
        other.onConnectionLost = { halfwayTold.append((other.activity, other.isStale)) }
        await other.refresh()
        #expect(halfwayTold.count == 1)

        pane.detach(keepingItems: true)
        #expect(told.count == 3)
        #expect(told.allSatisfy { $0.activity == .idle && $0.isStale })
        #expect(halfwayTold.allSatisfy { $0.activity == .idle && $0.isStale })
    }

    @Test("Keeps what it showed, as stale, when the connection is lost while resolving links")
    func losesConnectionWhileResolvingLinks() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.link("l"), try Self.link("m")])
        source.setLinkTarget(try Self.path("/h/l"), .failure(.connectionLost))

        let pane = try await Self.attached(source)

        #expect(await Self.eventually { pane.isStale })
        #expect(await Self.eventually { pane.activity == .idle })
        #expect(Self.names(pane) == ["l", "m"])
        #expect(source.linkCalls == 1)

        let slow = ScriptedSource(home: home)
        slow.set(home, [try Self.link("l"), try Self.link("m"), try Self.link("n")])
        slow.setDelays(link: 0.3)
        let letGo = try await Self.parts(slow)
        let confined = letGo.confined
        try await letGo.worker.run { confined.value = nil }

        #expect(await Self.eventually { letGo.pane.isStale })
        #expect(await Self.eventually { letGo.pane.activity == .idle })
        #expect(slow.linkCalls < 3)
    }

    @Test("Says the connection is lost when entering a link finds it gone, and stays where it was")
    func losesConnectionEnteringLink() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.link("x"), try Self.link("z")])
        source.setDelays(link: 0.3)
        source.setLinkTarget(try Self.path("/h/z"), .failure(.connectionLost))
        let first = try await Self.parts(source)
        first.pane.stop()
        #expect(await Self.eventually { first.pane.activity == .idle })
        #expect(source.count(of: .linkTarget(try Self.path("/h/z"))) == 0)

        await first.pane.enter(try Self.name("z"))

        #expect(first.pane.path == home)
        #expect(first.pane.failure == .connectionLost)
        #expect(first.pane.isStale)
        #expect(Self.names(first.pane) == ["x", "z"])

        let second = try await Self.parts(source)
        second.pane.stop()
        #expect(await Self.eventually { second.pane.activity == .idle })
        let confined = second.confined
        try await second.worker.run { confined.value = nil }

        await second.pane.enter(try Self.name("z"))

        #expect(second.pane.path == home)
        #expect(second.pane.failure == .connectionLost)
        #expect(second.pane.isStale)
    }

    @Test("Keeps what it showed, as stale, when its worker has shut down or its source was let go")
    func losesWorker() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        let attached = try await Self.parts(source)

        attached.worker.shutDown()
        await attached.pane.refresh()

        #expect(attached.pane.path == home)
        #expect(attached.pane.failure == .connectionLost)
        #expect(attached.pane.isStale)
        #expect(attached.pane.activity == .idle)
        #expect(Self.names(attached.pane) == ["a"])

        let other = try await Self.parts(source)
        let confined = other.confined
        try await other.worker.run { confined.value = nil }

        await other.pane.refresh()
        #expect(other.pane.failure == .connectionLost)
        #expect(other.pane.isStale)
        #expect(Self.names(other.pane) == ["a"])

        await other.pane.go(toTyped: "/h/a")
        #expect(other.pane.failure == .connectionLost)

        let fresh = PaneModel(worker: other.worker)
        await fresh.attach(confined, at: nil)
        #expect(fresh.path == nil)
        #expect(fresh.failure == .connectionLost)

        let links = ScriptedSource(home: home)
        links.set(home, [try Self.link("l"), try Self.link("m"), try Self.link("n")])
        links.setDelays(link: 0.3)
        let resolving = try await Self.parts(links)
        resolving.worker.shutDown()
        #expect(await Self.eventually { resolving.pane.isStale })
        #expect(await Self.eventually { resolving.pane.activity == .idle })
        #expect(Self.names(resolving.pane) == ["l", "m", "n"])
    }

    @Test("Drops what entering a link finds when another navigation started meanwhile")
    func dropsOvertakenLinkEntry() async throws {
        let home = try Self.path("/h")
        let inside = try Self.path("/h/d")
        let leading = ScriptedSource(home: home)
        let z = try Self.path("/h/z")
        leading.set(home, [try Self.link("a"), try Self.link("z"), try Self.directory("d")])
        leading.set(z, [try Self.file("in-z")])
        leading.setLinkTarget(z, .success(.directory))
        let failing = ScriptedSource(home: home)
        let w = try Self.path("/h/w")
        failing.set(home, [try Self.link("a"), try Self.link("w"), try Self.directory("d")])
        failing.setLinkTarget(w, .failure(.connectionLost))
        let cases = [(leading, z, try Self.name("z")), (failing, w, try Self.name("w"))]

        for (source, link, name) in cases {
            source.set(inside, [try Self.file("in-d")])
            source.setDelays(link: 0.3)
            let pane = try await Self.attached(source)
            pane.stop()
            #expect(await Self.eventually { pane.activity == .idle })
            let entering = Task { await pane.enter(name) }
            #expect(await Self.eventually { source.count(of: .linkTarget(link)) == 1 })

            await pane.go(toTyped: "/h/d")
            await entering.value

            #expect(pane.path == inside)
            #expect(Self.names(pane) == ["in-d"])
            #expect(pane.failure == nil)
            #expect(!pane.isStale)
        }
    }

    @Test("Starts afresh when attached again: no history, not stale, and nothing from the last source")
    func reattaches() async throws {
        let home = try Self.path("/h")
        let other = try Self.path("/o")
        let first = ScriptedSource(home: home)
        first.set(home, [try Self.directory("d"), try Self.link("l")])
        first.set(try Self.path("/h/d"), [try Self.file("x")])
        first.setLinkTarget(try Self.path("/h/l"), .failure(.connectionLost))
        let slow = ScriptedSource(home: home)
        slow.set(home, [try Self.link("l")])
        slow.setLinkTarget(try Self.path("/h/l"), .failure(.connectionLost))
        slow.setDelays(link: 0.3)
        let second = ScriptedSource(home: other)
        second.set(other, [try Self.file("y")])
        let attached = try await Self.parts(first)
        let worker = attached.worker
        let pane = attached.pane
        let slowConfined = Confined<any DirectorySource>(on: worker)
        let secondConfined = Confined<any DirectorySource>(on: worker)
        try await worker.run {
            slowConfined.value = slow
            secondConfined.value = second
        }
        #expect(await Self.eventually { pane.isStale && pane.activity == .idle })
        await pane.enter(try Self.name("d"))
        #expect(pane.canGoBack)

        await pane.attach(secondConfined, at: nil)

        #expect(pane.path == other)
        #expect(Self.names(pane) == ["y"])
        #expect(!pane.isStale)
        #expect(!pane.canGoBack && !pane.canGoForward)

        await pane.attach(slowConfined, at: nil)
        #expect(await Self.eventually { slow.linkCalls == 1 })
        await pane.attach(secondConfined, at: nil)

        #expect(pane.path == other)
        #expect(!pane.isStale)
        #expect(pane.activity == .idle)
    }

    @Test("Empties itself when detached, or keeps its rows as stale, and drops whatever comes later")
    func detaches() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("b")])
        source.set(try Self.path("/h/b"), [try Self.file("x")])
        let pane = try await Self.attached(source)
        await pane.enter(try Self.name("b"))

        pane.detach(keepingItems: true)
        #expect(pane.isStale)
        #expect(!pane.isAttached)
        #expect(Self.names(pane) == ["x"])
        await pane.refresh()
        #expect(Self.names(pane) == ["x"])

        pane.detach(keepingItems: false)
        #expect(pane.path == nil)
        #expect(pane.items.isEmpty)
        #expect(!pane.canGoBack)
        #expect(!pane.isStale)

        let again = try await Self.attached(source)
        let inside = try Self.path("/h/b")
        let gate = source.hold(inside, beforeBatch: 0)
        let entering = Task { await again.enter(try Self.name("b")) }
        #expect(await Self.eventually { source.count(of: .list(inside)) == 2 })
        again.detach(keepingItems: false)
        gate.set(true)
        try await entering.value
        #expect(again.path == nil)
        #expect(again.items.isEmpty)
        #expect(again.activity == .idle)
    }

    @Test("Puts a row in its place, replacing the one with its name, and only in the directory shown")
    func upsertsRow() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a"), try Self.file("c"), try Self.directory("z")])
        let pane = try await Self.attached(source)

        pane.upsert([try Self.file("b", size: 1)], in: home, selecting: true)
        pane.upsert([try Self.file("a", size: 7)], in: home, selecting: false)
        pane.upsert([try Self.file("x")], in: try Self.path("/elsewhere"), selecting: true)

        #expect(Self.names(pane) == ["z", "a", "b", "c"])
        #expect(pane.items.first { $0.displayName == "a" }?.size == 7)
        #expect(pane.selection == [try Self.name("b")])
    }

    @Test("Marks again the names that look like another when a row comes or goes")
    func remarksLookalikes() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("ab")])
        let pane = try await Self.attached(source)

        pane.upsert([try Self.file("a\u{200D}b")], in: home, selecting: false)

        #expect(pane.items.allSatisfy { $0.warnings.contains(.looksLikeAnother) })

        pane.remove([try Self.name("ab")], in: home)

        #expect(pane.items.count == 1)
        #expect(pane.items.allSatisfy { !$0.warnings.contains(.looksLikeAnother) })
    }

    @Test("Takes rows away and selects the one after the first taken, only in the directory shown")
    func removesRows() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, try ["a", "b", "c", "d"].map { try Self.file($0) })
        let pane = try await Self.attached(source)

        pane.remove([try Self.name("a")], in: try Self.path("/elsewhere"))
        #expect(Self.names(pane) == ["a", "b", "c", "d"])

        pane.remove([try Self.name("b"), try Self.name("c")], in: home)
        #expect(Self.names(pane) == ["a", "d"])
        #expect(pane.selection == [try Self.name("d")])

        pane.remove([try Self.name("d")], in: home)
        #expect(pane.selection == [try Self.name("a")])

        pane.remove([try Self.name("a")], in: home)
        #expect(pane.selection.isEmpty)
    }

    @Test("Copies the shown text of names or paths, one per line in the order of the rows")
    func copiesText() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("d"), try Self.file("a\u{1B}b"), try Self.file("c")])
        let pane = try await Self.attached(source)
        let chosen: Set<FileName> = [try Self.name("d"), try Self.name("a\u{1B}b"), try Self.name("gone")]

        #expect(pane.copyText(of: chosen, asPath: false) == "a\u{241B}b\nd")
        #expect(pane.copyText(of: chosen, asPath: true) == "/h/a\u{241B}b\n/h/d")
    }

    @Test("Gives the paths of names in the order of the rows, without the names it does not show")
    func givesPaths() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("d"), try Self.file("a"), try Self.file(".c")])
        let pane = try await Self.attached(source)
        let chosen: Set<FileName> = [try Self.name("d"), try Self.name("a"), try Self.name(".c"), try Self.name("gone")]

        #expect(pane.paths(of: chosen) == [try Self.path("/h/a"), try Self.path("/h/d")])
    }

    @Test("Keeps the main thread free while a source lists")
    func keepsMainThreadFree() async throws {
        let home = try Self.path("/h")
        let slow = try Self.path("/h/slow")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.directory("slow")])
        source.set(slow, batches: [[try Self.file("a")], [try Self.file("b")]])
        let pane = try await Self.attached(source)
        let gate = source.hold(slow, beforeBatch: 1)
        let progress = Progress()
        // The listing waits for the main thread to let it go on, which it can only while entering does not block it.
        Thread {
            guard source.waitUntilHeld(slow, beforeBatch: 1) else {
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { progress.openedWhileEntering = !progress.entered }
                gate.set(true)
            }
        }.start()

        await pane.enter(try Self.name("slow"))
        progress.entered = true

        #expect(Self.names(pane) == ["a", "b"])
        #expect(progress.openedWhileEntering == true)
    }

    @MainActor
    private final class Progress {
        var entered = false
        var openedWhileEntering: Bool?
    }

    @Test("Browses the directories of this Mac")
    func browsesThisMac() async throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("pane-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        try Data().write(to: made.appendingPathComponent("top.txt"))
        try Data().write(to: made.appendingPathComponent("sub/inner.txt"))
        try FileManager.default.createSymbolicLink(atPath: made.appendingPathComponent("to-sub").path, withDestinationPath: "sub")
        let real = try #require(realpath(made.path, nil))
        let folder = try Self.path(String(cString: real))
        free(real)

        let pane = try await Self.attached(LocalDirectory(), at: folder)
        #expect(await Self.eventually { pane.activity == .idle })
        #expect(Self.names(pane) == ["sub", "to-sub", "top.txt"])

        await pane.enter(try Self.name("to-sub"))
        #expect(Self.names(pane) == ["inner.txt"])
        #expect(pane.path == folder.appending(try Self.name("to-sub")))
        await pane.goUp()
        #expect(pane.selection == [try Self.name("to-sub")])
    }

    @Test(
        "Measures a directory of 100,000 files of this Mac: first row, whole listing and sorting",
        .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil),
        .timeLimit(.minutes(5))
    )
    func measuresLargeDirectory() async throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("pane-measure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: made) }
        for number in 0..<PaneModel.itemLimit {
            let descriptor = open(made.appendingPathComponent("archivo \(number).txt").path, O_CREAT | O_WRONLY, 0o644)
            try #require(descriptor >= 0)
            close(descriptor)
        }
        let real = try #require(realpath(made.path, nil))
        let folder = try Self.path(String(cString: real))
        free(real)
        let worker = Worker(name: "measure")
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = LocalDirectory() }
        let pane = PaneModel(worker: worker)

        let start = Date()
        let listing = Task { await pane.attach(confined, at: folder) }
        while pane.items.isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        let firstRow = Date().timeIntervalSince(start)
        await listing.value
        let whole = Date().timeIntervalSince(start)
        let items = pane.items
        let sortStart = Date()
        _ = FileOrder().sorted(items)
        let byName = Date().timeIntervalSince(sortStart)
        let sizeStart = Date()
        _ = FileOrder(column: .size).sorted(items)
        let bySize = Date().timeIntervalSince(sizeStart)

        print("MEDIDA filas \(items.count); primera fila \(firstRow) s; listado entero \(whole) s; ordenar por nombre \(byName) s; por tamaño \(bySize) s")
        #expect(items.count == PaneModel.itemLimit)
    }

    @Test(
        "Measures a directory whose names fill the 16 MiB a pane keeps: listing, sorting, look-alikes and row changes",
        .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil),
        .timeLimit(.minutes(5))
    )
    func measuresLongNames() async throws {
        let letters = "abcdefghijklmnopqrstuvwxyz0123456789"
        let count = PaneModel.nameBytesLimit / FileName.maxLength
        var generator = SystemRandomNumberGenerator()
        func seconds(_ work: () -> Void) -> TimeInterval {
            let start = Date()
            work()
            return Date().timeIntervalSince(start)
        }

        for (shape, sharedLength) in [("all different", 0), ("same but for their last 24 bytes", FileName.maxLength - 24)] {
            let home = try Self.path("/long")
            let source = ScriptedSource(home: home)
            let shared = String(repeating: "a", count: sharedLength)
            let rows = try (0..<count).map { _ in
                try Self.file(shared + String((sharedLength..<FileName.maxLength).map { _ in letters.randomElement(using: &generator)! }))
            }
            source.set(home, batches: stride(from: 0, to: rows.count, by: 100).map { Array(rows[$0..<min($0 + 100, rows.count)]) })

            let start = Date()
            let pane = try await Self.attached(source)
            let whole = Date().timeIntervalSince(start)
            let items = pane.items
            let shuffled = items.shuffled()
            let byName = seconds { _ = FileOrder().sorted(shuffled) }
            let lookalikes = seconds { _ = FileItem.markingLookalikes(items) }
            let changes = seconds { _ = RowChanges(from: items, to: Array(items.dropFirst(500))) }
            let merge = seconds { _ = FileOrder().merging(Array(items.dropLast(1_000)), with: Array(items.suffix(1_000))) }

            print("MEDIDA nombres largos, \(shape): filas \(items.count); listado entero \(whole) s; ordenar por nombre \(byName) s; nombres parecidos \(lookalikes) s; cambios de filas \(changes) s; mezclar 1000 \(merge) s")
            #expect(items.count == count)
            #expect(pane.incomplete == nil)
        }
    }

    // MARK: Starting at a folder typed

    private static func attachedAtTyped(
        _ source: ScriptedSource,
        _ text: String
    ) async throws -> (pane: PaneModel, worker: Worker, confined: Confined<any DirectorySource>) {
        let worker = Worker(name: "pane-test")
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)
        await pane.attach(confined, atTyped: text)
        return (pane, worker, confined)
    }

    @Test("Lists first the directory a text names, without listing the home directory before, and starts the history there")
    func attachesAtTyped() async throws {
        let home = try Self.path("/h")
        let srv = try Self.path("/srv")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        source.set(srv, [try Self.file("b"), try Self.directory("d")])
        source.set(try Self.path("/srv/d"), [])

        let (pane, worker, confined) = try await Self.attachedAtTyped(source, "/srv")
        defer { worker.shutDown() }

        #expect(pane.path == srv)
        #expect(Self.names(pane) == ["d", "b"])
        #expect(pane.failure == nil)
        #expect(pane.isAttached)
        #expect(!pane.canGoBack)
        #expect(source.log == [.resolve("/srv"), .list(srv)])
        await pane.enter(try Self.name("d"))
        await pane.back()
        #expect(pane.path == srv)
        #expect(!pane.canGoBack)
        #expect(pane.canGoForward)
        await pane.attach(confined, atTyped: "/srv")
        #expect(!pane.canGoForward)
    }

    @Test("Shows the home directory and says why when the text names no directory, or one that cannot be listed")
    func attachesAtHomeInstead() async throws {
        let home = try Self.path("/h")
        let gone = try Self.path("/gone")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.file("a")])
        source.setResolution("bad", .failure(.invalidPath))
        source.fail(gone, with: .notFound)

        let (pane, worker, _) = try await Self.attachedAtTyped(source, "bad")
        #expect(pane.path == home)
        #expect(Self.names(pane) == ["a"])
        #expect(pane.failure == .invalidPath)
        #expect(!pane.canGoBack)
        #expect(source.log == [.resolve("bad"), .home, .list(home)])
        worker.shutDown()

        let listing = try await Self.attachedAtTyped(source, "/gone")
        defer { listing.worker.shutDown() }
        #expect(listing.pane.path == home)
        #expect(listing.pane.failure == .notFound)
        #expect(!listing.pane.canGoBack)
        #expect(Array(source.log.suffix(4)) == [.resolve("/gone"), .list(gone), .home, .list(home)])
    }

    @Test("Keeps the directory named once it shows, even when its listing breaks halfway")
    func keepsTypedDirectoryShown() async throws {
        let home = try Self.path("/h")
        let srv = try Self.path("/srv")
        let source = ScriptedSource(home: home)
        source.set(home, [])
        source.set(srv, batches: [[try Self.file("a")]], then: .accessDenied)

        let (pane, worker, _) = try await Self.attachedAtTyped(source, "/srv")
        defer { worker.shutDown() }

        #expect(pane.path == srv)
        #expect(Self.names(pane) == ["a"])
        #expect(pane.incomplete == .failed(.accessDenied))
        #expect(!source.log.contains(.home))
    }

    @Test("Says why nothing shows when the home directory fails too")
    func failsAtTypedAndHome() async throws {
        let source = ScriptedSource(home: try Self.path("/h"))
        source.setResolution("bad", .failure(.invalidPath))
        source.failHome(with: .accessDenied)

        let (pane, worker, _) = try await Self.attachedAtTyped(source, "bad")
        defer { worker.shutDown() }

        #expect(pane.path == nil)
        #expect(pane.failure == .accessDenied)
    }

    @Test("Lists nothing more once the connection is lost, and says so")
    func attachesAtTypedWithoutConnection() async throws {
        let source = ScriptedSource(home: try Self.path("/h"))
        source.set(try Self.path("/h"), [])
        source.setResolution("x", .failure(.connectionLost))
        let worker = Worker(name: "pane-test")
        defer { worker.shutDown() }
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)
        var lost = 0
        pane.onConnectionLost = { lost += 1 }

        await pane.attach(confined, atTyped: "x")

        #expect(source.log == [.resolve("x")])
        #expect(pane.failure == .connectionLost)
        #expect(pane.isStale)
        #expect(lost == 1)
    }

    @Test("Shows nothing else once the person goes elsewhere or stops before the directory named shows")
    func attachesAtTypedOvertaken() async throws {
        let home = try Self.path("/h")
        let gone = try Self.path("/gone")
        let other = try Self.path("/o")
        let source = ScriptedSource(home: home)
        source.set(home, [])
        source.set(other, [try Self.file("o")])
        source.fail(gone, with: .notFound)
        let gate = source.hold(gone, beforeBatch: 0)
        let worker = Worker(name: "pane-test")
        defer { worker.shutDown() }
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)

        let attaching = Task { await pane.attach(confined, atTyped: "/gone") }
        #expect(await Self.eventually { source.log.contains(.list(gone)) })
        let going = Task { await pane.go(toTyped: "/o") }
        gate.set(true)
        await attaching.value
        await going.value

        #expect(pane.path == other)
        #expect(pane.failure == nil)
        #expect(!source.log.contains(.home))

        source.setResolution("bad", .failure(.invalidPath))
        let homeHeld = source.hold(home, beforeBatch: 0)
        let falling = Task { await pane.attach(confined, atTyped: "bad") }
        #expect(await Self.eventually { source.log.contains(.list(home)) })
        let leaving = Task { await pane.go(toTyped: "/o") }
        homeHeld.set(true)
        await falling.value
        await leaving.value
        #expect(pane.path == other)
        #expect(pane.failure == nil)

        let srv = try Self.path("/srv")
        source.set(srv, [try Self.file("s")])
        let held = source.hold(srv, beforeBatch: 0)
        let stopping = Task { await pane.attach(confined, atTyped: "/srv") }
        #expect(await Self.eventually { source.log.contains(.list(srv)) })
        pane.stop()
        held.set(true)
        await stopping.value

        #expect(pane.path == other)
        #expect(source.count(of: .home) == 1)
    }

    @Test("Leaves the person where they went when the text that names no directory is answered after they left")
    func attachesAtTypedOvertakenBeforeItFails() async throws {
        let home = try Self.path("/h")
        let other = try Self.path("/o")
        let source = ScriptedSource(home: home)
        source.set(home, [])
        source.set(other, [try Self.file("o")])
        source.setResolution("bad", .failure(.invalidPath))
        let worker = Worker(name: "pane-test")
        defer { worker.shutDown() }
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)
        let busy = Latch<Bool>()
        let started = Latch<Bool>()
        let holding = Task {
            try await worker.run {
                started.set(true)
                _ = busy.wait(until: nil)
            }
        }
        #expect(await Self.eventually { started.wait(until: Date()) == true })

        let attaching = Task { await pane.attach(confined, atTyped: "bad") }
        #expect(await Self.eventually { pane.isAttached })
        let going = Task { await pane.go(toTyped: "/o") }
        busy.set(true)
        try await holding.value
        await attaching.value
        await going.value

        #expect(pane.path == other)
        #expect(Self.names(pane) == ["o"])
        #expect(pane.failure == nil)
        #expect(!source.log.contains(.home))
    }

    // MARK: Activating a row

    private static func settled(_ source: MemorySource) async throws -> (pane: PaneModel, worker: Worker, confined: Confined<any DirectorySource>) {
        let parts = try await Self.parts(source, at: try Self.path("/h"))
        #expect(await Self.eventually { parts.pane.activity == .idle })
        return parts
    }

    private static func unresolved(_ source: MemorySource) async throws -> (pane: PaneModel, worker: Worker, confined: Confined<any DirectorySource>) {
        let parts = try await Self.parts(source, at: try Self.path("/h"))
        parts.pane.stop()
        #expect(await Self.eventually { parts.pane.activity == .idle })
        #expect(source.count { call in
            if case .linkTarget = call {
                return true
            }
            return false
        } == 0)
        return parts
    }

    private static func linkTarget(of name: String, in pane: PaneModel) -> FileItem.LinkTarget? {
        pane.items.first { $0.displayName == name }?.linkTarget
    }

    @Test("Enters a folder when activated, and stays in it")
    func activatesFolder() async throws {
        let source = MemorySource()
        source.addFile("/h/d/in-d")
        source.addFile("/h/f")
        let pane = try await Self.settled(source).pane

        #expect(await pane.activate(try Self.name("d")) == .entered)

        #expect(pane.path == (try Self.path("/h/d")))
        #expect(Self.names(pane) == ["in-d"])
        #expect(pane.failure == nil)
    }

    @Test("Enters a folder whose name ends in .app, as any other folder, and never takes it for a file")
    func activatesApplicationFolder() async throws {
        let source = MemorySource()
        source.addDirectory("/h/Mail.app/Contents")
        let pane = try await Self.settled(source).pane

        #expect(await pane.activate(try Self.name("Mail.app")) == .entered)

        #expect(pane.path == (try Self.path("/h/Mail.app")))
        #expect(Self.names(pane) == ["Contents"])
    }

    @Test("Tells the path of a regular file, without moving and without asking the source anything")
    func activatesFile() async throws {
        let source = MemorySource()
        source.addFile("/h/notes.txt")
        source.addDirectory("/h/d")
        let pane = try await Self.settled(source).pane
        let asked = source.log

        #expect(await pane.activate(try Self.name("notes.txt")) == .file(try Self.path("/h/notes.txt")))

        #expect(pane.path == (try Self.path("/h")))
        #expect(source.log == asked)
        #expect(pane.failure == nil)
    }

    @Test("Tells the path of a link to a regular file, which it follows once, without asking again where it leads")
    func activatesLinkToFile() async throws {
        let source = MemorySource()
        source.addFile("/h/target")
        source.addLink("/h/l", to: "/h/target")
        let pane = try await Self.settled(source).pane
        #expect(Self.linkTarget(of: "l", in: pane) == .notDirectory)
        let asked = source.log

        #expect(await pane.activate(try Self.name("l")) == .file(try Self.path("/h/l")))

        #expect(source.log == asked + [.targetAttributes(try Self.path("/h/l"))])
        #expect(pane.path == (try Self.path("/h")))
        #expect(pane.failure == nil)
    }

    @Test("Enters a link to a folder at the path of the link, asking first where it leads if nobody has")
    func activatesLinkToFolder() async throws {
        let home = try Self.path("/h")
        let source = ScriptedSource(home: home)
        source.set(home, [try Self.link("l"), try Self.link("u")])
        source.set(try Self.path("/h/l"), [try Self.file("in-l")])
        source.set(try Self.path("/h/u"), [try Self.file("in-u")])
        source.setLinkTarget(try Self.path("/h/l"), .success(.directory))
        source.setLinkTarget(try Self.path("/h/u"), .success(.directory))
        let pane = try await Self.attached(source)
        pane.stop()
        #expect(await Self.eventually { pane.activity == .idle })
        #expect(source.linkCalls == 0)

        #expect(await pane.activate(try Self.name("u")) == .entered)
        #expect(pane.path == (try Self.path("/h/u")))
        #expect(Self.names(pane) == ["in-u"])
        #expect(source.count(of: .linkTarget(try Self.path("/h/u"))) == 1)

        await pane.back()
        #expect(await Self.eventually { pane.activity == .idle && Self.linkTarget(of: "l", in: pane) == .directory })
        let asked = source.linkCalls

        #expect(await pane.activate(try Self.name("l")) == .entered)
        #expect(pane.path == (try Self.path("/h/l")))
        #expect(Self.names(pane) == ["in-l"])
        #expect(source.linkCalls == asked)
    }

    @Test("Does nothing with a broken link, and does not follow it")
    func activatesBrokenLink() async throws {
        let source = MemorySource()
        source.addLink("/h/b", to: "/h/nowhere")
        let pane = try await Self.settled(source).pane
        #expect(Self.linkTarget(of: "b", in: pane) == .broken)
        let asked = source.log

        #expect(await pane.activate(try Self.name("b")) == .nothing)

        #expect(source.log == asked)
        #expect(pane.path == (try Self.path("/h")))
        #expect(pane.failure == nil)
    }

    @Test("Does nothing with a named pipe, without asking the source anything")
    func activatesSpecialFile() async throws {
        let source = MemorySource()
        source.addSpecial("/h/pipe")
        let pane = try await Self.settled(source).pane
        let asked = source.log

        #expect(await pane.activate(try Self.name("pipe")) == .nothing)

        #expect(source.log == asked)
        #expect(pane.failure == nil)
    }

    @Test("Does nothing with a link to a named pipe, as following it tells")
    func activatesLinkToSpecialFile() async throws {
        let source = MemorySource()
        source.addSpecial("/h/pipe")
        source.addLink("/h/l", to: "/h/pipe")
        let pane = try await Self.settled(source).pane
        #expect(Self.linkTarget(of: "l", in: pane) == .notDirectory)
        let asked = source.log

        #expect(await pane.activate(try Self.name("l")) == .nothing)

        #expect(source.log == asked + [.targetAttributes(try Self.path("/h/l"))])
        #expect(pane.path == (try Self.path("/h")))
        #expect(pane.failure == nil)
    }

    @Test("Does nothing with a row whose kind the source did not say")
    func activatesUnknownKind() async throws {
        let source = MemorySource()
        source.listsWithoutTypes = true
        source.addFile("/h/f")
        let pane = try await Self.settled(source).pane
        let asked = source.log

        #expect(await pane.activate(try Self.name("f")) == .nothing)

        #expect(source.log == asked)
        #expect(pane.failure == nil)
    }

    @Test("Asks where a link leads only once, and keeps the answer in its row")
    func activatesUnresolvedLinkOnce() async throws {
        let source = MemorySource()
        source.addFile("/h/target")
        source.addLink("/h/l", to: "/h/target")
        let pane = try await Self.unresolved(source).pane
        let link = try Self.path("/h/l")

        #expect(await pane.activate(try Self.name("l")) == .file(link))
        #expect(Self.linkTarget(of: "l", in: pane) == .notDirectory)
        #expect(await pane.activate(try Self.name("l")) == .file(link))

        #expect(source.count { $0 == .linkTarget(link) } == 1)
        #expect(source.count { $0 == .targetAttributes(link) } == 2)
    }

    @Test("Says the connection is lost when asking about a link or following it finds it gone, and stays where it was")
    func losesConnectionActivating() async throws {
        let home = try Self.path("/h")
        let asking = MemorySource()
        asking.addFile("/h/target")
        asking.addLink("/h/l", to: "/h/target")
        let first = try await Self.unresolved(asking)
        asking.failAfter(calls: asking.log.count, with: BrowseFailure.connectionLost)

        #expect(await first.pane.activate(try Self.name("l")) == .nothing)
        #expect(asking.log.last == MemorySource.Call.linkTarget(try Self.path("/h/l")))
        #expect(first.pane.path == home)
        #expect(first.pane.failure == .connectionLost)
        #expect(first.pane.isStale)

        let following = MemorySource()
        following.addFile("/h/target")
        following.addLink("/h/l", to: "/h/target")
        let second = try await Self.settled(following)
        following.failAfter(calls: following.log.count, with: BrowseFailure.connectionLost)

        #expect(await second.pane.activate(try Self.name("l")) == .nothing)
        #expect(following.log.last == MemorySource.Call.targetAttributes(try Self.path("/h/l")))
        #expect(second.pane.path == home)
        #expect(second.pane.failure == .connectionLost)
        #expect(second.pane.isStale)

        for resolves in [false, true] {
            let source = MemorySource()
            source.addFile("/h/target")
            source.addLink("/h/l", to: "/h/target")
            let parts = if resolves {
                try await Self.settled(source)
            } else {
                try await Self.unresolved(source)
            }
            let confined = parts.confined
            try await parts.worker.run { confined.value = nil }

            #expect(await parts.pane.activate(try Self.name("l")) == .nothing)
            #expect(parts.pane.failure == .connectionLost)
            #expect(parts.pane.isStale)
        }
    }

    @Test("Says why when the file a link leads to goes away before it is followed")
    func activatesLinkWhoseFileWent() async throws {
        let source = MemorySource()
        source.addFile("/h/target")
        source.addLink("/h/l", to: "/h/target")
        let pane = try await Self.settled(source).pane
        source.takeAway("/h/target")

        #expect(await pane.activate(try Self.name("l")) == .nothing)

        #expect(pane.failure == .notFound)
        #expect(!pane.isStale)
        #expect(pane.path == (try Self.path("/h")))
    }

    @Test("Does nothing with a name no row has")
    func activatesMissingRow() async throws {
        let source = MemorySource()
        source.addFile("/h/f")
        let pane = try await Self.settled(source).pane
        let asked = source.log

        #expect(await pane.activate(try Self.name("gone")) == .nothing)

        #expect(source.log == asked)
        #expect(pane.path == (try Self.path("/h")))
        #expect(pane.failure == nil)
    }

    @Test("Does nothing, and leaves the person where they went, when the pane moves while it asks about a link")
    func dropsOvertakenActivation() async throws {
        let toFolder = try Self.path("/h/l")
        let toFile = try Self.path("/h/m")
        let cases: [(call: MemorySource.Call, row: String, answers: Bool)] = [
            (.linkTarget(toFolder), "l", true),
            (.linkTarget(toFolder), "l", false),
            (.targetAttributes(toFile), "m", true),
            (.targetAttributes(toFile), "m", false),
        ]

        for (call, row, answers) in cases {
            let source = MemorySource()
            source.addDirectory("/h/z")
            source.addLink("/h/l", to: "/h/z")
            source.addFile("/h/target")
            source.addLink("/h/m", to: "/h/target")
            source.addFile("/h/d/in-d")
            let pane = try await Self.unresolved(source).pane
            let gate = source.hold(call)
            let name = try Self.name(row)
            let activating = Task { await pane.activate(name) }
            #expect(await Self.eventually { source.count { $0 == call } == 1 })

            let going = Task { await pane.go(toTyped: "/h/d") }
            gate.set(answers)
            await going.value

            #expect(await activating.value == .nothing)
            #expect(pane.path == (try Self.path("/h/d")))
            #expect(Self.names(pane) == ["in-d"])
            #expect(pane.failure == nil)
            #expect(!pane.isStale)
        }
    }
}
