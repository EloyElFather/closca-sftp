// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import os

/// The copies of a window between this Mac and the server, one item after another, each with many files at once.
@MainActor
@Observable
public final class TransferQueue {
    public typealias ID = Int

    /// Which way an item copies.
    public enum Direction: Sendable {
        case download, upload
    }

    /// What is known of a file: its size and the date it last changed.
    public struct FileFacts: Equatable, Sendable {
        public let size: UInt64?
        public let modified: Date?
    }

    /// A file of the copy that is already at the destination, which the person decides about.
    public struct Conflict: Equatable, Sendable {
        /// Its name, as it is shown.
        public let name: String
        /// The folder of the destination it is in, as it is shown.
        public let folder: String
        public let existing: FileFacts
        public let incoming: FileFacts
        /// Whether a partial file of ours is there to go on from.
        public let canContinue: Bool

        /// Tells whether both files have the size and the date that replacing if changed looks at, so that it would leave this one.
        public var looksSame: Bool {
            existing == incoming
        }
    }

    /// What the person decides about a file that is already at the destination.
    public enum Decision: Equatable, Sendable {
        case replace
        /// Replaces it only if its size or its date is not that of the new one.
        case replaceIfChanged
        case skip
        /// Replaces it, going on from the partial file of ours.
        case continueCopy
        /// Stops the whole item; what was copied stays.
        case cancel
    }

    /// How far an item has gone.
    public struct Progress: Equatable, Sendable {
        /// The bytes the destination confirmed: written on this Mac, or answered OK by the server.
        public var confirmedBytes: UInt64 = 0
        /// The bytes of the files known so far that are being copied.
        public var knownBytes: UInt64 = 0
        /// The files that ended: copied, skipped or failed.
        public var filesDone = 0
        /// The files the walk has found so far.
        public var filesKnown = 0
        /// Whether the walk has found every file, so that the totals are final.
        public var walkFinished = false
        /// The bytes confirmed per second in the last seconds, once there is something to tell.
        public var bytesPerSecond: Double?
        /// The seconds left, once the totals are known and there is a speed.
        public var secondsLeft: Double?
        /// The files of everything chosen, counted ahead of the walk that decides them; `nil` until the count ends.
        public var countedFiles: Int?
        /// The bytes of everything chosen, counted ahead of the walk that decides them; `nil` until the count ends.
        public var countedBytes: UInt64?
        /// The bytes of the files that ended without being copied: skipped, left as they were, or failed.
        public var passedBytes: UInt64 = 0

        /// The bytes dealt with: confirmed, and those of the files that ended without being copied.
        public var doneBytes: UInt64 {
            confirmedBytes.addingClamped(passedBytes)
        }

        /// The files of everything chosen: those the walk found once it ended, which is exact, or else those counted ahead.
        public var totalFiles: Int? {
            walkFinished ? filesKnown : countedFiles
        }

        /// The bytes of everything chosen: those the walk found once it ended, which is exact, or else those counted ahead.
        public var totalBytes: UInt64? {
            walkFinished ? knownBytes.addingClamped(passedBytes) : countedBytes
        }

        /// How much is done, from 0 to 1, once the totals are known: by bytes, or by files when there are no bytes.
        public var fraction: Double? {
            guard let totalBytes, let totalFiles else {
                return nil
            }
            guard totalBytes > 0 else {
                return totalFiles > 0 ? min(1, Double(filesDone) / Double(totalFiles)) : nil
            }
            return min(1, Double(doneBytes) / Double(totalBytes))
        }

        /// The bytes left to deal with, once the totals are known.
        public var remainingBytes: UInt64? {
            totalBytes.map { $0.subtractingClamped(doneBytes) }
        }
    }

    /// Why something of an item was not copied.
    public enum FailureReason: Equatable, Sendable {
        /// A symbolic link inside a folder: it is never followed.
        case link
        /// A named pipe, a socket or a device.
        case special
        /// A name the app marks as suspicious: it makes no such names.
        case suspiciousName
        /// A name this Mac does not take.
        case notAllowedOnMac
        /// A folder deeper than a copy goes.
        case tooDeep
        /// On this Mac it would have the name of something else this copy made.
        case nameClash
        /// A symbolic link has the name at the destination: it is never followed or replaced.
        case destinationIsLink
        /// A folder has the name at the destination, and a file never replaces a folder.
        case destinationIsFolder
        /// A file has the name at the destination of a folder, and a folder never replaces a file.
        case destinationIsFile
        /// Something appeared at the destination while the file was copied.
        case destinationExists
        /// The file at the destination is not the one the person chose to replace.
        case destinationChanged
        /// Something else took the name of the partial file while it was written, so the copy was not put in place.
        case partialReplaced
        /// The source is not a regular file any more.
        case notRegularFile
        /// The file of the server ended before the size it had at the start.
        case sourceShrank
        /// The file of this Mac changed while it was read.
        case sourceChanged
        /// The disk of this Mac has no room for the file.
        case noSpace
        /// The copy does not measure what the original did.
        case sizeMismatch
        /// The server or this Mac refused, or what was wanted could not be read.
        case failed(OperationFailure)
    }

    /// Something of an item that was not copied, and why.
    public struct Failure: Equatable, Sendable {
        /// Its path inside what was chosen, as it is shown.
        public let name: String
        public let reason: FailureReason
    }

    /// How a run of an item ended.
    public struct Report: Equatable, Sendable {
        /// The files copied.
        public let done: Int
        /// The files left as they were at the destination, as the person decided.
        public let skipped: Int
        /// The files the Mac leaves on disks that are not its own, which are not uploaded.
        public let omitted: Int
        /// The first failures, `failuresKept` at most.
        public let failures: [Failure]
        public let failureCount: Int
        public let stopped: Bool
        public let lostConnection: Bool
    }

    /// Where an item stands.
    public enum State: Equatable, Sendable {
        /// Waits for its turn.
        case waiting
        /// Walks what was chosen; nothing is being copied yet.
        case preparing
        case copying
        /// Waits for the person to decide about a file that is already at the destination.
        case deciding(Conflict)
        /// Lets what is in flight end before it stops.
        case pausing
        case paused
        /// The connection was lost; it goes on with the same server once connected again.
        case interrupted
        case finished(Report)
        case stopped(Report)
    }

    /// One item of the queue: what one copy chose.
    public struct Item: Identifiable, Equatable, Sendable {
        public let id: ID
        public let direction: Direction
        /// The name of what was chosen, when it was one thing; otherwise the first of them.
        public let title: String
        /// How many things were chosen.
        public let count: Int
        /// The folder copied from, as it is shown.
        public let from: String
        /// The folder copied to, as it is shown.
        public let to: String
        public var state: State
        public var progress: Progress
    }

    /// The most failures kept, and written to the log, for one item.
    public nonisolated static let failuresKept = 20

    /// The most seconds closing waits for a run to end or for its partial files to go, with a server that does not answer.
    static let closingTime: TimeInterval = 3

    /// How many seconds of progress the speed is measured over.
    static let speedWindow: TimeInterval = 5

    public private(set) var items: [Item] = []

    /// The seconds the server has not answered while an item waits for it, once that passes `CopyRunner.silenceNotice`.
    public private(set) var silentFor: Int?

    /// Tells whether something waits, runs, waits for a decision or is paused, which closing would leave halfway.
    public var isBusy: Bool {
        items.contains {
            switch $0.state {
            case .waiting, .preparing, .copying, .deciding, .pausing, .paused:
                true
            case .interrupted, .finished, .stopped:
                false
            }
        }
    }

    /// Tells whether something waits, runs or waits for a decision, which disconnecting would interrupt; a paused item stays paused.
    public var hasCopyUnderway: Bool {
        items.contains {
            switch $0.state {
            case .waiting, .preparing, .copying, .deciding, .pausing:
                true
            case .paused, .interrupted, .finished, .stopped:
                false
            }
        }
    }

    /// The item that runs now: it walks, copies, asks about a file or lets what is in flight end.
    public var current: Item? {
        items.first {
            switch $0.state {
            case .preparing, .copying, .deciding, .pausing:
                true
            case .waiting, .paused, .interrupted, .finished, .stopped:
                false
            }
        }
    }

    /// Tells whether an item can be put back in its turn: a paused one always, an interrupted one once connected to its server again.
    public func canResume(_ item: ID) -> Bool {
        switch state(of: item) {
        case .paused:
            true
        case .interrupted:
            session != nil && entries[item]?.server == server
        default:
            false
        }
    }

    /// Tells whether an item the lost connection interrupted can go on, connected to its server again.
    public var canResumeInterrupted: Bool {
        items.contains { $0.state == .interrupted && canResume($0.id) }
    }

    /// The server a copy belongs to: the account `ssh` went to once the configuration was read, and that of the server
    /// on the way, if it went through one. Two places written alike that resolve to other accounts are other servers.
    struct Server: Hashable, Sendable {
        let account: ServerAccount
        let jump: ServerAccount?
    }

    // What the queue keeps of an item besides what it shows.
    private struct Entry {
        let job: TransferJob
        /// The server the item belongs to.
        let server: Server
        /// The decision taken for every file, kept when the item resumes.
        var standing: Decision?
        /// Whether a run of it ended before finishing, so that the next one takes what it copied as done.
        var resuming = false
        /// The copies that ended paused or with the connection lost, whose partial files stay.
        var leftovers: [CopyRequest] = []
    }

    @ObservationIgnored private let local: PaneModel
    @ObservationIgnored private let remote: PaneModel
    @ObservationIgnored private let log: @MainActor (String) -> Void
    @ObservationIgnored private let silenceNotice: TimeInterval
    @ObservationIgnored private var entries: [ID: Entry] = [:]
    @ObservationIgnored private var running: (id: ID, run: TransferRun)?
    // Watched, so that what can resume shows again once connected to the server of an item.
    private var session: SFTPSession?
    private var server: Server?
    @ObservationIgnored private var lastID = 0
    @ObservationIgnored private var samples: [(time: UInt64, bytes: UInt64)] = []
    @ObservationIgnored private var idle: [CheckedContinuation<Void, Never>] = []

    /// Creates a queue whose copies refresh these panes and write to this log.
    public convenience init(local: PaneModel, remote: PaneModel, log: @escaping @MainActor (String) -> Void) {
        self.init(local: local, remote: remote, log: log, silenceNotice: CopyRunner.silenceNotice)
    }

    // Takes how long a silence is, so that a test can make a short one.
    init(local: PaneModel, remote: PaneModel, log: @escaping @MainActor (String) -> Void, silenceNotice: TimeInterval) {
        self.local = local
        self.remote = remote
        self.log = log
        self.silenceNotice = silenceNotice
    }

    // MARK: Adding

    /// Adds an item that downloads rows of a folder of the server into a folder of this Mac; `nil` without a connection.
    public func download(_ rows: [FileItem], from folder: FilePath, to localFolder: FilePath) -> ID? {
        add(.download, rows, from: folder, to: localFolder)
    }

    /// Adds an item that uploads rows of a folder of this Mac into a folder of the server; `nil` without a connection.
    public func upload(_ rows: [FileItem], from localFolder: FilePath, to folder: FilePath) -> ID? {
        add(.upload, rows, from: localFolder, to: folder)
    }

    private func add(_ direction: Direction, _ rows: [FileItem], from source: FilePath, to target: FilePath) -> ID? {
        guard session != nil, let server, let first = rows.first else {
            return nil
        }
        var seen: Set<FileName> = []
        let roots = rows.filter { seen.insert($0.name).inserted }.map { TransferJob.Root(name: $0.name, kind: $0.kind) }
        lastID += 1
        let job = TransferJob(direction: direction, roots: roots, source: source, destination: target)
        entries[lastID] = Entry(job: job, server: server)
        items.append(Item(
            id: lastID, direction: direction, title: first.displayName, count: roots.count,
            from: source.displayText, to: target.displayText, state: .waiting, progress: Progress()
        ))
        schedule()
        return lastID
    }

    // MARK: What the person does

    /// Decides about the file an item asks about, and, with `forAll`, about the rest of that item.
    public func decide(_ decision: Decision, forAll: Bool, item: ID) {
        guard let running, running.id == item, case .deciding = state(of: item) else {
            return
        }
        running.run.decide(decision, forAll: forAll)
        set(item, running.run.hasHandedOver ? .copying : .preparing)
    }

    /// Lets what is in flight end and stops, leaving the partial files to go on from; an item that waits does not start.
    public func pause(_ item: ID) {
        switch state(of: item) {
        case .preparing, .copying, .deciding:
            running?.run.pause()
            set(item, .pausing)
        case .waiting:
            set(item, .paused)
        default:
            break
        }
    }

    /// Puts a paused item back in its turn, or an interrupted one when connected to its server again; it goes on from where it was.
    public func resume(_ item: ID) {
        switch state(of: item) {
        case .paused:
            set(item, .waiting)
        case .interrupted where session != nil && entries[item]?.server == server:
            set(item, .waiting)
        default:
            return
        }
        schedule()
    }

    /// Stops an item at once, removing its partial files; what was copied stays.
    public func stop(_ item: ID) {
        switch state(of: item) {
        case .preparing, .copying, .deciding, .pausing:
            running?.run.stop()
        case .waiting, .paused, .interrupted:
            let leftovers = entries[item]?.leftovers ?? []
            entries[item]?.leftovers = []
            set(item, .stopped(Report(done: 0, skipped: 0, omitted: 0, failures: [], failureCount: 0, stopped: true, lostConnection: false)))
            removeLeftovers(leftovers, of: item)
        default:
            break
        }
    }

    /// How many copies of an item left a partial file that stays, for the tests.
    func leftoverCount(of id: ID) -> Int {
        entries[id]?.leftovers.count ?? 0
    }

    /// Takes out an item that is not running; the partial files it left stay, as when the app quits.
    public func remove(_ item: ID) {
        guard running?.id != item, let index = items.firstIndex(where: { $0.id == item }) else {
            return
        }
        items.remove(at: index)
        entries[item] = nil
    }

    /// Moves an item that is not running up or down the queue.
    public func move(_ item: ID, by offset: Int) {
        guard running?.id != item, let index = items.firstIndex(where: { $0.id == item }) else {
            return
        }
        let moved = items.remove(at: index)
        items.insert(moved, at: min(max(0, index + offset), items.count))
    }

    /// Takes out the items that finished or were stopped.
    public func clearFinished() {
        for item in items {
            switch item.state {
            case .finished, .stopped:
                remove(item.id)
            default:
                break
            }
        }
    }

    /// Puts back in their turn the items the lost connection interrupted, when connected to the same server again.
    public func resumeInterrupted() {
        guard session != nil else {
            return
        }
        for item in items where item.state == .interrupted && entries[item.id]?.server == server {
            set(item.id, .waiting)
        }
        schedule()
    }

    // MARK: The connection

    /// Takes the session of a connection just made to a server; what waited for another server is interrupted.
    func connected(_ session: SFTPSession, server: Server) {
        self.session = session
        self.server = server
        for item in items where item.state == .waiting && entries[item.id]?.server != server {
            set(item.id, .interrupted)
        }
        schedule()
    }

    /// Lets go of the session of a connection that ended; what runs or waits is interrupted.
    func connectionLost() {
        session = nil
        running?.run.interrupt()
        for item in items where item.state == .waiting {
            set(item.id, .interrupted)
        }
    }

    /// Ends what runs as a lost connection ends it and returns once nothing runs: nothing more starts, and every
    /// partial file stays, to go on from when the same files are copied again.
    func close() async {
        // With no session, the end of the run starts nothing that waits. A second barrier: a run that ends as a lost
        // connection lets go of the queue's session itself.
        session = nil
        server = nil
        running?.run.interrupt()
        if running != nil {
            // A server that does not answer never keeps a window from closing: past a few seconds the disconnection ends what is left.
            Task {
                try? await Task.sleep(for: .seconds(Self.closingTime))
                self.resumeIdle()
            }
            await withCheckedContinuation { idle.append($0) }
        }
        // Partial files a stop removes, from before the window closed, go first.
        if let removing {
            await Self.wait(for: removing, atMost: Self.closingTime)
        }
    }

    // Lets whoever waits for nothing to run go on.
    private func resumeIdle() {
        let waiting = idle
        idle = []
        for continuation in waiting {
            continuation.resume()
        }
    }

    // Waits for a task, but no longer than this many seconds.
    private static func wait(for task: Task<Void, Never>, atMost seconds: TimeInterval) async {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resume = {
                if resumed.withLock({ done in defer { done = true }; return !done }) {
                    continuation.resume()
                }
            }
            Task {
                await task.value
                resume()
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                resume()
            }
        }
    }

    // MARK: Running

    // Starts the first item that waits for the server connected, when nothing runs.
    private func schedule() {
        guard running == nil, let session, let server,
              let next = items.first(where: { $0.state == .waiting && entries[$0.id]?.server == server }),
              let entry = entries[next.id] else {
            return
        }
        let id = next.id
        // The run is known to its deliveries only once it is made.
        let made = MadeRun()
        let run = TransferRun(
            job: entry.job,
            session: session,
            resuming: entry.resuming,
            standing: entry.standing,
            leftovers: entry.leftovers,
            silenceNotice: silenceNotice
        ) { [weak self] events in
            guard let self, let run = made.run else {
                return
            }
            take(events, of: id, from: run)
        }
        made.run = run
        running = (id, run)
        samples = []
        set(id, .preparing)
        update(id) { $0.progress = Progress() }
        let verb = entry.job.direction == .upload ? "Upload" : "Download"
        log((entry.resuming ? "Resume: " + verb.lowercased() : verb) + " " + Self.items(entry.job.roots.count) + " to " + LogText.quoted(entry.job.destination.displayText))
        run.start()
    }

    private func take(_ events: [TransferRun.Event], of id: ID, from run: TransferRun) {
        guard let running, running.run === run else {
            return
        }
        for event in events {
            switch event {
            case .tally:
                let tally = run.takeTally()
                showProgress(tally, of: id)
                if state(of: id) == .preparing, tally.handedOver > 0 {
                    set(id, .copying)
                }
            case .asking(let conflict):
                switch state(of: id) {
                case .preparing, .copying:
                    set(id, .deciding(conflict))
                default:
                    break
                }
            case .silent(let seconds):
                silentFor = seconds
            case .ended(let end):
                ended(id, run, end)
            }
        }
    }

    private func showProgress(_ tally: TransferRun.Tally, of id: ID) {
        let progress = Self.timed(tally.progress, samples: &samples, now: DispatchTime.now().uptimeNanoseconds)
        update(id) { $0.progress = progress }
    }

    /// Adds the speed of the last seconds and, once the totals are known, the time left, keeping the samples of progress it measures with.
    ///
    /// A speed needs half a second of samples; samples older than `speedWindow` are dropped.
    static func timed(_ progress: Progress, samples: inout [(time: UInt64, bytes: UInt64)], now: UInt64) -> Progress {
        var timed = progress
        samples.append((now, progress.confirmedBytes))
        samples.removeAll { now - $0.time > UInt64(speedWindow * 1_000_000_000) }
        guard let first = samples.first, now - first.time >= 500_000_000, progress.confirmedBytes >= first.bytes else {
            return timed
        }
        let speed = Double(progress.confirmedBytes - first.bytes) / (Double(now - first.time) / 1_000_000_000)
        timed.bytesPerSecond = speed
        if speed > 0, let remaining = progress.remainingBytes {
            timed.secondsLeft = Double(remaining) / speed
        }
        return timed
    }

    private func ended(_ id: ID, _ run: TransferRun, _ end: TransferRun.End) {
        running = nil
        silentFor = nil
        run.shutDown()
        let report = run.report(stopped: end == .stopped, lostConnection: end == .interrupted)
        let tally = run.takeTally()
        if let standing = run.standingDecision {
            entries[id]?.standing = standing
        }
        // The run started with what the runs before it left, and kept only what is still left.
        entries[id]?.leftovers = run.leftovers
        let job = entries[id]?.job
        switch end {
        case .finished:
            entries[id]?.leftovers = []
            entries[id]?.resuming = false
            set(id, .finished(report))
        case .stopped:
            let leftovers = entries[id]?.leftovers ?? []
            entries[id]?.leftovers = []
            set(id, .stopped(report))
            removeLeftovers(leftovers, of: id)
        case .paused:
            entries[id]?.resuming = true
            set(id, .paused)
        case .interrupted:
            entries[id]?.resuming = true
            // The session is gone: nothing more starts on it. A connection made since is another one.
            if session === run.session {
                session = nil
            }
            set(id, .interrupted)
        }
        if let job {
            write(report, tally, of: job, end: end)
            if report.done > 0 || end == .finished {
                refresh(job)
            }
        }
        resumeIdle()
        schedule()
    }

    // Removes the partial files an item left, one removal after another, on a worker of their own, with the session of its server if it is connected.
    @ObservationIgnored private var removing: Task<Void, Never>?

    private func removeLeftovers(_ leftovers: [CopyRequest], of id: ID) {
        guard !leftovers.isEmpty else {
            return
        }
        let session = entries[id]?.server == server ? session : nil
        let previous = removing
        removing = Task {
            await previous?.value
            let worker = Worker(name: "transfer cleanup")
            _ = try? await worker.run {
                for request in leftovers {
                    request.removePartial(on: session)
                }
            }
            worker.shutDown()
        }
    }

    // Lists again the folder a pane shows when an item copied into it, quietly: the rows shown stay until the new ones are all there.
    private func refresh(_ job: TransferJob) {
        let pane = job.direction == .upload ? remote : local
        guard pane.path == job.destination else {
            return
        }
        Task {
            await pane.reload()
        }
    }

    // MARK: Log

    private func write(_ report: Report, _ tally: TransferRun.Tally, of job: TransferJob, end: TransferRun.End) {
        let upload = job.direction == .upload
        for failure in report.failures {
            log((upload ? "Could not upload " : "Could not download ") + LogText.quoted(failure.name) + ": " + Self.logText(failure.reason))
        }
        if report.failureCount > report.failures.count {
            log("…and \(report.failureCount - report.failures.count) more failures")
        }
        if tally.wroteInPlace > 0 {
            log("\(tally.wroteInPlace) written over in place: the temporary file could not be used")
        }
        if tally.withoutAtomicReplace > 0 {
            log("\(tally.withoutAtomicReplace) replaced in two steps: the server has no posix-rename")
        }
        if tally.grew > 0 {
            log("\(tally.grew) grew while copied, and were copied with the size they had at the start")
        }
        log((upload ? "Uploaded" : "Downloaded") + " \(report.done)"
            + (report.skipped > 0 ? "; \(report.skipped) skipped" : "")
            + (report.omitted > 0 ? "; \(report.omitted) omitted" : "")
            + (report.failureCount > 0 ? "; \(report.failureCount) failed" : "")
            + (end == .paused ? "; paused" : "")
            + (end == .stopped ? "; stopped" : "")
            + (end == .interrupted ? "; connection lost" : ""))
    }

    private static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count) items"
    }

    /// Returns a short technical text of a failure for the log, in English as the lines of `ssh`.
    static func logText(_ reason: FailureReason) -> String {
        switch reason {
        case .link: "a link inside a folder, not followed"
        case .special: "not a regular file or a folder"
        case .suspiciousName: "suspicious name"
        case .notAllowedOnMac: "a name this Mac does not take"
        case .tooDeep: "too deep"
        case .nameClash: "on this Mac it would have the name of another item of this copy"
        case .destinationIsLink: "a link at the destination, never followed or replaced"
        case .destinationIsFolder: "a folder at the destination"
        case .destinationIsFile: "a file at the destination"
        case .destinationExists: "something appeared at the destination"
        case .destinationChanged: "the file at the destination changed"
        case .partialReplaced: "something else took the name of its partial file"
        case .notRegularFile: "not a regular file"
        case .sourceShrank: "it shrank while it was copied"
        case .sourceChanged: "it changed while it was copied"
        case .noSpace: "no room on the disk"
        case .sizeMismatch: "the copy does not measure what the original did"
        case .failed(let failure): PaneOperations.logText(failure)
        }
    }

    // MARK: Items

    private func state(of id: ID) -> State? {
        items.first { $0.id == id }?.state
    }

    private func set(_ id: ID, _ state: State) {
        update(id) { $0.state = state }
    }

    private func update(_ id: ID, _ change: (inout Item) -> Void) {
        if let index = items.firstIndex(where: { $0.id == id }) {
            change(&items[index])
        }
    }
}

// Holds a run for the deliveries of that same run, which are made before it.
@MainActor
private final class MadeRun {
    weak var run: TransferRun?
}
