// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// One row of the list of servers: a saved site, a name the `ssh` configuration gives a server, or a place typed, in one section.
///
/// Its target always passed the rules of `ConnectionTarget`: an entry that would not is never made.
public struct ServerEntry: Equatable, Identifiable, Sendable {
    /// What the row connects to.
    public enum Kind: Equatable, Sendable {
        case site(SavedSite)
        /// A name of `~/.ssh/config`, which `ssh` resolves.
        case alias(String)
        case typed(TypedDestination)
    }

    /// The part of the list the row is in.
    public enum Section: Equatable, Sendable {
        /// What is typed in the field, as a place to connect to.
        case typed
        case recents
        case saved
        /// The names of `~/.ssh/config`.
        case config
    }

    /// What the row connects to.
    public let kind: Kind

    /// The part of the list the row is in.
    public let section: Section

    /// Where to connect.
    public let target: ConnectionTarget

    /// The account `ssh` went to the last time, if it is known: the last one of a site, or the one a recent resolved to.
    ///
    /// A password is saved for an account, so this is what tells whether the row has one.
    public let account: ServerAccount?

    /// Creates the row of a saved site.
    init(site: SavedSite, section: Section) {
        kind = .site(site)
        self.section = section
        target = site.target
        account = site.lastAccount
    }

    /// Creates the row of a place typed, with the account it resolved to the last time, if it is a recent one.
    init(typed: TypedDestination, section: Section, account: ServerAccount? = nil) {
        kind = .typed(typed)
        self.section = section
        target = typed.target
        self.account = account
    }

    /// Creates the row of a name of the `ssh` configuration, or returns `nil` if the name is not a host.
    init?(alias: String, section: Section) {
        guard let target = try? ConnectionTarget(user: nil, host: alias, port: nil) else {
            return nil
        }
        kind = .alias(alias)
        self.section = section
        self.target = target
        account = nil
    }

    /// The section and what was chosen: the same site in Recents and in Saved makes two rows.
    public var id: String {
        switch choice {
        case .site(let id):
            "\(section)/site/\(id.uuidString)"
        case .typed(let text):
            "\(section)/typed/\(text)"
        }
    }

    /// The name of the site, or the target, as it is shown.
    public var title: String {
        switch kind {
        case .site(let site):
            String(displaying: Array(site.name.utf8))
        case .alias, .typed:
            String(displaying: Array(destination.utf8))
        }
    }

    /// The target, as `[user@]host[:port]`.
    public var destination: String {
        target.text
    }

    /// The colour of the site, if it has one.
    public var color: SiteColor? {
        if case .site(let site) = kind {
            return site.color
        }
        return nil
    }

    /// Tells whether the connection goes through another server on the way.
    public var hasJump: Bool {
        if case .site(let site) = kind {
            return site.jump != nil
        }
        return false
    }

    /// What a recent entry remembers of the row: the site, or the target, since for `ssh` a name of its configuration is a host.
    public var choice: RecentEntry.Choice {
        if case .site(let site) = kind {
            return .site(site.id)
        }
        return .typed(target.text)
    }

    /// What to ask `ssh` for: the target, and the key and the jump of a site.
    public var request: ConnectionRequest {
        if case .site(let site) = kind {
            return ConnectionRequest(target: target, identityFile: site.identityFile, jump: site.jump)
        }
        return ConnectionRequest(target: target)
    }

    /// The folder to start in on the server: that of the site, or that of the address typed.
    var remoteFolder: String? {
        switch kind {
        case .site(let site):
            site.remoteFolder
        case .typed(let typed):
            typed.folder
        case .alias:
            nil
        }
    }

    /// The folder of this Mac to start in: that of the site.
    var localFolder: String? {
        if case .site(let site) = kind {
            return site.localFolder
        }
        return nil
    }
}
