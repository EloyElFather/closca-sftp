// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import Observation

/// One pane of a window: where it is, what it shows, and how it moves, for this Mac or for the server.
///
/// Every call of the source runs on the worker, so the main thread never waits for a disk or
/// a server. Each navigation has a number: whatever an earlier one brings late is dropped,
/// and starting a new one stops the listing of the last.
@MainActor @Observable
public final class PaneModel {
    /// What the pane is doing now.
    public enum Activity: Equatable, Sendable {
        case idle
        /// Rows are coming; this many have come.
        case listing(count: Int)
        /// The listing is over, and it asks where these many links lead.
        case resolvingLinks(left: Int)
    }

    /// Why what the pane shows is not the whole directory.
    public enum Incomplete: Equatable, Sendable {
        /// The person stopped it.
        case stopped
        /// The directory has more than `itemLimit` rows.
        case limitReached
        /// The names of the directory take more than `nameBytesLimit` bytes together.
        case nameLimitReached
        /// The listing broke halfway.
        case failed(BrowseFailure)
    }

    /// What activating a row did.
    public enum Activation: Equatable, Sendable {
        /// It was a folder, or a link to one, and the pane went into it.
        case entered
        /// It is a regular file, or a link to one: the path of the row, to be opened.
        case file(FilePath)
        /// Nothing: a broken link, something that is neither a folder nor a regular file, or a failure (said in `failure`).
        case nothing
    }

    /// The most rows a pane keeps; without a limit, a server could make memory grow without end.
    public static let itemLimit = 100_000

    /// The most bytes the names of the rows take together: sorting, comparing and drawing cost by the length of the names.
    ///
    /// It is 167 bytes a name with every row there can be, far more than folders have.
    public static let nameBytesLimit = 16 * 1_024 * 1_024

    /// The most time one job spends asking where links lead, so that a navigation never waits for more.
    static let linkBudget: TimeInterval = 0.1

    /// How long after a change of the directory shown it is listed again, so that changes close together make one listing.
    static let changeDelay: Duration = .milliseconds(300)

    /// The directory shown, as it was reached: through a link, it is the path of the link.
    public private(set) var path: FilePath?

    /// The rows shown: sorted and, unless hidden files are shown, without them.
    public private(set) var items: [FileItem] = []

    public private(set) var activity: Activity = .idle

    /// Why the last navigation did not happen; the pane stays where it was.
    public private(set) var failure: BrowseFailure?

    public private(set) var incomplete: Incomplete?

    public private(set) var isAttached = false

    /// Tells whether the connection is gone and what is shown is what was there.
    public private(set) var isStale = false

    /// The names of the selected rows.
    public var selection: Set<FileName> = []

    public var sort = FileOrder() {
        didSet {
            allItems = sort.sorted(allItems)
            showItems(pruningSelection: false)
        }
    }

    public var showsHidden = false {
        didSet { showItems(pruningSelection: true) }
    }

    private var backPaths: [FilePath] = []
    private var forwardPaths: [FilePath] = []

    public var canGoBack: Bool {
        !backPaths.isEmpty
    }

    public var canGoForward: Bool {
        !forwardPaths.isEmpty
    }

    /// The path as it is shown, with controls and invisible characters made visible.
    public var pathText: String {
        path?.displayText ?? ""
    }

    /// The worker the source of this pane runs on.
    @ObservationIgnored let worker: Worker
    @ObservationIgnored private let nameBytesLimit: Int

    /// Is told when a request finds the connection lost; it is called last, so it may let go of the source.
    @ObservationIgnored var onConnectionLost: (@MainActor () -> Void)?

    @ObservationIgnored private var source: Confined<any DirectorySource>?
    /// Goes up each time the source is let go of, so that an operation can tell whether the pane is still on the source it began with; a source is always let go of before another is taken.
    @ObservationIgnored private(set) var attachment = 0
    /// Every row of the directory, hidden ones too, always in the order of `sort`.
    @ObservationIgnored private var allItems: [FileItem] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var stopFlag = StopFlag()
    /// What tells when the directory shown changes; only a source of this Mac gives one.
    @ObservationIgnored private var watch: FolderWatch?
    /// Whether a listing because of a change is waiting its turn.
    @ObservationIgnored private var reloadScheduled = false
    /// How many quiet listings are under way.
    @ObservationIgnored private var reloads = 0
    /// No listing because of a change starts before this: one of a large directory waits as long as the last took.
    @ObservationIgnored private var quietUntil = ContinuousClock.now

    /// Creates an empty pane whose source runs on this worker.
    public convenience init(worker: Worker) {
        self.init(worker: worker, nameBytesLimit: Self.nameBytesLimit)
    }

    /// Creates an empty pane that keeps these many bytes of names at most, for the tests to reach the limit with few rows.
    init(worker: Worker, nameBytesLimit: Int) {
        self.worker = worker
        self.nameBytesLimit = nameBytesLimit
    }

    /// Takes a source, forgets the history, and lists the path given or, without one, the home directory of the source.
    ///
    /// Rows kept from before stay, still stale, until the first rows of the new source arrive.
    public func attach(_ source: Confined<any DirectorySource>, at path: FilePath?) async {
        let navigation = begin()
        self.source = source
        isAttached = true
        backPaths = []
        forwardPaths = []
        if let path {
            await open(path, step: .stay, selecting: nil, navigation)
            return
        }
        await openHome(of: source, navigation)
    }

    /// Takes a source, forgets the history, and shows as its first directory the one a text names; if it cannot, it shows the
    /// home directory of the source and says why.
    ///
    /// The directory named is listed first, never after the home directory.
    public func attach(_ source: Confined<any DirectorySource>, atTyped text: String) async {
        let navigation = begin()
        self.source = source
        isAttached = true
        backPaths = []
        forwardPaths = []
        do {
            let target = try await worker.run {
                guard let directory = source.value else {
                    throw BrowseFailure.connectionLost
                }
                return try directory.resolve(typed: text)
            }
            await open(target, step: .stay, selecting: nil, navigation)
        } catch {
            fail(BrowseFailure(error), navigation)
        }
        // Only a navigation that failed itself, with the connection still there, falls back to the home directory.
        guard let reason = navigation.failure, reason != .connectionLost else {
            return
        }
        let home = begin()
        await openHome(of: source, home)
        // Why the directory named is not shown, unless the home directory failed too and says why nothing is.
        if isCurrent(home), failure == nil {
            failure = reason
        }
    }

    // Lists the home directory of a source, as the first directory of the pane.
    private func openHome(of source: Confined<any DirectorySource>, _ navigation: Navigation) async {
        do {
            let home = try await worker.run {
                guard let directory = source.value else {
                    throw BrowseFailure.connectionLost
                }
                return try directory.home()
            }
            await open(home, step: .stay, selecting: nil, navigation)
        } catch {
            fail(BrowseFailure(error), navigation)
        }
    }

    /// Lets go of the source; whatever comes from it later is dropped.
    ///
    /// Kept rows are marked as stale, as when the connection is lost.
    public func detach(keepingItems: Bool) {
        generation += 1
        stopFlag.stop()
        source = nil
        watch = nil
        attachment += 1
        isAttached = false
        activity = .idle
        if keepingItems {
            isStale = true
            return
        }
        path = nil
        allItems = []
        items = []
        selection = []
        backPaths = []
        forwardPaths = []
        failure = nil
        incomplete = nil
        isStale = false
    }

    /// Enters a row that is a directory, or a link that leads to one; any other row does nothing.
    ///
    /// A link nobody has asked about yet is asked about first.
    public func enter(_ name: FileName) async {
        guard let path, let source, let row = allItems.first(where: { $0.name == name }) else {
            return
        }
        var opens = row.opensAsDirectory
        if row.kind == .link, row.linkTarget == .unresolved {
            let target = path.appending(name)
            let asked = generation
            let answer: FileItem.LinkTarget
            do {
                answer = try await worker.run {
                    guard let links = source.value else {
                        throw BrowseFailure.connectionLost
                    }
                    return try links.linkTarget(of: target)
                }
            } catch {
                // Asking where a link leads only fails when the conversation breaks.
                guard generation == asked else {
                    return
                }
                let reason = BrowseFailure(error)
                failure = reason
                if reason == .connectionLost {
                    connectionWasLost()
                }
                return
            }
            guard generation == asked else {
                return
            }
            set([name: answer])
            opens = answer == .directory
        }
        guard opens else {
            return
        }
        await open(path.appending(name), step: .forward, selecting: nil, begin())
    }

    /// Enters a row that leads to a folder, or tells the path of one that leads to a regular file.
    ///
    /// A link nobody has asked about is asked about first, as `enter(_:)` does; a link that does not lead
    /// to a folder is followed with `targetAttributes(of:)` to tell a regular file from anything else.
    public func activate(_ name: FileName) async -> Activation {
        guard let path, let source, let row = allItems.first(where: { $0.name == name }) else {
            return .nothing
        }
        let target = path.appending(name)
        switch row.kind {
        case .directory:
            await open(target, step: .forward, selecting: nil, begin())
            return .entered
        case .file:
            return .file(target)
        case .other, .unknown:
            return .nothing
        case .link:
            break
        }
        let asked = generation
        var leads = row.linkTarget
        if leads == .unresolved {
            let found: FileItem.LinkTarget
            do {
                found = try await ask(source) { try $0.linkTarget(of: target) }
            } catch {
                return activationFailed(error, asked: asked)
            }
            guard generation == asked else {
                return .nothing
            }
            set([name: found])
            leads = found
        }
        switch leads {
        case .directory:
            await open(target, step: .forward, selecting: nil, begin())
            return .entered
        case .notDirectory:
            break
        case .broken, .unresolved, nil:
            return .nothing
        }
        let attributes: FileAttributes
        do {
            attributes = try await ask(source) { try $0.targetAttributes(of: target) }
        } catch {
            return activationFailed(error, asked: asked)
        }
        guard generation == asked, FileMode.kind(of: attributes.permissions) == .file else {
            return .nothing
        }
        return .file(target)
    }

    // Asks the source on the worker; a source already let go of is a lost connection.
    private func ask<Answer: Sendable>(
        _ source: Confined<any DirectorySource>,
        _ question: @escaping @Sendable (any DirectorySource) throws -> Answer
    ) async throws -> Answer {
        try await worker.run {
            guard let current = source.value else {
                throw BrowseFailure.connectionLost
            }
            return try question(current)
        }
    }

    // Says why asking about a link failed, unless another navigation started meanwhile.
    private func activationFailed(_ error: any Error, asked: Int) -> Activation {
        guard generation == asked else {
            return .nothing
        }
        let reason = BrowseFailure(error)
        failure = reason
        if reason == .connectionLost {
            connectionWasLost()
        }
        return .nothing
    }

    /// Lists the parent directory, with the one it came from selected.
    public func goUp() async {
        guard let path, !path.isRoot else {
            return
        }
        await open(path.parent, step: .forward, selecting: path.lastComponent, begin())
    }

    /// Lists the path the source makes of what a person typed.
    ///
    /// Text that is the path as it is shown lists the directory shown again: the shown text of a
    /// path with a control or an invisible character is not that path, and may be another one.
    public func go(toTyped text: String) async {
        guard let source else {
            return
        }
        if path != nil, text == pathText {
            await refresh()
            return
        }
        let navigation = begin()
        do {
            let target = try await worker.run {
                guard let directory = source.value else {
                    throw BrowseFailure.connectionLost
                }
                return try directory.resolve(typed: text)
            }
            await open(target, step: .forward, selecting: nil, navigation)
        } catch {
            fail(BrowseFailure(error), navigation)
        }
    }

    /// Lists the directory before this one in the history.
    public func back() async {
        guard let target = backPaths.last else {
            return
        }
        await open(target, step: .back, selecting: nil, begin())
    }

    /// Lists the directory after this one in the history.
    public func forward() async {
        guard let target = forwardPaths.last else {
            return
        }
        await open(target, step: .ahead, selecting: nil, begin())
    }

    /// Lists the directory shown again, keeping the selection of the rows that are still there.
    public func refresh() async {
        guard let path else {
            return
        }
        await open(path, step: .stay, selecting: nil, begin())
    }

    /// Lists the directory shown again and puts what it holds in place of the rows at once, once it has all come.
    ///
    /// Nothing blinks: the rows shown stay until then, and a link that did not change keeps where it leads.
    public func reload() async {
        guard let path else {
            return
        }
        await reload(path, begin())
    }

    /// Stops the listing between two batches, and stops asking where links lead.
    ///
    /// A source that is waiting for the server only notices when the server answers.
    public func stop() {
        stopFlag.stop()
    }

    /// Returns the text shown for these names, or for their paths, one per line in the order of the rows.
    ///
    /// It is the text shown, not the bytes: what is copied usually ends up pasted in a
    /// terminal, where a line break or an escape inside a name must not arrive.
    public func copyText(of names: Set<FileName>, asPath: Bool) -> String {
        items.filter { names.contains($0.name) }.map { item in
            guard asPath, let path else {
                return item.displayName
            }
            return path.appending(item.name).displayText
        }.joined(separator: "\n")
    }

    /// Returns the paths of the rows with these names, in the order of the rows.
    public func paths(of names: Set<FileName>) -> [FilePath] {
        guard let path else {
            return []
        }
        return items.filter { names.contains($0.name) }.map { path.appending($0.name) }
    }

    // MARK: Changes made by an operation

    /// The source of the pane, for the operations that run on its worker.
    var currentSource: Confined<any DirectorySource>? {
        source
    }

    /// Returns the row with this name, hidden or not.
    func row(named name: FileName) -> FileItem? {
        allItems.first { $0.name == name }
    }

    /// Tells whether a row has this name, hidden or not.
    func contains(_ name: FileName) -> Bool {
        row(named: name) != nil
    }

    /// Returns these names in the order of the rows, without those the pane does not have.
    func ordered(_ names: Set<FileName>) -> [FileName] {
        allItems.filter { names.contains($0.name) }.map(\.name)
    }

    /// Puts rows in their place, in place of any with their names, if the pane still shows that directory.
    ///
    /// Rows are kept by name, so a row never shows twice, and they are all put in at once. A row that
    /// is selected is one that shows: a hidden one is not while hidden rows are not shown. A link
    /// that comes is asked where it leads, as any other.
    func upsert(_ rows: [FileItem], in directory: FilePath, selecting: Bool) {
        guard path == directory, !rows.isEmpty else {
            return
        }
        let names = Set(rows.map(\.name))
        allItems = FileItem.markingLookalikes(sort.merging(allItems.filter { !names.contains($0.name) }, with: rows))
        showItems(pruningSelection: false)
        if selecting {
            selection = Set(rows.filter { showsHidden || !$0.isHidden }.map(\.name))
        }
        let asked = generation
        for row in rows where row.kind == .link && row.linkTarget == .unresolved {
            if let source {
                Task { await resolveLink(row.name, in: directory, from: source, asked: asked) }
            }
        }
    }

    /// Takes away the rows with these names, if the pane still shows that directory, and selects the row after the first taken.
    func remove(_ names: Set<FileName>, in directory: FilePath) {
        guard path == directory else {
            return
        }
        let first = items.firstIndex { names.contains($0.name) }
        allItems = FileItem.markingLookalikes(allItems.filter { !names.contains($0.name) })
        showItems(pruningSelection: true)
        if let first {
            selection = items.isEmpty ? [] : [items[min(first, items.count - 1)].name]
        }
    }

    /// Says the connection was lost, as a request of the pane would, for an operation that found it so.
    func reportConnectionLost() {
        connectionWasLost()
    }

    // Asks where one link leads; the answer is dropped if another navigation started meanwhile.
    private func resolveLink(_ name: FileName, in directory: FilePath, from source: Confined<any DirectorySource>, asked: Int) async {
        let target = directory.appending(name)
        guard let answer = try? await worker.run({ () throws -> FileItem.LinkTarget in
            guard let links = source.value else {
                throw BrowseFailure.connectionLost
            }
            return try links.linkTarget(of: target)
        }),
            // A second barrier: the worker answers before it lists the next directory, whose rows come after.
            generation == asked else {
            return
        }
        set([name: answer])
    }

    // MARK: Navigation

    // How a navigation that shows its directory changes the history.
    private enum Step {
        case forward, back, ahead, stay
    }

    // One navigation: its number, its stop flag, whether its directory is already shown, and why it failed.
    private final class Navigation {
        let number: Int
        let stop: StopFlag
        var isShown = false
        var failure: BrowseFailure?

        init(number: Int, stop: StopFlag) {
            self.number = number
            self.stop = stop
        }
    }

    private enum ListingEnd: Equatable, Sendable {
        case complete, stopped, limitReached, nameLimitReached
        case failed(BrowseFailure)
    }

    // Thrown from inside a listing to cut it.
    private enum Cut: Error {
        case stopped, limitReached, nameLimitReached
    }

    private struct LinkAnswers: Sendable {
        var targets: [FileName: FileItem.LinkTarget] = [:]
        var lostConnection = false
    }

    // Starts a navigation: whatever an earlier one brings from now on is dropped, and its listing stops.
    private func begin() -> Navigation {
        generation += 1
        stopFlag.stop()
        stopFlag = StopFlag()
        failure = nil
        return Navigation(number: generation, stop: stopFlag)
    }

    private func isCurrent(_ navigation: Navigation) -> Bool {
        navigation.number == generation
    }

    // Marks the rows as stale and says so; always called last, since whoever is told may let go of the source.
    private func connectionWasLost() {
        isStale = true
        onConnectionLost?()
    }

    // Leaves the pane where it was, saying why the navigation did not happen.
    private func fail(_ reason: BrowseFailure, _ navigation: Navigation) {
        guard isCurrent(navigation) else {
            return
        }
        navigation.failure = reason
        failure = reason
        activity = .idle
        if reason == .connectionLost {
            connectionWasLost()
        }
    }

    // Lists a directory; it is shown with its first batch, or when its listing ends if it is empty.
    private func open(_ target: FilePath, step: Step, selecting: FileName?, _ navigation: Navigation) async {
        guard let source, isCurrent(navigation) else {
            return
        }
        activity = .listing(count: 0)
        let delivery = BatchDelivery<FileItem> { [weak self] batch in
            guard let self, self.isCurrent(navigation) else {
                return
            }
            if !navigation.isShown {
                show(target, step: step, selecting: selecting, navigation)
            }
            // Only the new rows are sorted; each delivery would otherwise sort them all again.
            allItems = sort.merging(allItems, with: batch)
            activity = .listing(count: allItems.count)
            showItems(pruningSelection: false)
        }
        let stop = navigation.stop
        let limits = (rows: Self.itemLimit, nameBytes: nameBytesLimit)
        let order = sort
        let onChange = changeHandler()
        let listed: (end: ListingEnd, watch: FolderWatch?)
        do {
            listed = try await worker.run {
                // Whatever came is handed over before the end is told, even when the listing fails.
                defer { delivery.flush() }
                // Watched before it is listed, so that no change made while it is listed goes unseen.
                let watch = source.value?.watch(target, onChange: onChange)
                do {
                    return (try Self.list(target, from: source, limits: limits, order: order, stop: stop) { delivery.add($0) }, watch)
                } catch {
                    return (.failed(BrowseFailure(error)), watch)
                }
            }
        } catch {
            listed = (.failed(BrowseFailure(error)), nil)
        }
        let end = listed.end
        // The watch of a directory that is not shown goes when let go of; that of the directory shown before stays.
        guard isCurrent(navigation) else {
            return
        }
        var lost = false
        switch end {
        case .complete, .limitReached, .nameLimitReached:
            if !navigation.isShown {
                show(target, step: step, selecting: selecting, navigation)
            }
            incomplete = Self.incompleteness(of: end)
        case .stopped:
            guard navigation.isShown else {
                activity = .idle
                return
            }
            incomplete = .stopped
        case .failed(let reason):
            guard navigation.isShown else {
                fail(reason, navigation)
                return
            }
            incomplete = .failed(reason)
            lost = reason == .connectionLost
        }
        watch = listed.watch
        allItems = FileItem.markingLookalikes(allItems)
        showItems(pruningSelection: true)
        let links = allItems.filter { $0.kind == .link && $0.linkTarget == .unresolved }.map(\.name)
        // A listing that was stopped asks nothing more, nor one whose connection was lost; one that
        // failed halfway otherwise still says where its links lead.
        guard !links.isEmpty, !stop.isStopped, !lost else {
            activity = .idle
            if lost {
                connectionWasLost()
            }
            return
        }
        // Said before returning, so that nobody takes the pane for idle while links are pending.
        activity = .resolvingLinks(left: links.count)
        Task { await resolveLinks(links, in: target, from: source, navigation) }
    }

    // Runs on the worker: hands the rows of a directory over in batches, up to the limits, each batch sorted.
    //
    // A delivery is then a few sorted runs, which the main thread sorts with little more than
    // a look at each row, as long as the order has not changed meanwhile.
    private nonisolated static func list(
        _ target: FilePath,
        from source: Confined<any DirectorySource>,
        limits: (rows: Int, nameBytes: Int),
        order: FileOrder,
        stop: StopFlag,
        into add: ([FileItem]) -> Void
    ) throws -> ListingEnd {
        guard let directory = source.value else {
            throw BrowseFailure.connectionLost
        }
        var count = 0
        var nameBytes = 0
        do {
            try directory.list(target) { batch in
                if stop.isStopped {
                    throw Cut.stopped
                }
                // How many rows of the batch fit, and which limit the first one left out goes over.
                var fitting = 0
                var cut: Cut?
                for item in batch {
                    if count + fitting == limits.rows {
                        cut = .limitReached
                        break
                    }
                    if nameBytes + item.name.bytes.count > limits.nameBytes {
                        cut = .nameLimitReached
                        break
                    }
                    nameBytes += item.name.bytes.count
                    fitting += 1
                }
                if let cut {
                    add(order.sorted(Array(batch.prefix(fitting))))
                    throw cut
                }
                count += fitting
                add(order.sorted(batch))
            }
        } catch Cut.stopped {
            return .stopped
        } catch Cut.limitReached {
            return .limitReached
        } catch Cut.nameLimitReached {
            return .nameLimitReached
        }
        return .complete
    }

    // Lists again, quietly, the directory shown: what it holds takes the place of the rows at once, when it has all come.
    private func reload(_ target: FilePath, _ navigation: Navigation) async {
        guard let source, isCurrent(navigation) else {
            return
        }
        // A navigation this one overtook said nothing more of what it was doing.
        activity = .idle
        reloads += 1
        defer { reloads -= 1 }
        let stop = navigation.stop
        let limits = (rows: Self.itemLimit, nameBytes: nameBytesLimit)
        let order = sort
        let onChange = changeHandler()
        let listed: (end: ListingEnd, rows: [FileItem], watch: FolderWatch?)
        do {
            listed = try await worker.run {
                // Watched again: the directory at this path may be another one now.
                let watch = source.value?.watch(target, onChange: onChange)
                var rows: [FileItem] = []
                do {
                    let end = try Self.list(target, from: source, limits: limits, order: order, stop: stop) { rows += $0 }
                    return (end, rows, watch)
                } catch {
                    return (.failed(BrowseFailure(error)), [], watch)
                }
            }
        } catch {
            listed = (.failed(BrowseFailure(error)), [], nil)
        }
        guard isCurrent(navigation) else {
            return
        }
        switch listed.end {
        case .stopped:
            return
        case .failed(let reason):
            // The rows that were there stay, and the pane says why it could not list them again.
            fail(reason, navigation)
            return
        case .complete, .limitReached, .nameLimitReached:
            incomplete = Self.incompleteness(of: listed.end)
        }
        watch = listed.watch
        // A link with the date and size it had is the same link: asking again would move its row until answered.
        var known: [FileName: FileItem] = [:]
        for row in allItems where row.kind == .link {
            known[row.name] = row
        }
        let rows = listed.rows.map { row -> FileItem in
            guard row.kind == .link, let before = known[row.name], before.modified == row.modified, before.size == row.size else {
                return row
            }
            var kept = row
            kept.linkTarget = before.linkTarget
            return kept
        }
        allItems = FileItem.markingLookalikes(sort.sorted(rows))
        showItems(pruningSelection: true)
        let links = allItems.filter { $0.kind == .link && $0.linkTarget == .unresolved }.map(\.name)
        guard !links.isEmpty else {
            return
        }
        activity = .resolvingLinks(left: links.count)
        Task { await resolveLinks(links, in: target, from: source, navigation) }
    }

    // What a listing that ended whole or at a limit leaves out: nothing, when it is whole.
    private static func incompleteness(of end: ListingEnd) -> Incomplete? {
        switch end {
        case .limitReached:
            .limitReached
        case .nameLimitReached:
            .nameLimitReached
        default:
            nil
        }
    }

    // What a watch calls, on a thread of its own: the change goes to the main thread.
    //
    // A watch let go of says nothing more; one that was already on its way lists the directory shown once more.
    private nonisolated func changeHandler() -> @Sendable () -> Void {
        { [weak self] in
            Task { @MainActor in
                self?.scheduleReload()
            }
        }
    }

    // Lists the directory again a moment after a change, so that changes close together make one listing.
    private func scheduleReload() {
        guard !reloadScheduled else {
            return
        }
        reloadScheduled = true
        let wake = max(ContinuousClock.now + Self.changeDelay, quietUntil)
        Task { [weak self] in
            try? await Task.sleep(until: wake, clock: .continuous)
            await self?.reloadAfterChange()
        }
    }

    private func reloadAfterChange() async {
        reloadScheduled = false
        guard let path else {
            return
        }
        // A navigation, a listing or the links of one go first, and the wait after the last listing because
        // of a change; the change is looked at once they are over.
        guard activity == .idle, reloads == 0, ContinuousClock.now >= quietUntil else {
            scheduleReload()
            return
        }
        let started = ContinuousClock.now
        await reload(path, begin())
        let took = ContinuousClock.now - started
        quietUntil = .now + max(Self.changeDelay, took)
    }

    // Makes the directory of a navigation the one shown, in place of the rows of the last.
    private func show(_ target: FilePath, step: Step, selecting: FileName?, _ navigation: Navigation) {
        navigation.isShown = true
        if let current = path {
            switch step {
            case .forward where current != target:
                backPaths.append(current)
                forwardPaths = []
            case .back:
                backPaths.removeLast()
                forwardPaths.append(current)
            case .ahead:
                forwardPaths.removeLast()
                backPaths.append(current)
            case .forward, .stay:
                break
            }
        }
        if let selecting {
            selection = [selecting]
        } else if target != path {
            selection = []
        }
        path = target
        allItems = []
        incomplete = nil
        // Rows kept from a lost connection stay stale until rows of the new source take their place.
        isStale = false
    }

    // Filters the rows, already sorted, into what is shown.
    private func showItems(pruningSelection: Bool) {
        items = showsHidden ? allItems : allItems.filter { !$0.isHidden }
        if pruningSelection {
            selection.formIntersection(items.map(\.name))
        }
    }

    // Puts where links lead into their rows, which are taken out and merged back: one that leads to a directory moves up.
    private func set(_ targets: [FileName: FileItem.LinkTarget]) {
        guard !targets.isEmpty else {
            return
        }
        var kept: [FileItem] = []
        var changed: [FileItem] = []
        kept.reserveCapacity(allItems.count)
        for var item in allItems {
            if let target = targets[item.name] {
                item.linkTarget = target
                changed.append(item)
            } else {
                kept.append(item)
            }
        }
        allItems = sort.merging(kept, with: changed)
        showItems(pruningSelection: false)
    }

    // MARK: Links

    // Asks where each link of the directory shown leads, a few at a time, until another navigation starts.
    private func resolveLinks(
        _ links: [FileName],
        in directory: FilePath,
        from source: Confined<any DirectorySource>,
        _ navigation: Navigation
    ) async {
        var pending = links
        var lost = false
        let stop = navigation.stop
        let budget = Self.linkBudget
        // Every navigation that starts stops the one before, so the flag also tells when this one is overtaken.
        while !pending.isEmpty, !stop.isStopped {
            activity = .resolvingLinks(left: pending.count)
            let asked = pending
            let answers: LinkAnswers
            do {
                answers = try await worker.run {
                    Self.linkTargets(of: asked, in: directory, from: source, budget: budget, stop: stop)
                }
            } catch {
                answers = LinkAnswers(lostConnection: true)
            }
            // A second barrier: answers that come late still find the rows they were asked for, since the
            // worker lists the next directory only after this job and its rows reach the main thread after these.
            guard isCurrent(navigation) else {
                return
            }
            set(answers.targets)
            if answers.lostConnection {
                lost = true
                break
            }
            pending.removeAll { answers.targets[$0] != nil }
        }
        guard isCurrent(navigation) else {
            return
        }
        activity = .idle
        if lost {
            connectionWasLost()
        }
    }

    // Runs on the worker: asks about links until they are all answered, the budget is spent or the navigation stops.
    private nonisolated static func linkTargets(
        of names: [FileName],
        in directory: FilePath,
        from source: Confined<any DirectorySource>,
        budget: TimeInterval,
        stop: StopFlag
    ) -> LinkAnswers {
        var answers = LinkAnswers()
        guard let links = source.value else {
            answers.lostConnection = true
            return answers
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(budget * 1_000_000_000)
        // The clock is looked at after each link, so that every job answers one at least.
        for name in names {
            guard !stop.isStopped else {
                break
            }
            do {
                answers.targets[name] = try links.linkTarget(of: directory.appending(name))
            } catch {
                guard BrowseFailure(error) != .connectionLost else {
                    answers.lostConnection = true
                    break
                }
                answers.targets[name] = .broken
            }
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                break
            }
        }
        return answers
    }
}
