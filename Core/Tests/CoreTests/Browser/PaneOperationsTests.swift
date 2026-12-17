// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Pane operations", .timeLimit(.minutes(1)))
@MainActor
struct PaneOperationsTests {
    private static func path(_ text: String) -> FilePath {
        MemorySource.path(text)
    }

    private static func name(_ text: String) -> FileName {
        FileName(Array(text.utf8))!
    }

    private static func names(_ pane: PaneModel) -> [String] {
        pane.items.map(\.displayName)
    }

    private static func calls(_ source: MemorySource, _ matches: (MemorySource.Call) -> Bool) -> Int {
        source.count(where: matches)
    }

    private static func setUp(
        _ source: MemorySource,
        at text: String = "/d",
        side: NewName.Side = .remote
    ) async throws -> (pane: PaneModel, operations: PaneOperations, worker: Worker) {
        let worker = Worker(name: "operations-test")
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)
        await pane.attach(confined, at: path(text))
        return (pane, PaneOperations(pane: pane, side: side), worker)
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

    @Test("Renames a row, selects it, and asks the source for the row it made")
    func renames() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/z")
        let parts = try await Self.setUp(source)
        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        let failure = await parts.operations.rename(Self.name("a"), to: "b")

        #expect(failure == nil)
        #expect(Self.names(parts.pane) == ["b", "z"])
        #expect(parts.pane.selection == [Self.name("b")])
        let changes = source.log.filter { if case .list = $0 { return false }; return true }
        #expect(changes == [.rename(Self.path("/d/a"), Self.name("b")), .linkAttributes(Self.path("/d/b"))])
        #expect(lines == [#"Renamed "/d/a" to "b""#])
        #expect(parts.operations.activity == .idle)
    }

    @Test("Asks where a renamed link leads, as for any link")
    func resolvesRenamedLink() async throws {
        let source = MemorySource()
        source.addDirectory("/d/sub")
        source.addLink("/d/l", to: "/d/sub")
        let parts = try await Self.setUp(source)

        #expect(await parts.operations.rename(Self.name("l"), to: "m") == nil)

        #expect(await Self.eventually { parts.pane.items.first { $0.displayName == "m" }?.linkTarget == .directory })
    }

    @Test("Says a row is gone when renaming it finds nothing, and changes no row")
    func renamesWhatIsGone() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        try source.removeFile(Self.path("/d/a"))

        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        let failure = await parts.operations.rename(Self.name("a"), to: "b")

        #expect(failure == .browse(.notFound))
        #expect(Self.names(parts.pane) == ["a"])
        #expect(lines == [#"Could not rename "/d/a" to "b": no such file"#])
    }

    @Test("Sends nothing for the shown text of a name whose characters are shown as symbols")
    func sendsNothingForShownTextOfOddName() async throws {
        let source = MemorySource()
        source.addFile("/d/a\u{1B}b")
        let parts = try await Self.setUp(source)
        let before = source.log.count

        #expect(await parts.operations.rename(Self.name("a\u{1B}b"), to: "a\u{241B}b") == nil)
        #expect(source.log.count == before)
    }

    @Test("Checks a typed name as the side of the pane takes it")
    func checksNameForSide() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let local = try await Self.setUp(source, side: .local)
        let remote = try await Self.setUp(source, side: .remote)
        let long = String(repeating: "a", count: 300)

        #expect(await local.operations.rename(Self.name("a"), to: long) == .invalidName(.tooLong))
        #expect(await remote.operations.rename(Self.name("a"), to: long) == nil)
    }

    @Test("Says the connection is lost when renaming finds it so, and nothing when the pane let go of its source meanwhile")
    func losesConnectionRenaming() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        var lost = 0
        parts.pane.onConnectionLost = { lost += 1 }
        source.failAfter(calls: source.log.count, with: SFTPError.connectionClosed)

        #expect(await parts.operations.rename(Self.name("a"), to: "b") == .browse(.connectionLost))
        #expect(parts.pane.isStale)
        #expect(lost == 1)

        let other = MemorySource()
        other.addFile("/d/a")
        let quiet = try await Self.setUp(other)
        var quietLost = 0
        quiet.pane.onConnectionLost = { quietLost += 1 }
        other.failAfter(calls: other.log.count, with: SFTPError.connectionClosed)
        other.callDelay = 0.3
        let renaming = Task { await quiet.operations.rename(Self.name("a"), to: "b") }
        #expect(await Self.eventually { quiet.operations.isBusy })
        quiet.pane.detach(keepingItems: false)

        #expect(await renaming.value == nil)
        #expect(quietLost == 0)
    }

    @Test("Sends nothing for a name typed as it is shown")
    func sendsNothingForSameName() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        let before = source.log.count

        #expect(await parts.operations.rename(Self.name("a"), to: "a") == nil)
        #expect(await parts.operations.rename(Self.name("a"), to: " a ") == nil)
        #expect(source.log.count == before)
    }

    @Test("Refuses a name that is taken or not valid without asking the source")
    func refusesBadNames() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/.hidden")
        let parts = try await Self.setUp(source)
        let before = source.log.count

        #expect(await parts.operations.rename(Self.name("a"), to: ".hidden") == .alreadyExists)
        #expect(await parts.operations.rename(Self.name("a"), to: "x/y") == .invalidName(.slash))
        #expect(await parts.operations.makeDirectory(named: "a") == .alreadyExists)
        #expect(await parts.operations.makeDirectory(named: "") == .invalidName(.empty))
        #expect(await parts.operations.makeFile(named: "a") == .alreadyExists)
        #expect(await parts.operations.makeFile(named: "..") == .invalidName(.dotOrDotDot))
        #expect(source.log.count == before)
    }

    @Test("Makes a directory in its place, selected, and none where it may not")
    func makesDirectory() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addDirectory("/locked")
        source.readOnly = [Self.path("/locked")]
        let parts = try await Self.setUp(source)

        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        #expect(await parts.operations.makeDirectory(named: "new") == nil)

        #expect(lines == [#"Made the directory "/d/new""#])
        #expect(Self.names(parts.pane) == ["new", "a"])
        #expect(parts.pane.selection == [Self.name("new")])
        #expect(source.exists("/d/new"))

        await parts.pane.go(toTyped: "/locked")
        #expect(await parts.operations.makeDirectory(named: "new") == .browse(.accessDenied))
        #expect(parts.pane.items.isEmpty)
    }

    @Test("Does nothing to rows chosen in a place the pane has left, and says so")
    func actsOnlyWhereRowsWereChosen() async throws {
        let source = MemorySource()
        source.addFile("/d/x", mode: 0o644)
        source.addFile("/d/b/x", mode: 0o644)
        let parts = try await Self.setUp(source)
        let chosenIn = try #require(parts.operations.place)
        let x: Set<FileName> = [Self.name("x")]

        await parts.pane.enter(Self.name("b"))

        #expect(await parts.operations.delete(x, at: chosenIn) == .placeChanged)
        #expect(await parts.operations.setPermissions(PermissionChange(touched: 0o777, values: 0o700), of: x, at: chosenIn) == .placeChanged)
        #expect(await parts.operations.rename(Self.name("x"), to: "y", at: chosenIn) == .placeChanged)
        #expect(await parts.operations.makeDirectory(named: "new", at: chosenIn) == .placeChanged)
        #expect(await parts.operations.makeFile(named: "new", at: chosenIn) == .placeChanged)
        #expect(await parts.operations.moveToTrash(x, at: chosenIn) == .failure(.placeChanged))
        #expect(source.exists("/d/b/x"))
        #expect(source.mode(of: "/d/b/x") == 0o644)
        #expect(!source.log.contains { if case .removeFile = $0 { true } else { false } })
        #expect(!source.log.contains { if case .setPermissions = $0 { true } else { false } })

        // The same directory shown again from another source is another place too.
        await parts.pane.goUp()
        let before = try #require(parts.operations.place)
        let confined = try #require(parts.pane.currentSource)
        parts.pane.detach(keepingItems: true)
        #expect(parts.operations.place == nil)
        await parts.pane.attach(confined, at: Self.path("/d"))
        #expect(await parts.operations.delete(x, at: before) == .placeChanged)
        #expect(source.exists("/d/x"))
        #expect(await parts.operations.delete(x, at: try #require(parts.operations.place)) == nil)
        #expect(!source.exists("/d/x"))
    }

    @Test("Makes a file in its place, selected, and none where it may not")
    func makesFile() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/z")
        source.addDirectory("/locked")
        source.readOnly = [Self.path("/locked")]
        let parts = try await Self.setUp(source)

        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        #expect(await parts.operations.makeFile(named: "new.txt") == nil)

        #expect(lines == [#"Made the file "/d/new.txt""#])
        #expect(Self.names(parts.pane) == ["a", "new.txt", "z"])
        #expect(parts.pane.selection == [Self.name("new.txt")])
        #expect(parts.pane.items.first { $0.name == Self.name("new.txt") }?.kind == .file)
        #expect(source.log.contains(.makeFile(Self.path("/d/new.txt"))))
        #expect(parts.operations.activity == .idle)

        await parts.pane.go(toTyped: "/locked")
        #expect(await parts.operations.makeFile(named: "new") == .browse(.accessDenied))
        #expect(lines.last == #"Could not make the file "/locked/new": permission denied"#)
        #expect(parts.pane.items.isEmpty)
    }

    @Test("Says what it makes, and its name, while it makes it")
    func saysWhatItMakes() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.3

        let directory = Task { await parts.operations.makeDirectory(named: "new") }
        #expect(await Self.eventually { parts.operations.activity == .running(.makeDirectory, done: 0, current: "new") })
        #expect(await directory.value == nil)
        let file = Task { await parts.operations.makeFile(named: "new.txt") }
        #expect(await Self.eventually { parts.operations.activity == .running(.makeFile, done: 0, current: "new.txt") })
        #expect(await file.value == nil)
        #expect(parts.operations.activity == .idle)
    }

    @Test("Deletes a row the listing calls a link as a link, even when LSTAT says directory")
    func deletesLinkRowAsLink() async throws {
        let source = MemorySource()
        source.addFile("/target/kept")
        source.addLink("/d/l", to: "/target")
        let parts = try await Self.setUp(source)
        source.statsLinksAsDirectories = true

        await parts.operations.delete([Self.name("l")])

        #expect(source.exists("/target/kept"))
        #expect(!source.exists("/d/l"))
        #expect(!source.log.contains(.openListing(Self.path("/d/l"))))
    }

    @Test("Deletes rows and selects the one after the first deleted")
    func deletes() async throws {
        let source = MemorySource()
        for name in ["a", "b", "c", "e"] {
            source.addFile("/d/" + name)
        }
        source.addFile("/d/sub/inner")
        let parts = try await Self.setUp(source)

        await parts.operations.delete([Self.name("b"), Self.name("sub")])

        #expect(Self.names(parts.pane) == ["a", "c", "e"])
        #expect(parts.pane.selection == [Self.name("a")])
        #expect(!source.exists("/d/sub"))
        #expect(parts.operations.report == nil)
        #expect(parts.operations.activity == .idle)
    }

    @Test("Selects the row that came after the first deleted one")
    func selectsNextAfterDeleting() async throws {
        let source = MemorySource()
        for name in ["a", "b", "c", "e"] {
            source.addFile("/d/" + name)
        }
        let parts = try await Self.setUp(source)

        await parts.operations.delete([Self.name("b"), Self.name("c")])

        #expect(Self.names(parts.pane) == ["a", "e"])
        #expect(parts.pane.selection == [Self.name("e")])
    }

    @Test("Reports what could not be deleted, and keeps those rows")
    func reportsFailures() async throws {
        let source = MemorySource()
        source.addFile("/d/stuck")
        source.addFile("/d/gone")
        source.undeletable = [Self.path("/d/stuck")]
        let parts = try await Self.setUp(source)

        await parts.operations.delete([Self.name("stuck"), Self.name("gone")])

        #expect(Self.names(parts.pane) == ["stuck"])
        let report = try #require(parts.operations.report)
        #expect(report.kind == .delete)
        #expect(report.done == 1)
        #expect(report.failures == [PaneOperations.FailedItem(name: "/d/stuck", reason: .browse(.accessDenied))])
        #expect(report.failureCount == 1)
        #expect(!report.stopped)
        #expect(!report.lostConnection)

        parts.operations.dismissReport()
        #expect(parts.operations.report == nil)
    }

    @Test("Does one operation at a time, and refuses another meanwhile")
    func doesOneAtATime() async throws {
        let source = MemorySource()
        for index in 0..<200 {
            source.addFile("/d/big/f\(index)")
        }
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.005
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually { parts.operations.isBusy })
        let before = Self.calls(source) { if case .rename = $0 { return true }; return false }

        #expect(await parts.operations.rename(Self.name("a"), to: "b") == nil)
        #expect(Self.calls(source) { if case .rename = $0 { return true }; return false } == before)

        parts.operations.stop()
        await deleting.value
        #expect(!parts.operations.isBusy)
    }

    @Test("Lets the pane navigate while it deletes")
    func letsPaneNavigate() async throws {
        let source = MemorySource()
        for index in 0..<5_000 {
            source.addFile("/d/big/f\(index)")
        }
        source.addFile("/d/other/x")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.002
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually { source.log.contains(.openListing(Self.path("/d/big"))) })
        let before = source.log.count

        let entering = Task { await parts.pane.enter(Self.name("other")) }

        // Counted in calls of the deletion and not in time, which a busy Mac stretches: a round
        // is some fifty calls, and a deletion that kept the worker would make thousands first.
        #expect(await Self.eventually { source.log.contains(.list(Self.path("/d/other"))) })
        let listed = try #require(source.log.firstIndex(of: .list(Self.path("/d/other"))))
        #expect(listed - before < 1_000)
        await entering.value
        parts.operations.stop()
        await deleting.value
        #expect(Self.names(parts.pane) == ["x"])
    }

    @Test("Stops deleting when told, and says how much it did")
    func stops() async throws {
        let source = MemorySource()
        for index in 0..<5_000 {
            source.addFile("/d/big/f\(index)")
        }
        let parts = try await Self.setUp(source)
        // Files go a batch of 64 at a time: slow calls, so that it is still deleting when told to stop.
        source.callDelay = 0.02
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually {
            if case .running(.delete, let done, _) = parts.operations.activity { return done > 10 }
            return false
        })

        parts.operations.stop()
        await deleting.value

        let report = try #require(parts.operations.report)
        #expect(report.stopped)
        #expect(report.done > 10)
        #expect(source.exists("/d/big"))
        #expect(Self.names(parts.pane) == ["big"])
        #expect(source.openListings == 0)
    }

    @Test("Says the connection is lost once, with what it did, and leaves the rows stale")
    func losesConnection() async throws {
        let source = MemorySource()
        for index in 0..<100 {
            source.addFile("/d/big/f\(index)")
        }
        let parts = try await Self.setUp(source)
        var lost = 0
        parts.pane.onConnectionLost = { lost += 1 }
        // The disk of /d, the attributes and the disk of /d/big, its opening, its part and a first batch.
        source.failAfter(calls: source.log.count + 6, with: SFTPError.connectionClosed)

        await parts.operations.delete([Self.name("big")])

        let report = try #require(parts.operations.report)
        #expect(report.lostConnection)
        #expect(report.done > 0)
        #expect(parts.pane.isStale)
        #expect(lost == 1)
    }

    @Test("Ends without a report when the pane lets go of its source meanwhile")
    func endsQuietlyWhenDetached() async throws {
        let source = MemorySource()
        for index in 0..<5_000 {
            source.addFile("/d/big/f\(index)")
        }
        let parts = try await Self.setUp(source)
        var lost = 0
        parts.pane.onConnectionLost = { lost += 1 }
        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }
        // Files go a batch of 256 at a time: slow calls, so that it is still deleting when the pane lets go.
        source.callDelay = 0.05
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually { source.log.contains(.openListing(Self.path("/d/big"))) })

        parts.pane.detach(keepingItems: false)
        await deleting.value

        #expect(parts.operations.report == nil)
        #expect(lines == [#"Delete 1 item in "/d""#])
        #expect(parts.operations.activity == .idle)
        #expect(lost == 0)
        #expect(source.exists("/d/big"))
    }

    @Test("Leaves the rows of another directory alone when the pane moved meanwhile")
    func leavesOtherDirectoryAlone() async throws {
        let source = MemorySource()
        for index in 0..<300 {
            source.addFile("/d/big/f\(index)")
        }
        source.addFile("/d/other/big")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.002
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually { source.log.contains(.openListing(Self.path("/d/big"))) })

        await parts.pane.enter(Self.name("other"))
        await deleting.value

        #expect(!source.exists("/d/big"))
        #expect(parts.pane.path == Self.path("/d/other"))
        #expect(Self.names(parts.pane) == ["big"])
    }

    @Test("Never shows a row twice when a refresh and a rename overlap")
    func neverShowsRowTwice() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/z")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.02

        async let refreshed: Void = parts.pane.refresh()
        async let renamed = parts.operations.rename(Self.name("a"), to: "b")
        _ = await (refreshed, renamed)

        #expect(Self.names(parts.pane) == ["b", "z"])
    }

    @Test("Changes only the bits touched, from the mode the source gives now, and skips what it cannot change")
    func setsPermissions() async throws {
        let source = MemorySource()
        source.addFile("/d/a", mode: 0o644)
        source.addFile("/d/b", mode: 0o664)
        source.addFile("/d/same", mode: 0o644)
        source.addFile("/d/unknown", mode: 0o664)
        source.addLink("/d/link", to: "/d/a")
        source.hidesPermissions = [Self.path("/d/unknown")]
        let parts = try await Self.setUp(source)
        try source.setPermissions(0o666, of: Self.path("/d/a"))
        let names: Set<FileName> = [Self.name("a"), Self.name("b"), Self.name("same"), Self.name("unknown"), Self.name("link")]

        await parts.operations.setPermissions(PermissionChange(touched: 0o022, values: 0), of: names)

        #expect(source.mode(of: "/d/a") == 0o644)
        #expect(source.mode(of: "/d/b") == 0o644)
        #expect(source.mode(of: "/d/unknown") == 0o664)
        #expect(Self.calls(source) { $0 == .setPermissions(0o644, Self.path("/d/same")) } == 0)
        #expect(Self.calls(source) { if case .setPermissions(_, Self.path("/d/link")) = $0 { return true }; return false } == 0)
        let report = try #require(parts.operations.report)
        #expect(report.failures == [
            PaneOperations.FailedItem(name: "/d/link", reason: .isLink),
            PaneOperations.FailedItem(name: "/d/unknown", reason: .kindUnknown),
        ])
        #expect(parts.pane.items.first { $0.displayName == "b" }?.permissions == 0o100644)
        #expect(parts.pane.selection.isEmpty)

        // Not even every bit typed: what the server did not say the kind of could be a link.
        await parts.operations.setPermissions(PermissionChange(touched: 0o7777, values: 0o600), of: [Self.name("unknown")])
        #expect(source.mode(of: "/d/unknown") == 0o664)
        #expect(Self.calls(source) { if case .setPermissions(_, Self.path("/d/unknown")) = $0 { return true }; return false } == 0)
    }

    @Test("Never sets the permissions of a link whose mode comes without its kind")
    func skipsLinkWithoutKind() async throws {
        let source = MemorySource()
        source.addLink("/d/link", to: "/etc/x")
        source.hidesTypes = [Self.path("/d/link")]
        let parts = try await Self.setUp(source)

        await parts.operations.setPermissions(PermissionChange(touched: 0o7777, values: 0o777), of: [Self.name("link")])

        #expect(Self.calls(source) { if case .setPermissions = $0 { return true }; return false } == 0)
        #expect(parts.operations.report?.failures == [PaneOperations.FailedItem(name: "/d/link", reason: .kindUnknown)])
    }

    @Test("Shows the bits it set when the source cannot be asked about the row again")
    func showsBitsWhenNotAskedAgain() async throws {
        let source = MemorySource()
        source.addFile("/d/a", mode: 0o644)
        let parts = try await Self.setUp(source)
        source.failAfter(calls: source.log.count + 2, with: SFTPError.status(code: .failure, message: []))

        await parts.operations.setPermissions(PermissionChange(touched: 0o022, values: 0o022), of: [Self.name("a")])

        #expect(source.mode(of: "/d/a") == 0o666)
        #expect(parts.pane.items.first { $0.displayName == "a" }?.permissions == 0o100666)
    }

    @Test("Changes the permissions of thousands of rows without the cost of one row times all of them")
    func changesManyRowsAtOnce() async throws {
        let source = MemorySource()
        for index in 0..<4_000 {
            source.addFile("/d/f\(index)", mode: 0o644)
        }
        let parts = try await Self.setUp(source)
        let names = Set(parts.pane.items.map(\.name))

        let start = ContinuousClock.now
        await parts.operations.setPermissions(PermissionChange(touched: 0o002, values: 0o002), of: names)

        // One row at a time took over a minute here.
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(source.mode(of: "/d/f3999") == 0o646)
        #expect(parts.pane.items.allSatisfy { $0.permissions == 0o100646 })
    }

    @Test("Leaves a hidden row it made unselected while hidden rows are not shown")
    func leavesHiddenRowUnselected() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        parts.pane.showsHidden = false
        parts.pane.selection = [Self.name("a")]

        #expect(await parts.operations.makeFile(named: ".env") == nil)
        #expect(source.exists("/d/.env"))
        #expect(parts.pane.selection.isEmpty)
        #expect(await parts.operations.rename(Self.name("a"), to: ".a") == nil)
        #expect(parts.pane.selection.isEmpty)

        parts.pane.showsHidden = true
        #expect(Self.names(parts.pane) == [".a", ".env"])
    }

    @Test("Lets the pane navigate while it changes the permissions of many rows")
    func letsPaneNavigateWhileChangingPermissions() async throws {
        let source = MemorySource()
        for index in 0..<3_000 {
            source.addFile("/d/f\(index)", mode: 0o644)
        }
        source.addFile("/d/other/x")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.002
        let names = Set(parts.pane.items.map(\.name).filter { $0 != Self.name("other") })
        let changing = Task { await parts.operations.setPermissions(PermissionChange(touched: 0o002, values: 0o002), of: names) }
        #expect(await Self.eventually { Self.calls(source) { if case .setPermissions = $0 { return true }; return false } > 0 })
        let before = source.log.count

        let entering = Task { await parts.pane.enter(Self.name("other")) }

        // Counted in calls and not in time: changing every row before listing would make thousands.
        #expect(await Self.eventually { source.log.contains(.list(Self.path("/d/other"))) })
        let listed = try #require(source.log.firstIndex(of: .list(Self.path("/d/other"))))
        #expect(listed - before < 1_000)
        await entering.value
        parts.operations.stop()
        await changing.value
    }

    @Test("Says the connection is lost while changing permissions, without counting it as a failure of a row")
    func losesConnectionChangingPermissions() async throws {
        let source = MemorySource()
        for index in 0..<50 {
            source.addFile("/d/f\(index)", mode: 0o644)
        }
        let parts = try await Self.setUp(source)
        var lost = 0
        parts.pane.onConnectionLost = { lost += 1 }
        source.failAfter(calls: source.log.count + 20, with: SFTPError.connectionClosed)

        await parts.operations.setPermissions(PermissionChange(touched: 0o002, values: 0o002), of: Set(parts.pane.items.map(\.name)))

        let report = try #require(parts.operations.report)
        #expect(report.lostConnection)
        #expect(report.failures.isEmpty)
        #expect(report.done > 0)
        #expect(lost == 1)
    }

    @Test("Ends without a report when the pane lets go of its source while changing permissions")
    func endsQuietlyChangingPermissions() async throws {
        let source = MemorySource()
        for index in 0..<2_000 {
            source.addFile("/d/f\(index)", mode: 0o644)
        }
        let parts = try await Self.setUp(source)
        source.callDelay = 0.002
        let names = Set(parts.pane.items.map(\.name))
        let changing = Task { await parts.operations.setPermissions(PermissionChange(touched: 0o002, values: 0o002), of: names) }
        #expect(await Self.eventually { Self.calls(source) { if case .setPermissions = $0 { return true }; return false } > 0 })

        parts.pane.detach(keepingItems: false)
        await changing.value

        #expect(parts.operations.report == nil)
        #expect(Self.calls(source) { if case .setPermissions = $0 { return true }; return false } < 2_000)
    }

    @Test("Reports what could not go to the Trash")
    func reportsTrashFailures() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/b")
        source.hasTrash = true
        source.undeletable = [Self.path("/d/b")]
        let parts = try await Self.setUp(source, side: .local)

        #expect(await parts.operations.moveToTrash([Self.name("a"), Self.name("b")]).isEmpty)

        #expect(Self.names(parts.pane) == ["b"])
        #expect(parts.operations.report?.failures == [PaneOperations.FailedItem(name: "/d/b", reason: .browse(.accessDenied))])
        #expect(parts.operations.report?.kind == .trash)
    }

    @Test("Counts what is no longer there as moved to the Trash, without a failure")
    func trashesWhatIsGone() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/b")
        source.hasTrash = true
        let parts = try await Self.setUp(source, side: .local)
        source.takeAway("/d/b")

        #expect(await parts.operations.moveToTrash([Self.name("a"), Self.name("b")]).isEmpty)

        #expect(Self.names(parts.pane).isEmpty)
        #expect(!source.exists("/d/a"))
        #expect(parts.operations.report == nil)
    }

    @Test("Moves rows to the Trash, and hands back those on a disk without one")
    func movesToTrash() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/b")
        source.hasTrash = true
        source.noTrash = [Self.path("/d/b")]
        let parts = try await Self.setUp(source, side: .local)

        let left = await parts.operations.moveToTrash([Self.name("a"), Self.name("b")])

        #expect(left == [Self.name("b")])
        #expect(Self.names(parts.pane) == ["b"])
        #expect(!source.exists("/d/a"))
        #expect(parts.operations.report == nil)
    }

    @Test("Writes the start, the end and at most 20 failures to the log, with the server's names in quotes")
    func logsDeletion() async throws {
        let source = MemorySource()
        for index in 0..<29 {
            source.addFile(String(format: "/d/x/f%02d", index))
            source.undeletable.insert(Self.path(String(format: "/d/x/f%02d", index)))
        }
        source.addFile("/d/x/bad\nname")
        source.undeletable.insert(Self.path("/d/x/bad\nname"))
        let parts = try await Self.setUp(source)
        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        await parts.operations.delete([Self.name("x")])

        #expect(lines.first == #"Delete 1 item in "/d""#)
        #expect(lines.last == "Deleted 0; 31 failed")
        #expect(lines.count == 23)
        #expect(lines[lines.count - 2] == "…and 11 more failures")
        #expect(lines.contains(#"Could not delete "/d/x/f28": permission denied"#))
        let failureLines = lines.dropFirst().dropLast(2)
        #expect(failureLines.count == 20)
        #expect(failureLines.allSatisfy { $0.hasPrefix(#"Could not delete ""#) })
        #expect(failureLines.contains { $0.contains("bad\u{240A}name") })
        #expect(lines.allSatisfy { !$0.contains("\n") })
    }

    @Test("Tells where a link points, and asks nothing of the source for a file")
    func givesInformation() async throws {
        let source = MemorySource()
        source.addFile("/d/f")
        source.addLink("/d/l", to: "../elsewhere\u{1B}")
        source.addLink("/d/broken", to: "a\nb")
        let parts = try await Self.setUp(source)

        let link = try #require(await parts.operations.info(of: Self.name("l")))
        let file = try #require(await parts.operations.info(of: Self.name("f")))

        #expect(link.linkDestination == "../elsewhere\u{241B}")
        // A line break in the destination shows, so that `a\nb` does not look like `a b`.
        #expect(await parts.operations.info(of: Self.name("broken"))?.linkDestination == "a\u{240A}b")
        #expect(link.pathText == "/d/l")
        #expect(link.item.kind == .link)
        #expect(file.linkDestination == nil)
        #expect(Self.calls(source) { $0 == .linkDestination(Self.path("/d/f")) } == 0)
        #expect(await parts.operations.info(of: Self.name("missing")) == nil)
    }

    @Test("Asks nothing of the source for no names, or for names the pane does not have")
    func asksNothingForNothing() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.hasTrash = true
        let parts = try await Self.setUp(source)
        let before = source.log.count

        await parts.operations.delete([])
        await parts.operations.delete([Self.name("missing")])
        await parts.operations.setPermissions(PermissionChange(touched: 0o7777, values: 0), of: [Self.name("missing")])
        #expect(await parts.operations.moveToTrash([Self.name("missing")]).isEmpty)
        #expect(await parts.operations.rename(Self.name("missing"), to: "b") == nil)

        #expect(source.log.count == before)
        #expect(parts.operations.report == nil)
    }
}
