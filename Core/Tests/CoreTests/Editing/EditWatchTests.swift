// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Dispatch
import Foundation
import Testing
@testable import Core

@Suite("Watching the file of a copy being edited", .timeLimit(.minutes(2)), .onOwnThreads)
struct EditWatchTests {
    static let quiet: UInt64 = 300_000_000
    static let stillSaving: UInt64 = 5_000_000_000
    static let late: UInt64 = 5_000_000_000

    final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var quiets: [UInt64] = []
        private var busies: [UInt64] = []
        private var inside = 0
        private var most = 0
        private var main = false

        var quietTimes: [UInt64] { lock.withLock { quiets } }
        var busyTimes: [UInt64] { lock.withLock { busies } }
        var mostAtOnce: Int { lock.withLock { most } }
        var onMainThread: Bool { lock.withLock { main } }

        func call(busy: Bool, then body: () -> Void = {}) {
            let now = FakeEditor.now()
            lock.withLock {
                if busy {
                    busies.append(now)
                } else {
                    quiets.append(now)
                }
                inside += 1
                most = max(most, inside)
                main = main || Thread.isMainThread
            }
            body()
            lock.withLock { inside -= 1 }
        }
    }

    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false

        func take() -> Bool {
            lock.withLock {
                defer { taken = true }
                return !taken
            }
        }
    }

    final class Instant: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: UInt64 = 0

        var value: UInt64 {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    final class Held: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: EditWatch?

        var watch: EditWatch? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    enum Seen: Equatable {
        case changes([UInt8])
        case same
        case other(Snapshot)
        case failed
    }

    final class Looks: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Seen] = []

        var seen: [Seen] { lock.withLock { stored } }

        func add(_ one: Seen) {
            lock.withLock { stored.append(one) }
        }
    }

    static func copy(_ parent: URL) throws -> EditCopy {
        try EditFixtures.copy(in: try EditFixtures.store(parent))
    }

    static func watch(_ copy: EditCopy, _ heard: Heard, onQuiet: @escaping @Sendable () -> Void = {}) -> EditWatch {
        EditWatch(copy, onQuiet: { heard.call(busy: false, then: onQuiet) }, onBusy: { heard.call(busy: true) })
    }

    static func within(_ seconds: Double = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return condition()
            }
            usleep(5_000)
        }
        return true
    }

    static func settle() {
        usleep(1_000_000)
    }

    static func steady(_ changes: [FakeEditor.Change]) -> Bool {
        changes.allSatisfy { $0.end - $0.start < 50_000_000 }
            && zip(changes, changes.dropFirst()).allSatisfy { $1.start - $0.start < 250_000_000 }
    }

    static func expectOneCall(
        after changes: [FakeEditor.Change], _ calls: [UInt64], sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard let last = changes.last, let told = calls.last else {
            Issue.record("No change or no call", sourceLocation: sourceLocation)
            return
        }
        #expect(told >= last.start + quiet, sourceLocation: sourceLocation)
        #expect(told < last.start + late, sourceLocation: sourceLocation)
        if steady(changes) {
            #expect(calls.count == 1, sourceLocation: sourceLocation)
        }
    }

    static func files(of copy: EditCopy) -> URL {
        EditFixtures.file(of: copy).deletingLastPathComponent()
    }

    static func outgoing(of copy: EditCopy) -> URL {
        EditFixtures.folder(of: copy).appendingPathComponent("outgoing")
    }

    static func identity(_ url: URL) throws -> LocalIdentity {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return LocalIdentity(info)
    }

    static func descriptors(on files: Set<LocalIdentity>) -> Int {
        (0..<getdtablesize()).filter { descriptor in
            var info = stat()
            return fstat(descriptor, &info) == 0 && files.contains(LocalIdentity(info))
        }.count
    }

    static func look(_ copy: EditCopy) -> Seen {
        do {
            let snapshot = try copy.snapshot()
            guard case .taken = snapshot else {
                return .other(snapshot)
            }
            guard try copy.outgoingDiffers() else {
                try copy.removeOutgoing()
                return .same
            }
            return .changes(EditFixtures.bytes(outgoing(of: copy)) ?? [])
        } catch {
            return .failed
        }
    }

    static func watchAndDrop(_ copy: EditCopy, _ heard: Heard, file: LocalIdentity) {
        let watch = Self.watch(copy, heard)
        #expect(descriptors(on: [file]) == 1)
        _ = watch
    }

    @Test("Waits 300 ms of quiet, and says a save goes on after 5 s")
    func values() {
        #expect(EditWatch.quiet == .milliseconds(300))
        #expect(EditWatch.stillSaving == .seconds(5))
    }

    @Test("Tells once, at least 300 ms after an editor writes over the file, and never on the main thread")
    func writtenOver() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }

        let changes = try FakeEditor.inPlace.save(Array("server {}\n".utf8), to: copy.filePath)

        #expect(Self.within { !heard.quietTimes.isEmpty })
        Self.settle()
        Self.expectOneCall(after: changes, heard.quietTimes)
        #expect(heard.busyTimes.isEmpty)
        #expect(!heard.onMainThread)
    }

    @Test("Tells once when an editor puts a new file in the place of the old one, and then sees a write over the new one",
          arguments: [FakeEditor.replacing, .swapping])
    func replaced(editor: FakeEditor) throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }

        let replacing = try editor.save(Array("server { listen 80; }\n".utf8), to: copy.filePath)
        #expect(Self.within { !heard.quietTimes.isEmpty })
        Self.settle()
        let before = heard.quietTimes.count
        let over = try FakeEditor.inPlace.save(Array("server { listen 8080; }\n".utf8), to: copy.filePath)

        #expect(Self.within { heard.quietTimes.count > before })
        Self.settle()
        Self.expectOneCall(after: replacing, Array(heard.quietTimes.prefix(before)))
        Self.expectOneCall(after: over, Array(heard.quietTimes.dropFirst(before)))
        #expect(try copy.snapshot() == .taken(size: 24))
    }

    @Test("Tells the first change of a save at once, before its wait ends, once for all its changes, and again for the next save")
    func tellsTheFirstChange() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let told = QuietsBefore()
        let watch = EditWatch(
            copy, onChange: { told.add(heard.quietTimes.count) },
            onQuiet: { heard.call(busy: false) }, onBusy: { heard.call(busy: true) }
        )
        defer { watch.cancel() }

        try FakeEditor.inPlace.save(Array("server {}\n".utf8), to: copy.filePath)
        #expect(Self.within { !told.counts.isEmpty })
        #expect(Self.within { heard.quietTimes.count == 1 })
        Self.settle()
        #expect(told.counts == [0])
        try FakeEditor.inPlace.save(Array("server { listen 80; }\n".utf8), to: copy.filePath)

        #expect(Self.within { heard.quietTimes.count == 2 })
        Self.settle()
        #expect(told.counts == [0, 1])
        #expect(!heard.onMainThread)
    }

    /// How many quiet calls there had been each time the first change of a save was told.
    final class QuietsBefore: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Int] = []

        var counts: [Int] { lock.withLock { stored } }

        func add(_ count: Int) {
            lock.withLock { stored.append(count) }
        }
    }

    @Test("Tells once for two saves 115 ms apart, as Xcode saved once, and only after the second")
    func savedTwice() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }

        let changes = try FakeEditor.replacingTwice.save(Array("server { listen 8080; }\n".utf8), to: copy.filePath)

        #expect(Self.within { !heard.quietTimes.isEmpty })
        Self.settle()
        Self.expectOneCall(after: changes, heard.quietTimes)
    }

    @Test("Tells twice for two saves a second apart")
    func savedTwiceApart() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }

        let first = try FakeEditor.inPlace.save(Array("one\n".utf8), to: copy.filePath)
        #expect(Self.within { !heard.quietTimes.isEmpty })
        let firstStart = try #require(first.first).start
        let now = FakeEditor.now()
        if now < firstStart + 1_000_000_000 {
            usleep(useconds_t((firstStart + 1_000_000_000 - now) / 1_000))
        }
        let before = heard.quietTimes.count
        let second = try FakeEditor.inPlace.save(Array("two\n".utf8), to: copy.filePath)

        #expect(Self.within { heard.quietTimes.count > before })
        Self.settle()
        let quiets = heard.quietTimes
        Self.expectOneCall(after: first, Array(quiets.prefix(before)))
        Self.expectOneCall(after: second, Array(quiets.dropFirst(before)))
        #expect(quiets.count >= 2)
    }

    @Test("Says once that a save goes on after 5 s of writes without a pause, and tells once when they stop")
    func stillSavingAfterFiveSeconds() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }

        var changes: [FakeEditor.Change] = []
        let start = FakeEditor.now()
        var turn = 0
        while FakeEditor.now() - start < 6_000_000_000 {
            changes += try FakeEditor.inPlace.save(Array("line \(turn)\n".utf8), to: copy.filePath)
            turn += 1
            usleep(100_000)
        }

        #expect(Self.within { !heard.quietTimes.isEmpty })
        Self.settle()
        let first = try #require(changes.first).start
        let busies = heard.busyTimes
        let quiets = heard.quietTimes
        #expect(busies.count <= 1)
        #expect(busies.allSatisfy { $0 >= first + Self.stillSaving })
        Self.expectOneCall(after: changes, quiets)
        if Self.steady(changes) {
            #expect(busies.count == 1)
            #expect(busies.first.map { $0 < quiets[0] } == true)
        }
        #expect(!heard.onMainThread)
    }

    @Test("Tells when an editor saves as another name in file/, and the snapshot still reads only the file of the copy")
    func savedAsAnotherName() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }

        try Data("saved as\n".utf8).write(to: Self.files(of: copy).appendingPathComponent("other.conf"))

        #expect(Self.within { !heard.quietTimes.isEmpty })
        #expect(try copy.snapshot() == .taken(size: 4))
        #expect(EditFixtures.bytes(Self.outgoing(of: copy)) == Array("hola".utf8))
        #expect(try !copy.outgoingDiffers())
    }

    @Test("Tells when the file is taken away and put back 200 ms later, snapshots the new one, and sees a write over it")
    func takenAwayAndPutBack() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }
        let path = EditFixtures.file(of: copy).path

        let start = FakeEditor.now()
        try #require(unlink(path) == 0)
        var changes = [FakeEditor.Change(start: start, end: FakeEditor.now())]
        FakeEditor.sleep(.milliseconds(200))
        changes += try FakeEditor.inPlace.save(Array("new\n".utf8), to: copy.filePath)
        let putBack = try #require(changes.last).start

        #expect(Self.within { heard.quietTimes.contains { $0 >= putBack } })
        Self.settle()
        Self.expectOneCall(after: changes, heard.quietTimes)
        #expect(try copy.snapshot() == .taken(size: 4))
        #expect(EditFixtures.bytes(Self.outgoing(of: copy)) == Array("new\n".utf8))
        let before = heard.quietTimes.count
        try FakeEditor.inPlace.save(Array("newer\n".utf8), to: copy.filePath)
        #expect(Self.within { heard.quietTimes.count > before })
        #expect(try copy.snapshot() == .taken(size: 6))
    }

    @Test("Tells when an editor opens the file to read and changes an extended attribute, and the snapshot is the base")
    func attributeChanged() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }
        let path = EditFixtures.file(of: copy).path

        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        try #require(descriptor >= 0)
        var buffer = [UInt8](repeating: 0, count: 16)
        _ = read(descriptor, &buffer, buffer.count)
        close(descriptor)
        let stamp = [UInt8](repeating: 1, count: 16)
        try #require(setxattr(path, "com.apple.lastuseddate#PS", stamp, stamp.count, 0, XATTR_NOFOLLOW) == 0)

        #expect(Self.within { !heard.quietTimes.isEmpty })
        #expect(try copy.snapshot() == .taken(size: 4))
        #expect(try !copy.outgoingDiffers())
    }

    @Test("Tells nothing after cancel, also of a change it had already heard, and closes what it opened")
    func cancelled() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let folder = try Self.identity(Self.files(of: copy))
        let file = try Self.identity(EditFixtures.file(of: copy))
        #expect(Self.descriptors(on: [folder]) == 1)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        #expect(Self.descriptors(on: [folder]) == 2)
        #expect(Self.descriptors(on: [file]) == 1)

        try FakeEditor.inPlace.save(Array("one\n".utf8), to: copy.filePath)
        #expect(Self.within { !heard.quietTimes.isEmpty })
        let told = heard.quietTimes.count
        try FakeEditor.inPlace.save(Array("two\n".utf8), to: copy.filePath)
        usleep(100_000)
        watch.cancel()
        try FakeEditor.inPlace.save(Array("three\n".utf8), to: copy.filePath)
        Self.settle()

        #expect(heard.quietTimes.count == told)
        #expect(Self.within { Self.descriptors(on: [file]) == 0 && Self.descriptors(on: [folder]) == 1 })
    }

    @Test("Can be cancelled from its own call, and tells nothing after")
    func cancelledFromItsCall() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let file = try Self.identity(EditFixtures.file(of: copy))
        let heard = Heard()
        let held = Held()
        let watch = Self.watch(copy, heard) { held.watch?.cancel() }
        held.watch = watch
        defer { held.watch = nil }

        try FakeEditor.inPlace.save(Array("one\n".utf8), to: copy.filePath)
        #expect(Self.within { !heard.quietTimes.isEmpty })
        try FakeEditor.inPlace.save(Array("two\n".utf8), to: copy.filePath)
        Self.settle()

        #expect(heard.quietTimes.count == 1)
        #expect(Self.within { Self.descriptors(on: [file]) == 0 })
    }

    @Test("Stops and closes what it opened once nobody holds it")
    func dropped() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let folder = try Self.identity(Self.files(of: copy))
        let file = try Self.identity(EditFixtures.file(of: copy))
        let heard = Heard()

        Self.watchAndDrop(copy, heard, file: file)
        #expect(Self.within { Self.descriptors(on: [file]) == 0 && Self.descriptors(on: [folder]) == 1 })
        try FakeEditor.inPlace.save(Array("one\n".utf8), to: copy.filePath)
        Self.settle()

        #expect(heard.quietTimes.isEmpty)
    }

    @Test("Never calls twice at once: a change during a call waits for it to end")
    func oneCallAtATime() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let first = Once()
        let watch = Self.watch(copy, heard) {
            if first.take() {
                entered.signal()
                gate.wait()
            }
        }
        defer { watch.cancel() }
        defer { gate.signal() }

        try FakeEditor.inPlace.save(Array("one\n".utf8), to: copy.filePath)
        #expect(entered.wait(timeout: .now() + 10) == .success)
        try FakeEditor.inPlace.save(Array("two\n".utf8), to: copy.filePath)
        _ = Self.within(2) { heard.quietTimes.count > 1 }
        let released = FakeEditor.now()
        gate.signal()

        #expect(Self.within { heard.quietTimes.count == 2 })
        #expect(heard.mostAtOnce == 1)
        #expect(heard.quietTimes.last.map { $0 >= released } == true)
    }

    @Test("Never opens what a link in the place of the file leads to")
    func linkNotFollowed() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let outside = parent.appendingPathComponent("secret.conf")
        try Data("secret\n".utf8).write(to: outside)
        let file = EditFixtures.file(of: copy)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }

        try Data("saved as\n".utf8).write(to: Self.files(of: copy).appendingPathComponent("other.conf"))
        #expect(Self.within { !heard.quietTimes.isEmpty })

        #expect(Self.descriptors(on: [try Self.identity(outside), try Self.identity(file)]) == 0)
        #expect(try copy.snapshot() == .notRegularFile)
    }

    @Test("Lets go of each file an editor puts another in the place of, and keeps one descriptor on the file of the copy")
    func letsGoOfReplacedFiles() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let file = EditFixtures.file(of: copy)
        var replaced: Set<LocalIdentity> = [try Self.identity(file)]
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }

        for turn in 0..<3 {
            let before = heard.quietTimes.count
            try FakeEditor.replacing.save(Array("turn \(turn)\n".utf8), to: copy.filePath)
            #expect(Self.within { heard.quietTimes.count > before })
            replaced.insert(try Self.identity(file))
        }
        let current = try Self.identity(file)
        replaced.remove(current)

        #expect(Self.within { Self.descriptors(on: replaced) == 0 })
        #expect(Self.descriptors(on: [current]) == 1)
    }

    @Test("Does not wait on a named pipe put in the place of the file")
    func namedPipe() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let path = EditFixtures.file(of: copy).path
        let heard = Heard()
        let watch = Self.watch(copy, heard)
        defer { watch.cancel() }
        defer {
            let writer = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            if writer >= 0 {
                close(writer)
            }
        }

        try #require(unlink(path) == 0)
        try #require(mkfifo(path, 0o600) == 0)
        usleep(100_000)
        try Data("saved as\n".utf8).write(to: Self.files(of: copy).appendingPathComponent("other.conf"))

        #expect(Self.within { !heard.quietTimes.isEmpty })
    }

    @Test("Waits again when the file changed just as the wait ended, before that change was heard")
    func changedAsTheWaitEnded() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let path = copy.filePath
        let heard = Heard()
        let once = Once()
        let late = Instant()
        let watch = EditWatch(
            copy, onQuiet: { heard.call(busy: false) }, onBusy: { heard.call(busy: true) },
            beforeQuiet: {
                if once.take() {
                    late.value = (try? FakeEditor.inPlace.save(Array("late\n".utf8), to: path))?.last?.start ?? 0
                }
            }
        )
        defer { watch.cancel() }

        try FakeEditor.inPlace.save(Array("first\n".utf8), to: path)

        #expect(Self.within { !heard.quietTimes.isEmpty })
        #expect(late.value > 0)
        #expect(heard.quietTimes.first.map { $0 >= late.value + Self.quiet } == true)
        #expect(try copy.snapshot() == .taken(size: 5))
    }

    @Test("Looks once at two saves 115 ms apart, and finds the second")
    func looksAtTheSecondSave() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let looks = Looks()
        let watch = Self.watch(copy, heard) { looks.add(Self.look(copy)) }
        defer { watch.cancel() }
        let bytes = Array("server { listen 8080; }\n".utf8)

        let changes = try FakeEditor.replacingTwice.save(bytes, to: copy.filePath)

        #expect(Self.within { looks.seen.contains(.changes(bytes)) })
        Self.settle()
        #expect(looks.seen.last == .changes(bytes))
        if Self.steady(changes) {
            #expect(looks.seen == [.changes(bytes)])
        }
        #expect(EditFixtures.bytes(Self.outgoing(of: copy)) == bytes)
    }

    @Test("Finds nothing to upload when an editor saves as another name, and keeps no snapshot")
    func looksPastSaveAs() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let looks = Looks()
        let watch = Self.watch(copy, heard) { looks.add(Self.look(copy)) }
        defer { watch.cancel() }

        try Data("saved as\n".utf8).write(to: Self.files(of: copy).appendingPathComponent("other.conf"))

        #expect(Self.within { !looks.seen.isEmpty })
        Self.settle()
        #expect(looks.seen.allSatisfy { $0 == .same })
        #expect(!FileManager.default.fileExists(atPath: Self.outgoing(of: copy).path))
        #expect(EditFixtures.bytes(EditFixtures.folder(of: copy).appendingPathComponent("base")) == Array("hola".utf8))
    }

    @Test("Takes a whole snapshot of a save that stops 100 ms halfway")
    func looksAtAShortPause() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let looks = Looks()
        let watch = Self.watch(copy, heard) { looks.add(Self.look(copy)) }
        defer { watch.cancel() }
        let bytes = Array("location / { return 404; }\n".utf8)

        let changes = try FakeEditor.slowInPlace(pause: .milliseconds(100)).save(bytes, to: copy.filePath)

        #expect(Self.within { looks.seen.contains(.changes(bytes)) })
        Self.settle()
        #expect(looks.seen.last == .changes(bytes))
        if Self.steady(changes) {
            #expect(looks.seen == [.changes(bytes)])
        }
    }

    @Test("May snapshot half of a save that stops 500 ms halfway, never an empty one, and the next look mends it")
    func looksAtALongPause() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try Self.copy(parent)
        let heard = Heard()
        let looks = Looks()
        let watch = Self.watch(copy, heard) { looks.add(Self.look(copy)) }
        defer { watch.cancel() }
        let bytes = Array("location / { return 404; }\n".utf8)
        let half = Array(bytes.prefix(bytes.count / 2))

        try FakeEditor.slowInPlace(pause: .milliseconds(500)).save(bytes, to: copy.filePath)

        #expect(Self.within { looks.seen.contains(.changes(bytes)) })
        Self.settle()
        let seen = looks.seen
        #expect(seen.last == .changes(bytes))
        #expect(seen.allSatisfy { [.changes(half), .changes(bytes), .other(.changedWhileCopying)].contains($0) })
        if seen.count > 1 {
            #expect(seen.first == .changes(half))
        }
    }
}

@Suite(
    "Measures of watching a file being edited",
    .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil),
    .onOwnThreads
)
struct EditWatchMeasureTests {
    @Test("Measures the time from the last change of a save to the call, for each editor", arguments: [
        FakeEditor.inPlace, .replacing, .swapping, .replacingTwice,
    ])
    func fromSaveToCall(editor: FakeEditor) throws {
        var times: [Double] = []
        for _ in 0..<11 {
            let parent = try EditFixtures.parent()
            defer { try? FileManager.default.removeItem(at: parent) }
            let copy = try EditWatchTests.copy(parent)
            let heard = EditWatchTests.Heard()
            let watch = EditWatchTests.watch(copy, heard)
            defer { watch.cancel() }
            let changes = try editor.save(Array("server { listen 8080; }\n".utf8), to: copy.filePath)
            #expect(EditWatchTests.within { !heard.quietTimes.isEmpty })
            let told = try #require(heard.quietTimes.first)
            times.append(Double(told - (try #require(changes.last)).start) / 1e6)
        }
        times.sort()
        print(String(format: "MEASURE EditWatch, \(editor): from the last change to the call, median %.0f ms, max %.0f ms", times[5], times[10]))
    }
}
