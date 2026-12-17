// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// The servers a person can pick from, for the whole app: the saved sites, the recent ones and the names of `~/.ssh/config`,
/// and which of them have a password saved in the keychain.
///
/// Every file is read and written on a worker of its own, one for the store and one for the
/// configuration of `ssh`, so the main thread never waits for a disk, and a configuration on a disk
/// that does not answer never holds the sites up. The keychain has a third worker: it may wait for a
/// dialog of macOS, so nothing waits for it to show the rows or the names or to save a site, and the rows
/// learn which have a password when it answers. Both folders are watched, and read again a moment after
/// they change. A change that could not be written stays in memory until the app quits. The copies of files being
/// edited are read on a fourth worker, when their folder gains or loses one and when a window says it changed one.
@MainActor
@Observable
public final class ServerCatalog {
    /// Something about the file of sites the person should know.
    public enum Notice: Equatable, Sendable {
        /// The file could not be read whole, and it was moved to this path before writing a new one.
        case setAside(path: String)
        /// The file was written by a newer app: it shows no site and is never written.
        case newerVersion
        /// This many sites of the file did not pass their rules and are not shown.
        case sitesSkipped(Int)
        /// The file is not a regular file, could not be read or is not a file of sites; it is set aside on the first change.
        case unreadable
        /// A change could not be written; it lives in memory until the app quits, unless the file was full or would be too large.
        case cannotSave(SiteStoreError)
        /// A change of the recents could not be written; it lives in memory until they are read again.
        case cannotSaveRecents(SiteStoreError)
    }

    /// How long after a change of a folder it is read again, so that changes close together make one reading.
    static let changeDelay: Duration = .milliseconds(300)

    /// The keychain of the person, by a name the app can use without importing `Core`.
    public typealias Keychain = KeychainStore

    /// The folder of the copies of files being edited, by a name the app can use without importing `Core`.
    public typealias Editing = EditStore

    /// Why the folder of the copies cannot be used, by a name the app can use without importing `Core`.
    public typealias EditingError = EditStoreError

    /// An account on a server, `user@host:port`, by a name the app can use without importing `Core`.
    public typealias Account = ServerAccount

    /// What the copies of files being edited hold, by a name the app can use without importing `Core`.
    public typealias EditsSummary = Summary

    /// The saved sites, by name as the Finder sorts them, and by id when two have the same name.
    public private(set) var sites: [SavedSite] = []

    /// The servers connected to last, the newest first.
    public private(set) var recents: [RecentEntry] = []

    /// The names `~/.ssh/config` gives to servers, in the order of the file.
    public private(set) var aliases: [String] = []

    /// What the person should know about the file of sites, until dismissed.
    public private(set) var notice: Notice?

    /// The accounts of sites and recents that have a password saved, as the keychain said last.
    public private(set) var savedPasswords: Set<ServerAccount> = []

    /// What the copies of files being edited hold, as read last: those that differ from their base, by account and
    /// jump, and those whose record cannot be read.
    public private(set) var unsentEdits = Summary()

    /// Tells whether a site can be saved: not while the file of sites is of a newer app.
    public var canAddSites: Bool {
        if case .newerVersion = sitesState {
            return false
        }
        return true
    }

    @ObservationIgnored let storeWorker = Worker(name: "catalog-store")
    @ObservationIgnored let configWorker = Worker(name: "catalog-config")
    @ObservationIgnored let keychainWorker = Worker(name: "catalog-keychain")
    @ObservationIgnored let editsWorker = Worker(name: "catalog-edits")
    /// Where passwords and passphrases are saved, for the catalog and for every connection; `nil` for none.
    @ObservationIgnored let secrets: (any SecretStore)?
    /// The folder of the copies of files being edited, for the catalog and for every window; `nil` when editing is unavailable.
    @ObservationIgnored public let editing: EditStore?
    @ObservationIgnored private let store: SiteStore
    @ObservationIgnored private let sshFolder: String
    @ObservationIgnored private let home: String
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var sitesState: SiteStore.SitesState?
    /// The sites as the file had them when last read or written.
    @ObservationIgnored private var fileSites: [SavedSite] = []
    /// Sites that could not be written, which stay over those of the file until the app quits.
    @ObservationIgnored private var unsaved: [UUID: SavedSite] = [:]
    /// Sites that could not be taken away from the file, which stay hidden until the app quits.
    @ObservationIgnored private var unremoved: Set<UUID> = []
    @ObservationIgnored private var storeWatch: FolderWatch?
    @ObservationIgnored private var configWatch: FolderWatch?
    @ObservationIgnored private var editsWatch: FolderWatch?
    @ObservationIgnored private var storeChangeScheduled = false
    @ObservationIgnored private var configChangeScheduled = false
    @ObservationIgnored private var editsChangeScheduled = false
    @ObservationIgnored private var isStopped = false
    // Each look at the keychain, and the newest whose result was taken: one that ends after a newer one was taken
    // does not put back what it found, and one that ends first is taken, so waiting for a look always sees its result.
    @ObservationIgnored private var passwordLooks = 0
    @ObservationIgnored private var takenLook = 0

    /// Creates a catalog that reads nothing until it is started.
    ///
    /// - Parameters:
    ///   - store: Where the sites and the recents are kept.
    ///   - sshFolder: The folder of `ssh`, whose `config` gives the names; `~/.ssh` in the app.
    ///   - home: The home directory, for an `Include` written with `~/`.
    ///   - secrets: Where passwords and passphrases are saved, for this catalog and every connection; `nil` for none.
    ///   - editing: The folder of the copies of files being edited, for this catalog and every window; `nil` for none.
    public convenience init(
        store: SiteStore, sshFolder: String, home: String, secrets: (any SecretStore)? = nil, editing: EditStore? = nil
    ) {
        self.init(store: store, sshFolder: sshFolder, home: home, secrets: secrets, editing: editing, now: Date.init)
    }

    /// Creates a catalog that reads nothing until it is started, whose store keeps its files in this folder.
    public convenience init(
        storeFolder: URL, sshFolder: String, home: String, secrets: (any SecretStore)? = nil, editing: EditStore? = nil
    ) {
        self.init(store: SiteStore(folder: storeFolder), sshFolder: sshFolder, home: home, secrets: secrets, editing: editing)
    }

    /// Creates a catalog whose recents are noted with the time this clock gives.
    init(
        store: SiteStore, sshFolder: String, home: String, secrets: (any SecretStore)? = nil, editing: EditStore? = nil,
        now: @escaping @Sendable () -> Date
    ) {
        self.store = store
        self.sshFolder = sshFolder
        self.home = home
        self.secrets = secrets
        self.editing = editing
        self.now = now
    }

    /// Reads the sites, the recents, the names and the copies of files being edited at once, starts watching their
    /// folders, and has the keychain looked at for which have a password saved, without waiting for it.
    public func start() async {
        async let sites: Void = reloadSites()
        async let aliases: Void = refreshAliases()
        async let edits: Void = refreshUnsentEdits()
        _ = await (sites, aliases, edits)
    }

    // MARK: - Copies of files being edited

    /// Reads what the copies of files being edited hold, and watches their folder if it is not watched yet.
    func refreshUnsentEdits() async {
        guard let editing, !isStopped else {
            return
        }
        let onChange = changeHandler { $0.editsChanged() }
        let watching = editsWatch != nil
        guard let read = try? await editsWorker.run({ () -> (summary: Summary, watch: FolderWatch?) in
            // Watched before it is read, so that no copy made or removed while it is read goes unseen.
            let watch = watching ? nil : FilePath(absolute: editing.path).flatMap { LocalDirectory().watch($0, onChange: onChange) }
            return (editing.summary(), watch)
        }), !isStopped else {
            return
        }
        if let watch = read.watch {
            editsWatch = watch
        }
        unsentEdits = read.summary
    }

    /// Removes, on the worker of the copies, the copies of an account and its jump nobody holds, whatever they hold,
    /// and reads the copies again; `nil` without a folder of copies or once stopped.
    public func discardUnsentEdits(of server: EditsSummary.Server) async -> DiscardReport? {
        guard let editing, !isStopped else {
            return nil
        }
        guard let report = try? await editsWorker.run({ editing.discardLoose(of: server) }) else {
            return nil
        }
        await refreshUnsentEdits()
        return report
    }

    /// Reads the copies of files being edited again a moment from now: a window changed one, or their folder changed.
    func editsChanged() {
        guard !editsChangeScheduled else {
            return
        }
        editsChangeScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.changeDelay)
            // Once stopped, the worker reads nothing more.
            self?.editsChangeScheduled = false
            await self?.refreshUnsentEdits()
        }
    }

    // MARK: - Saved passwords

    /// Tells whether the account a row went to the last time has a password saved.
    public func hasSavedPassword(_ entry: ServerEntry) -> Bool {
        entry.account.map(savedPasswords.contains) ?? false
    }

    /// Returns what forgetting the password of a row forgets, or `nil` if it has none saved.
    public func forgetRequest(for entry: ServerEntry) -> ForgetRequest? {
        guard let account = entry.account, savedPasswords.contains(account) else {
            return nil
        }
        return ForgetRequest([.password(account)])
    }

    /// Returns the password that deleting the site of a row would leave behind, or `nil` if it leaves none: its last
    /// account has a password saved, and no other site nor a recent of anything else went to that account.
    public func orphanedPassword(removing entry: ServerEntry) -> ForgetRequest? {
        guard case .site(let chosen) = entry.kind else {
            return nil
        }
        // The site as it is now: another window may have changed it since the row was made.
        let site = sites.first { $0.id == chosen.id } ?? chosen
        guard let account = site.lastAccount, savedPasswords.contains(account) else {
            return nil
        }
        let shared = sites.contains { $0.id != site.id && $0.lastAccount == account }
            || recents.contains { $0.account == account && $0.choice != .site(site.id) }
        return shared ? nil : ForgetRequest([.password(account)])
    }

    /// Forgets the saved secrets of the request, on the worker of the keychain, and tells whether all of them went.
    public func forget(_ request: ForgetRequest) async -> Bool {
        guard let secrets, !isStopped else {
            return false
        }
        let accounts = request.accounts
        let removed = (try? await keychainWorker.run {
            secrets.forget(accounts)
        }) ?? false
        await refreshSavedPasswords()
        return removed
    }

    // Has the keychain looked at on its worker, without waiting for it: a keychain waiting for a dialog never holds the
    // rows, the names or a save up.
    private func lookAtPasswords() {
        Task {
            await refreshSavedPasswords()
        }
    }

    /// Looks, on the worker of the keychain and asking only for attributes, at which accounts of sites and recents have a password saved.
    func refreshSavedPasswords() async {
        guard let secrets, !isStopped else {
            return
        }
        let accounts = Set(sites.compactMap(\.lastAccount) + recents.compactMap(\.account))
        passwordLooks += 1
        let look = passwordLooks
        guard let found = try? await keychainWorker.run({ accounts.filter { secrets.exists(.password($0)) } }),
              !isStopped, look > takenLook
        else {
            return
        }
        takenLook = look
        savedPasswords = found
    }

    /// Reads the names of `~/.ssh/config` again, as when the list appears.
    public func refreshAliases() async {
        let folder = sshFolder
        let config = sshFolder + "/config"
        let home = home
        let onChange = changeHandler { $0.configChanged() }
        let watching = configWatch != nil
        guard let read = try? await configWorker.run({ () -> (aliases: [String], watch: FolderWatch?) in
            // Watched before it is read, so that no change made while it is read goes unseen.
            let watch = watching ? nil : Self.watch(folder, onChange: onChange)
            return (SSHConfigHosts.load(config: config, sshFolder: folder, home: home), watch)
        }), !isStopped else {
            return
        }
        if let watch = read.watch {
            configWatch = watch
        }
        aliases = read.aliases
    }

    /// Saves a site, in place of the one with its id if there is one, and tells whether it was written.
    ///
    /// One that could not be written stays among the sites until the app quits, and the notice says
    /// why; one that did not fit in a full file, would make the file larger than it is read with, or
    /// that a file of a newer app keeps out, does not: the store never writes over a file of a newer app.
    public func save(_ site: SavedSite) async -> Bool {
        await change(.put(site))
    }

    /// Takes away the site with this id, and tells whether the file no longer has it.
    ///
    /// One that could not be taken away from the file stays hidden until the app quits.
    public func remove(_ id: UUID) async -> Bool {
        await change(.remove(id))
    }

    /// Notes a connection that was made, first among the recents, and the account it resolved to in its site.
    ///
    /// The account goes in the site as it is now, which another window may have changed since the
    /// row was made, and only if it changed; a site that is gone is not saved again.
    public func noteConnected(_ entry: ServerEntry, account: ServerAccount?) async {
        let recent = RecentEntry(choice: entry.choice, account: account, seconds: Int64(now().timeIntervalSince1970))
        await updateRecents { $0.note(recent) }
        guard case .site(let chosen) = entry.kind, let account,
              let current = sites.first(where: { $0.id == chosen.id }), current.lastAccount != account
        else {
            return
        }
        _ = await save(current.with(lastAccount: account))
    }

    /// Takes away the recent entry of a choice.
    public func removeRecent(_ choice: RecentEntry.Choice) async {
        await updateRecents { $0.remove(choice) }
    }

    /// Takes away every recent entry.
    public func clearRecents() async {
        await updateRecents { $0.removeAll() }
    }

    /// Forgets the notice, once the person has read it.
    public func dismissNotice() {
        notice = nil
    }

    /// Stops watching, reads and writes nothing more, and ends its workers.
    public func stop() {
        isStopped = true
        storeWatch = nil
        configWatch = nil
        editsWatch = nil
        storeWorker.shutDown()
        configWorker.shutDown()
        keychainWorker.shutDown()
        editsWorker.shutDown()
    }

    // MARK: - The store

    /// Reads the sites and the recents again, and watches the folder of the store if it is not watched yet.
    func reloadSites() async {
        let store = store
        let onChange = changeHandler { $0.storeChanged() }
        let watching = storeWatch != nil
        guard let read = try? await storeWorker.run({ () -> (sites: [SavedSite], state: SiteStore.SitesState, recents: RecentList, watch: FolderWatch?) in
            // Watched before it is read, so that no change made while it is read goes unseen.
            let watch = watching ? nil : Self.watch(store.folder.path, onChange: onChange)
            let loaded = store.loadSites()
            return (loaded.sites, loaded.state, store.loadRecents(), watch)
        }), !isStopped else {
            return
        }
        if let watch = read.watch {
            storeWatch = watch
        }
        recents = read.recents.entries
        take(read.sites, state: read.state)
        lookAtPasswords()
    }

    // Shows what the file holds now, and says what the person should know of it the first time it is so.
    private func take(_ read: [SavedSite], state: SiteStore.SitesState) {
        if state != sitesState {
            switch state {
            case .missing, .read(skipped: 0):
                // What was said of the file before no longer holds; a notice of a change made stays.
                if notice == .newerVersion || notice == .unreadable || notice.map(Self.isSkipped) == true {
                    notice = nil
                }
            case .read(let skipped):
                notice = .sitesSkipped(skipped)
            case .unreadable:
                notice = .unreadable
            case .newerVersion:
                notice = .newerVersion
            }
        }
        sitesState = state
        fileSites = read
        show()
    }

    private nonisolated static func isSkipped(_ notice: Notice) -> Bool {
        if case .sitesSkipped = notice {
            return true
        }
        return false
    }

    // Writes one change, shows the sites the file has then, and has the keychain looked at again.
    private func change(_ change: SiteStore.Change) async -> Bool {
        let written = await apply(change)
        lookAtPasswords()
        return written
    }

    // Writes one change, and shows the sites the file has then, with what could not be written over them.
    private func apply(_ change: SiteStore.Change) async -> Bool {
        let store = store
        let result: Result<SiteStore.Applied, SiteStoreError>
        do {
            result = .success(try await storeWorker.run { try store.apply(change) })
        } catch let error as SiteStoreError {
            result = .failure(error)
        } catch {
            // The worker was shut down: the catalog is stopped.
            return false
        }
        let id: UUID
        switch change {
        case .put(let site):
            id = site.id
        case .remove(let removed):
            id = removed
        }
        switch result {
        case .success(let applied):
            unsaved[id] = nil
            unremoved.remove(id)
            if let path = applied.setAside {
                notice = .setAside(path: path)
            }
            take(applied.sites, state: .read(skipped: 0))
            await watchStoreIfNeeded()
            return true
        case .failure(let error) where error == .full || error == .tooLarge:
            // Not kept: the file would not take it on the next change either.
            notice = .cannotSave(error)
            return false
        case .failure(.newerVersion):
            // A newer app wrote the file since it was read: it is left alone from now on.
            await reloadSites()
            return false
        case .failure(let error):
            notice = .cannotSave(error)
            switch change {
            case .put(let site):
                // Shown whatever was hidden before: what could not be written is always shown.
                unsaved[id] = site
            case .remove:
                unsaved[id] = nil
                unremoved.insert(id)
            }
            show()
            return false
        }
    }

    // The folder of the store is made with the first change: it is watched from then on.
    private func watchStoreIfNeeded() async {
        guard storeWatch == nil else {
            return
        }
        let folder = store.folder.path
        let onChange = changeHandler { $0.storeChanged() }
        guard let watch = try? await storeWorker.run({ Self.watch(folder, onChange: onChange) }), !isStopped else {
            return
        }
        storeWatch = watch
    }

    private func show() {
        let kept = fileSites.filter { unsaved[$0.id] == nil && !unremoved.contains($0.id) }
        sites = Self.sorted(kept + unsaved.values)
    }

    // Changes the recents and writes them, and has the keychain looked at again: a connection just made may have saved one.
    private func updateRecents(_ update: @escaping @Sendable (inout RecentList) -> Void) async {
        let store = store
        do {
            recents = try await storeWorker.run { try store.updateRecents(update) }.entries
        } catch let error as SiteStoreError {
            // A list that could not be written is changed in memory, and the person is told: it makes itself again.
            notice = .cannotSaveRecents(error)
            var list = RecentList()
            for entry in recents.reversed() {
                list.note(entry)
            }
            update(&list)
            recents = list.entries
        } catch {}
        lookAtPasswords()
    }

    /// Sorts sites by name as the Finder does, and by id when two have the same name, so the order never depends on the file.
    nonisolated static func sorted(_ sites: [SavedSite]) -> [SavedSite] {
        sites.sorted { first, second in
            switch first.name.localizedStandardCompare(second.name) {
            case .orderedAscending:
                true
            case .orderedDescending:
                false
            case .orderedSame:
                first.id.uuidString < second.id.uuidString
            }
        }
    }

    // MARK: - Watching

    private nonisolated static func watch(_ folder: String, onChange: @escaping @Sendable () -> Void) -> FolderWatch? {
        guard let path = FilePath(absolute: Array(folder.utf8)) else {
            return nil
        }
        return LocalDirectory().watch(path, onChange: onChange)
    }

    // What a watch calls, on a thread of its own: the change goes to the main thread.
    private nonisolated func changeHandler(_ react: @escaping @MainActor (ServerCatalog) -> Void) -> @Sendable () -> Void {
        { [weak self] in
            Task { @MainActor in
                if let self {
                    react(self)
                }
            }
        }
    }

    private func storeChanged() {
        guard !storeChangeScheduled else {
            return
        }
        storeChangeScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.changeDelay)
            // Once stopped, the worker reads nothing more.
            self?.storeChangeScheduled = false
            await self?.reloadSites()
        }
    }

    private func configChanged() {
        guard !configChangeScheduled else {
            return
        }
        configChangeScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.changeDelay)
            // Once stopped, the worker reads nothing more.
            self?.configChangeScheduled = false
            await self?.refreshAliases()
        }
    }
}
