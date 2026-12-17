// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// What one item of the queue copies: names chosen in a folder, which way, and where to.
struct TransferJob: Sendable {
    /// A name chosen, with the kind its row had.
    struct Root: Sendable {
        let name: FileName
        let kind: FileItem.Kind
    }

    let direction: TransferQueue.Direction
    let roots: [Root]
    /// The folder the names were chosen in: of the server for a download, of this Mac for an upload.
    let source: FilePath
    /// The folder they go into.
    let destination: FilePath
}

/// Runs one item of the queue on three workers of its own: one walks what was chosen and decides each file, another copies,
/// and the third counts the totals ahead, for the bar.
///
/// Between the first two is a short list of files to copy: the walk waits while it is full, so a slow
/// listing never stops the data and a large folder never fills the memory. Nothing is ever put
/// over a link or a folder, a file is replaced only as the person decided, and on this Mac nothing
/// replaces what this same copy made: two names APFS takes as one fail as a clash. What happens
/// goes to the main thread at most ten times a second.
final class TransferRun: @unchecked Sendable {
    /// What a run tells the queue, on the main thread, in the order it happens.
    enum Event: Sendable {
        /// The totals changed; the queue takes them with `takeTally()`.
        case tally
        /// A file is already at the destination, and the person decides.
        case asking(TransferQueue.Conflict)
        /// The server has not answered for this many seconds; `nil` once it answers again.
        case silent(Int?)
        /// The run ended.
        case ended(End)
    }

    /// How a run ended.
    enum End: Equatable, Sendable {
        case finished, paused, stopped, interrupted
    }

    /// What a run counts as it goes.
    struct Tally: Sendable {
        var progress = TransferQueue.Progress()
        /// The files given to be copied.
        var handedOver = 0
        var done = 0
        var skipped = 0
        var omitted = 0
        var failures: [TransferQueue.Failure] = []
        var failureCount = 0
        /// Uploads written over the old file, because the temporary file could not be used.
        var wroteInPlace = 0
        /// Uploads that replaced the old file in two steps, because the server has no `posix-rename@openssh.com`.
        var withoutAtomicReplace = 0
        /// Downloads of files that grew while they were copied.
        var grew = 0
    }

    // Why a run is told to end before its walk does.
    private enum Halt {
        case pause, stop, lost
    }

    // A file decided, waiting to be copied.
    private struct Handed {
        let request: CopyRequest
        let relative: RelativePath
        let size: UInt64
    }

    // A file being copied.
    private struct Flight {
        let request: CopyRequest
        let relative: RelativePath
        let size: UInt64
        var confirmed: UInt64 = 0
    }

    /// The most files decided and not yet given to the copy; each may hold a folder of this Mac open.
    static let bufferLimit = 64

    /// How long a stopped run waits for the server to take what it removes.
    static let settleTime: TimeInterval = 2

    private let job: TransferJob
    /// The session the run copies over.
    let session: SFTPSession
    private let resuming: Bool
    private let silenceNotice: TimeInterval
    private let delivery: BatchDelivery<Event>
    private let walker = Worker(name: "transfer walk")
    private let copier = Worker(name: "transfer copy")
    private let counter = Worker(name: "transfer count")
    private let control = CopyControl()

    // Guards everything below, and wakes whoever waits for it.
    private let condition = NSCondition()
    private var buffer: [Handed] = []
    private var walkEnded = false
    private var halt: Halt?
    private var decision: TransferQueue.Decision?
    private var standing: TransferQueue.Decision?
    private var counts = Tally()
    private var tallyQueued = false
    private var created: Set<LocalIdentity> = []
    private var clashCandidates: [Int: LocalIdentity] = [:]
    private var left: [CopyRequest] = []

    // Only on the thread that copies.
    private var flights: [UInt64: Flight] = [:]
    private var lastTag: UInt64 = 0
    private var silent = false

    /// Creates a run of a job over a session; a run that resumes takes what is already at the destination, the same size and date, as done.
    init(
        job: TransferJob,
        session: SFTPSession,
        resuming: Bool,
        standing: TransferQueue.Decision?,
        leftovers: [CopyRequest] = [],
        silenceNotice: TimeInterval,
        deliver: @escaping @MainActor @Sendable ([Event]) -> Void
    ) {
        self.job = job
        self.session = session
        self.resuming = resuming
        self.standing = standing
        left = leftovers
        self.silenceNotice = silenceNotice
        delivery = BatchDelivery(deliver: deliver)
    }

    /// Starts the walk, the copy, and the count of the totals.
    func start() {
        let walker = walker
        let copier = copier
        let counter = counter
        Task.detached { [self] in
            _ = try? await walker.run { self.walk() }
        }
        Task.detached { [self] in
            _ = try? await counter.run { self.countAll() }
        }
        Task.detached { [self] in
            _ = try? await copier.run { self.copy() }
        }
    }

    /// Lets what is in flight end and stops, leaving the partial files to go on from.
    func pause() {
        end(.pause)
        control.pause()
    }

    /// Stops at once, removing the partial files of what was being copied.
    func stop() {
        end(.stop)
        control.stop()
    }

    /// Ends as interrupted: the connection is gone.
    func interrupt() {
        end(.lost)
        control.pause()
    }

    /// Answers the question about a file, and with `forAll` the ones to come.
    func decide(_ answer: TransferQueue.Decision, forAll: Bool) {
        condition.withLock {
            decision = answer
            if forAll {
                standing = answer
            }
            condition.broadcast()
        }
    }

    /// Takes the totals as they are, so that the next change is told again.
    func takeTally() -> Tally {
        condition.withLock {
            tallyQueued = false
            return counts
        }
    }

    /// Whether a file was given to the copy, which is when an item stops preparing.
    var hasHandedOver: Bool {
        condition.withLock { counts.handedOver > 0 }
    }

    /// The decision the person took for every file, to keep when the item resumes.
    var standingDecision: TransferQueue.Decision? {
        condition.withLock { standing }
    }

    /// The copies whose partial files stay: those this run and the runs before it left paused or with the connection
    /// lost, once each, and none this run copied since.
    var leftovers: [CopyRequest] {
        condition.withLock { left }
    }

    /// Ends the workers once their jobs are done.
    func shutDown() {
        walker.shutDown()
        copier.shutDown()
        counter.shutDown()
    }

    // MARK: Counting ahead

    // Counts the files and bytes of what was chosen, as the walk will find them, without waiting for the copy:
    // the walk that decides goes only a little ahead of it, and the bar needs the totals early. Nothing is kept
    // but the two sums; a lost connection is told by the walk.
    private func countAll() {
        let source: any DirectorySource = job.direction == .upload
            ? LocalDirectory()
            : RemoteDirectory(session: session, priority: .control)
        var walk = TreeWalk(
            roots: job.roots.map { ($0.name, $0.kind) },
            in: job.source,
            direction: job.direction == .upload ? .upload : .download
        )
        defer { walk.giveUp(on: source) }
        var files = 0
        var bytes: UInt64 = 0
        do {
            while !isHalted, let item = try walk.next(on: source) {
                if case .file(_, let row) = item {
                    files += 1
                    bytes = bytes.addingClamped(row.size ?? 0)
                }
            }
        } catch {
            return
        }
        guard !isHalted else {
            return
        }
        count {
            $0.progress.countedFiles = files
            $0.progress.countedBytes = bytes
        }
    }

    // MARK: Walking

    private func walk() {
        // The partial files the runs before this one left are things this copy made: whatever their name, the walk never
        // offers to replace one of them, even before the copy that goes on from it has it open again.
        let inherited = condition.withLock { left }.flatMap { $0.partialIdentities() }
        condition.withLock { created.formUnion(inherited) }
        do {
            try walkAll()
        } catch {
            // Only a lost connection ends a walk early.
            end(.lost)
        }
        condition.withLock {
            walkEnded = true
            // Only a walk that was not told to end found every file.
            if halt == nil {
                counts.progress.walkFinished = true
                queueTally()
            }
            condition.broadcast()
        }
    }

    // Walks what was chosen and decides each file, until the end or until the run is told to end.
    private func walkAll() throws {
        let source: any DirectorySource
        let index: DestinationIndex
        var folders: [RelativePath: LocalFolder] = [:]
        switch job.direction {
        case .upload:
            guard let root = openRoot(job.source) else {
                return
            }
            source = LocalDirectory()
            index = DestinationIndex(remote: session, at: job.destination)
            folders[RelativePath([])] = root
        case .download:
            guard let root = openRoot(job.destination) else {
                return
            }
            source = RemoteDirectory(session: session, priority: .control)
            index = DestinationIndex(local: root)
            folders[RelativePath([])] = root
        }
        var walk = TreeWalk(
            roots: job.roots.map { ($0.name, $0.kind) },
            in: job.source,
            direction: job.direction == .upload ? .upload : .download
        )
        defer { walk.giveUp(on: source) }
        while !isHalted, let item = try walk.next(on: source) {
            switch item {
            case .folder(let relative):
                if try !make(relative, index: index, folders: &folders) {
                    walk.leave(relative, on: source)
                }
            case .file(let relative, let row):
                try decide(relative, row, index: index, folders: folders)
            case .skipped(let relative, let reason):
                if let failure = Self.reason(reason) {
                    fail(relative, failure)
                } else {
                    count { $0.omitted += 1 }
                }
            }
        }
    }

    // Opens the folder a person chose on this Mac; if it cannot be opened, every name chosen fails with why.
    private func openRoot(_ path: FilePath) -> LocalFolder? {
        do {
            return try LocalFolder(opening: path.bytes)
        } catch {
            for root in job.roots {
                fail(RelativePath([root.name]), Self.reason(error))
            }
            return nil
        }
    }

    // Makes a folder at the destination, or takes the one there; returns whether what is inside goes on.
    private func make(_ relative: RelativePath, index: DestinationIndex, folders: inout [RelativePath: LocalFolder]) throws -> Bool {
        let name = relative.components[relative.components.count - 1]
        let parent = RelativePath(Array(relative.components.dropLast()))
        // Only the folders on the way to this one stay open.
        folders = folders.filter { relative.components.starts(with: $0.key.components) }
        guard let parentFolder = folders[parent] else {
            return false
        }
        switch job.direction {
        case .upload:
            let existing: DestinationEntry?
            do {
                existing = try index.entry(name, in: parent)
            } catch {
                return try failed(relative, error)
            }
            switch existing?.kind {
            case nil:
                do {
                    try session.makeDirectory(destination(of: relative).bytes, priority: .control)
                    // Nothing is in a folder just made: it is not listed.
                    index.markEmpty(relative)
                } catch {
                    return try failed(relative, error)
                }
            case .directory:
                // Some servers list a link with the attributes of what it points to: only LSTAT tells a folder from a link to one.
                let looked: FileAttributes
                do {
                    looked = try session.linkAttributes(of: destination(of: relative).bytes, priority: .control)
                } catch {
                    return try failed(relative, error)
                }
                switch FileMode.kind(of: looked.permissions) {
                case .directory:
                    break
                case .link:
                    return refuse(relative, .destinationIsLink)
                case .file, .other, .unknown:
                    return refuse(relative, .destinationIsFile)
                }
            case .link:
                return refuse(relative, .destinationIsLink)
            case .file, .other, .unknown:
                return refuse(relative, .destinationIsFile)
            }
            do {
                // A link chosen directly is followed once, as the walk did to list it; no other link ever is.
                folders[relative] = relative.components.count == 1 && isChosenLink(name)
                    ? try LocalFolder(opening: job.source.appending(name).bytes)
                    : try parentFolder.folder(named: name, creating: false)
            } catch {
                return try failed(relative, error)
            }
        case .download:
            let existing: LocalEntry?
            do {
                existing = try parentFolder.entry(named: name)
            } catch {
                return try failed(relative, error)
            }
            if let existing {
                if isCreated(existing.identity) {
                    return refuse(relative, .nameClash)
                }
                switch existing.kind {
                case .folder:
                    break
                case .link:
                    return refuse(relative, .destinationIsLink)
                case .file, .other:
                    return refuse(relative, .destinationIsFile)
                }
            }
            do {
                let folder = try parentFolder.folder(named: name, creating: existing == nil)
                if existing == nil, let made = try parentFolder.entry(named: name) {
                    condition.withLock { _ = created.insert(made.identity) }
                }
                folders[relative] = folder
            } catch {
                return try failed(relative, error)
            }
        }
        return true
    }

    // Tells whether a name was chosen as a symbolic link, which is followed once.
    private func isChosenLink(_ name: FileName) -> Bool {
        job.roots.contains { $0.name == name && $0.kind == .link }
    }

    // Decides what happens to a file the walk found, and hands it to the copy unless it is left as it is.
    private func decide(_ relative: RelativePath, _ row: FileItem, index: DestinationIndex, folders: [RelativePath: LocalFolder]) throws {
        let name = row.name
        let parent = RelativePath(Array(relative.components.dropLast()))
        count { $0.progress.filesKnown += 1 }
        guard let folder = folders[parent] else {
            return settle(relative, .failed(.browse(.notFound)), size: row.size)
        }
        let existing: DestinationEntry?
        do {
            existing = try index.entry(name, in: parent)
        } catch {
            if OperationFailure(error) == .browse(.connectionLost) {
                throw BrowseFailure.connectionLost
            }
            return settle(relative, Self.reason(error), size: row.size)
        }
        var request = CopyRequest(
            direction: job.direction == .upload ? .upload : .download,
            remoteFolder: job.direction == .upload ? destination(of: parent).bytes : source(of: parent).bytes,
            remoteName: name,
            localFolder: folder,
            localName: name,
            resume: true,
            followsLink: relative.components.count == 1 && isChosenLink(name)
        )
        guard let existing else {
            return hand(request, relative, size: row.size ?? 0)
        }
        switch existing.kind {
        case .link:
            return settle(relative, .destinationIsLink, size: row.size)
        case .directory:
            return settle(relative, .destinationIsFolder, size: row.size)
        case .other, .unknown:
            return settle(relative, .destinationExists, size: row.size)
        case .file:
            break
        }
        if let identity = existing.identity, isCreated(identity) {
            return settle(relative, .nameClash, size: row.size)
        }
        // This Mac always tells a size, so one side always has it: two unknown sizes never pass for the same.
        let same = existing.size == row.size && existing.modified == row.modified
        if resuming, same {
            // Copied by the run before this one: what this copy did is not done again.
            return count {
                $0.done += 1
                $0.progress.filesDone += 1
                $0.progress.knownBytes = $0.progress.knownBytes.addingClamped(row.size ?? 0)
                $0.progress.confirmedBytes = $0.progress.confirmedBytes.addingClamped(row.size ?? 0)
            }
        }
        guard let answer = ask(about: row, existing: existing, in: parent, request: request) else {
            return
        }
        switch answer {
        case .skip:
            return count {
                $0.skipped += 1
                $0.progress.filesDone += 1
                $0.progress.passedBytes = $0.progress.passedBytes.addingClamped(row.size ?? 0)
            }
        case .replaceIfChanged where same:
            return count {
                $0.skipped += 1
                $0.progress.filesDone += 1
                $0.progress.passedBytes = $0.progress.passedBytes.addingClamped(row.size ?? 0)
            }
        case .cancel:
            return stop()
        case .replace, .replaceIfChanged:
            request.resume = resuming
        case .continueCopy:
            request.resume = true
        }
        request.replacing = existing.identity.map { .local($0) } ?? .remote
        hand(request, relative, size: row.size ?? 0)
    }

    // Asks the person about a file already at the destination, unless a decision for every file was taken; `nil` once the run ends.
    private func ask(about row: FileItem, existing: DestinationEntry, in parent: RelativePath, request: CopyRequest) -> TransferQueue.Decision? {
        if let standing = condition.withLock({ standing }) {
            return standing
        }
        let conflict = TransferQueue.Conflict(
            name: row.displayName,
            folder: destination(of: parent).displayText,
            existing: TransferQueue.FileFacts(size: existing.size, seconds: existing.modified),
            incoming: TransferQueue.FileFacts(size: row.size, seconds: row.modified),
            canContinue: request.hasPartial(size: row.size, modified: row.modified, on: session)
        )
        condition.withLock { decision = nil }
        delivery.add([.asking(conflict)])
        condition.lock()
        defer { condition.unlock() }
        while decision == nil, halt == nil {
            condition.wait()
        }
        return decision
    }

    // Puts a file in the list for the copy, waiting while the list is full.
    private func hand(_ request: CopyRequest, _ relative: RelativePath, size: UInt64) {
        condition.lock()
        while buffer.count >= Self.bufferLimit, halt == nil {
            condition.wait()
        }
        // Once the run is told to end, what is added here is never taken.
        buffer.append(Handed(request: request, relative: relative, size: size))
        counts.progress.knownBytes = counts.progress.knownBytes.addingClamped(size)
        queueTally()
        condition.broadcast()
        condition.unlock()
    }

    // Fails a folder the walk gave, and returns that what is inside does not go on; a lost connection is thrown.
    private func failed(_ relative: RelativePath, _ error: any Error) throws -> Bool {
        if OperationFailure(error) == .browse(.connectionLost) {
            throw BrowseFailure.connectionLost
        }
        return refuse(relative, Self.reason(error))
    }

    private func refuse(_ relative: RelativePath, _ reason: TransferQueue.FailureReason) -> Bool {
        fail(relative, reason)
        return false
    }

    // Fails a file the walk found: it counts as ended, and its bytes as dealt with.
    private func settle(_ relative: RelativePath, _ reason: TransferQueue.FailureReason, size: UInt64?) {
        fail(relative, reason)
        count {
            $0.progress.filesDone += 1
            $0.progress.passedBytes = $0.progress.passedBytes.addingClamped(size ?? 0)
        }
    }

    private func source(of relative: RelativePath) -> FilePath {
        relative.components.reduce(job.source) { $0.appending($1) }
    }

    private func destination(of relative: RelativePath) -> FilePath {
        relative.components.reduce(job.destination) { $0.appending($1) }
    }

    // MARK: Copying

    private func copy() {
        guard let limits = askLimits() else {
            return finish()
        }
        // The files open on the server are shared with the editing lane, which keeps a few for itself.
        let runner = CopyRunner(session: session, limits: limits.leavingRoomForEditing, silenceNotice: silenceNotice)
        runner.run(supply: supply, control: control) { event in
            handle(event)
        }
        finish()
    }

    // Asks the server for its limits on a thread of its own, so that a server that does not answer never keeps a stop
    // waiting; `nil` once the run is told to end first, or the connection is lost.
    private func askLimits() -> SFTPLimits? {
        let answer = Latch<Result<SFTPLimits, any Error>>()
        let session = session
        Thread {
            answer.set(Result { try session.limits() })
        }.start()
        while true {
            if let result = answer.wait(until: Date().addingTimeInterval(0.05)) {
                guard let limits = try? result.get() else {
                    end(.lost)
                    return nil
                }
                return limits
            }
            if isHalted {
                return nil
            }
        }
    }

    // Gives the copy the next file decided, `later` while the walk has none ready, and the end once it ended.
    private func supply() -> CopyRunner.Supply {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if halt != nil {
                return .end
            }
            if !buffer.isEmpty {
                // A file to replace that this copy made meanwhile is not replaced: the copy checks the identity it was decided on.
                let next = buffer.removeFirst()
                condition.broadcast()
                lastTag += 1
                flights[lastTag] = Flight(request: next.request, relative: next.relative, size: next.size)
                counts.handedOver += 1
                queueTally()
                return .copy(next.request, tag: lastTag)
            }
            if walkEnded {
                return .end
            }
            if !flights.isEmpty {
                return .later
            }
            condition.wait()
        }
    }

    // Counts what the copy tells; on the thread that copies.
    private func handle(_ event: CopyRunner.Event) {
        if case .silent(let seconds) = event {
            silent = true
            delivery.add([.silent(seconds)])
            return
        }
        if silent {
            silent = false
            delivery.add([.silent(nil)])
        }
        switch event {
        case .progress(let tag, let confirmed):
            guard var flight = flights[tag] else {
                return
            }
            let before = flight.confirmed
            flight.confirmed = confirmed
            flights[tag] = flight
            // What a copy counted before is in the total, so the total never goes below zero.
            count { $0.progress.confirmedBytes = $0.progress.confirmedBytes.subtractingClamped(before).addingClamped(confirmed) }
        case .finished(let tag, let result):
            guard let flight = flights.removeValue(forKey: tag) else {
                return
            }
            finished(flight, result)
        case .partial(_, let identity):
            // A partial file this copy writes is something it made: the walk never offers to replace it.
            condition.withLock { _ = created.insert(identity) }
        case .started, .silent, .serverUntouched:
            // The size the walk found is counted; a copy that measures another one corrects it when it ends.
            break
        }
    }

    private func finished(_ flight: Flight, _ result: Result<CopyOutcome, CopyError>) {
        switch result {
        case .success(let outcome):
            count {
                $0.done += 1
                $0.progress.filesDone += 1
                $0.progress.confirmedBytes = $0.progress.confirmedBytes.subtractingClamped(flight.confirmed).addingClamped(outcome.bytes)
                $0.progress.knownBytes = $0.progress.knownBytes.subtractingClamped(flight.size).addingClamped(outcome.bytes)
                $0.wroteInPlace += outcome.wroteInPlace ? 1 : 0
                $0.withoutAtomicReplace += outcome.withoutAtomicReplace ? 1 : 0
                $0.grew += outcome.grew ? 1 : 0
                // Copied now: a run before this one may have left it halfway, and nothing of that is left.
                let key = Self.key(flight.request)
                left.removeAll { Self.key($0) == key }
            }
        case .failure(.stopped):
            condition.withLock { leave(flight.request) }
        case .failure(.remote(let error)) where !Self.isRefusal(error):
            condition.withLock { leave(flight.request) }
            end(.lost)
        case .failure(let error):
            // What has the name may be what this same copy made: it is told once the run ends.
            var existing: LocalIdentity?
            if flight.request.direction == .download, error == .destinationExists || error == .destinationChanged {
                existing = (try? flight.request.localFolder.entry(named: flight.request.localName))?.identity
            }
            condition.withLock {
                record(flight.relative, Self.reason(error), existing: existing)
                counts.progress.filesDone += 1
                counts.progress.confirmedBytes = counts.progress.confirmedBytes.subtractingClamped(flight.confirmed)
                counts.progress.knownBytes = counts.progress.knownBytes.subtractingClamped(flight.size)
                counts.progress.passedBytes = counts.progress.passedBytes.addingClamped(flight.size)
                queueTally()
            }
        }
    }

    // Ends the run once the copy returned: the walk is told to stop, and how it ended goes to the queue.
    private func finish() {
        let ended: End = condition.withLock {
            switch halt {
            case .stop:
                .stopped
            case .lost:
                .interrupted
            case .pause:
                .paused
            case nil:
                .finished
            }
        }
        if ended == .stopped {
            settle()
        }
        delivery.add([.tally, .ended(ended)])
    }

    // Waits, for a short while, until the server has taken what a stopped copy sent last: what it removes comes before.
    private func settle() {
        let inbox = ReplyInbox()
        let folder = job.direction == .upload ? job.destination.bytes : job.source.bytes
        session.send({ .linkStat(id: $0, path: folder) }, priority: .control, to: inbox, tag: 0)
        _ = inbox.next(until: .now() + Self.settleTime)
    }

    // MARK: Counting

    private var isHalted: Bool {
        condition.withLock { halt != nil }
    }

    private func isCreated(_ identity: LocalIdentity) -> Bool {
        condition.withLock { created.contains(identity) }
    }

    // Tells the run to end; stopping wins over anything, and a lost connection over a pause.
    private func end(_ reason: Halt) {
        condition.withLock {
            switch (halt, reason) {
            case (nil, _), (_, .stop), (.pause, .lost):
                halt = reason
            default:
                break
            }
            condition.broadcast()
        }
    }

    private func count(_ change: (inout Tally) -> Void) {
        condition.withLock {
            change(&counts)
            queueTally()
        }
    }

    // Asks for the totals to reach the queue; one request waits at a time. With the lock held.
    private func queueTally() {
        guard !tallyQueued else {
            return
        }
        tallyQueued = true
        delivery.add([.tally])
    }

    private func fail(_ relative: RelativePath, _ reason: TransferQueue.FailureReason) {
        condition.withLock {
            record(relative, reason, existing: nil)
            queueTally()
        }
    }

    // Keeps a failure among the first ones and counts it. With the lock held.
    private func record(_ relative: RelativePath, _ reason: TransferQueue.FailureReason, existing: LocalIdentity?) {
        if counts.failures.count < TransferQueue.failuresKept {
            if let existing {
                clashCandidates[counts.failures.count] = existing
            }
            counts.failures.append(TransferQueue.Failure(name: Self.shown(relative), reason: reason))
        }
        counts.failureCount += 1
    }

    /// The report of the run, once it ended: a file refused because something had its name is a clash if that something is what this copy made.
    func report(stopped: Bool, lostConnection: Bool) -> TransferQueue.Report {
        condition.withLock {
            var failures = counts.failures
            for (index, identity) in clashCandidates where created.contains(identity) {
                failures[index] = TransferQueue.Failure(name: failures[index].name, reason: .nameClash)
            }
            return TransferQueue.Report(
                done: counts.done,
                skipped: counts.skipped,
                omitted: counts.omitted,
                failures: failures,
                failureCount: counts.failureCount,
                stopped: stopped,
                lostConnection: lostConnection
            )
        }
    }

    private static func shown(_ relative: RelativePath) -> String {
        relative.components.map { DisplayName.text(for: $0.bytes).text }.joined(separator: "/")
    }

    // Tells a refusal of the server, after which the session goes on, from a broken conversation.
    private static func isRefusal(_ error: SFTPError) -> Bool {
        if case .status = error {
            return true
        }
        return false
    }

    // Keeps a copy whose partial file stays, once: a run before may have left the same file, with a folder of this Mac open.
    private func leave(_ request: CopyRequest) {
        let key = Self.key(request)
        left.removeAll { Self.key($0) == key }
        left.append(request)
    }

    // What tells a copy from another: its direction and the paths of its file on both sides.
    private static func key(_ request: CopyRequest) -> [UInt8] {
        let remote = request.remoteFolder + [0x2F] + request.remoteName.bytes
        let local = request.localFolder.path + [0x2F] + request.localName.bytes
        return [request.direction == .download ? 0 : 1] + remote + [0] + local
    }

    /// Tells why the walk left something out, or `nil` for what is left out without being a failure.
    static func reason(_ reason: SkipReason) -> TransferQueue.FailureReason? {
        switch reason {
        case .excluded:
            nil
        case .link:
            .link
        case .special:
            .special
        case .suspiciousName:
            .suspiciousName
        case .notAllowedOnMac:
            .notAllowedOnMac
        case .tooDeep:
            .tooDeep
        case .failed(let failure):
            .failed(failure)
        }
    }

    /// What a download of a server that sends its file a few bytes at a time says, for the log and the report.
    static let stallText = "the server sends the file a few bytes at a time"

    /// Tells why a copy of one file failed.
    static func reason(_ error: CopyError) -> TransferQueue.FailureReason {
        switch error {
        case .notRegularFile:
            .notRegularFile
        case .sourceShrank:
            .sourceShrank
        case .sourceChanged:
            .sourceChanged
        case .noSpace:
            .noSpace
        case .sizeMismatch:
            .sizeMismatch
        case .destinationExists:
            .destinationExists
        case .destinationIsFolder:
            .destinationIsFolder
        case .destinationIsLink:
            .destinationIsLink
        case .destinationChanged:
            .destinationChanged
        case .partialReplaced:
            .partialReplaced
        case .tooLarge:
            // Not reached: the queue sets no limit of bytes.
            .failed(.browse(.other("too large")))
        case .serverStalls:
            .failed(.browse(.other(stallText)))
        case .local(let code):
            .failed(OperationFailure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)))
        case .remote(let error):
            .failed(OperationFailure(error))
        case .stopped:
            // Not reached: a paused or stopped copy is no failure.
            .failed(.browse(.other("stopped")))
        }
    }

    private static func reason(_ error: any Error) -> TransferQueue.FailureReason {
        if let error = error as? CopyError {
            return reason(error)
        }
        return .failed(OperationFailure(error))
    }
}

extension UInt64 {
    /// Adds without going past the largest value: the sizes of a server may be made up, and an overflow would end the app.
    func addingClamped(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }

    /// Subtracts without going below zero.
    func subtractingClamped(_ other: UInt64) -> UInt64 {
        self > other ? self - other : 0
    }
}

extension TransferQueue.FileFacts {
    /// What is known of a file, with its date in seconds since 1970.
    init(size: UInt64?, seconds: UInt32?) {
        self.init(size: size, modified: seconds.map { Date(timeIntervalSince1970: TimeInterval($0)) })
    }
}
