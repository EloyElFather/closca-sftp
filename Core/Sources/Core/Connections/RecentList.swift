// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// A server connected to, as it was chosen, with the account it resolved to and when.
public struct RecentEntry: Equatable, Sendable {
    /// What was chosen: a saved site, or a target typed or picked from the `ssh` configuration.
    public enum Choice: Equatable, Hashable, Sendable {
        case site(UUID)
        /// The target as `ConnectionTarget.text` writes it.
        case typed(String)
    }

    /// What was chosen.
    public let choice: Choice

    /// The account the connection resolved to, if it was known.
    public let account: ServerAccount?

    /// When the connection was made, in seconds since 1970.
    public let seconds: Int64

    /// Creates an entry.
    public init(choice: Choice, account: ServerAccount?, seconds: Int64) {
        self.choice = choice
        self.account = account
        self.seconds = seconds
    }
}

/// The servers connected to last, the newest first, each choice once.
public struct RecentList: Equatable, Sendable {
    /// The most entries kept.
    public static let limit = 20

    /// The entries, the newest first.
    public private(set) var entries: [RecentEntry] = []

    /// Creates an empty list.
    public init() {}

    /// Puts an entry first, in place of the one with the same choice, and lets the oldest go past the limit.
    public mutating func note(_ entry: RecentEntry) {
        entries.removeAll { $0.choice == entry.choice }
        entries.insert(entry, at: 0)
        if entries.count > Self.limit {
            entries.removeLast(entries.count - Self.limit)
        }
    }

    /// Takes away the entry of a choice.
    public mutating func remove(_ choice: RecentEntry.Choice) {
        entries.removeAll { $0.choice == choice }
    }

    /// Takes away every entry.
    public mutating func removeAll() {
        entries.removeAll()
    }

    /// Returns the list a file holds and how many entries were skipped because they did not pass their rules.
    ///
    /// A typed target is checked again with the rules of `ConnectionTarget`.
    ///
    /// - Throws: `SiteFile.Problem`.
    public static func decode(_ bytes: [UInt8]) throws -> (list: RecentList, skipped: Int) {
        var list = RecentList()
        var skipped = 0
        for item in try SiteFile.entries(of: bytes, under: "recents") {
            guard list.entries.count < limit, let entry = entry(from: item),
                  !list.entries.contains(where: { $0.choice == entry.choice })
            else {
                skipped += 1
                continue
            }
            list.entries.append(entry)
        }
        return (list, skipped)
    }

    /// Returns the bytes of a file that holds this list, with its keys in order and indented.
    public func encoded() -> [UInt8] {
        let list: [[String: Any]] = entries.map { entry in
            var fields: [String: Any] = ["seconds": NSNumber(value: entry.seconds)]
            switch entry.choice {
            case .site(let id):
                fields["site"] = id.uuidString
            case .typed(let text):
                fields["typed"] = text
            }
            fields["account"] = entry.account?.text
            return fields
        }
        return SiteFile.written(["version": SiteFile.version, "recents": list])
    }

    private static func entry(from item: Any) -> RecentEntry? {
        guard let fields = item as? [String: Any], let seconds = SiteFile.integer(fields["seconds"]) else {
            return nil
        }
        let choice: RecentEntry.Choice
        switch (fields["site"], fields["typed"]) {
        case (let site?, nil):
            guard let id = (site as? String).flatMap(UUID.init(uuidString:)) else {
                return nil
            }
            choice = .site(id)
        case (nil, let typed?):
            guard let target = (typed as? String).flatMap({ try? ConnectionTarget(parsing: $0) }) else {
                return nil
            }
            choice = .typed(target.text)
        default:
            return nil
        }
        // Only remembered: one that is not an account is dropped and the entry is read without it.
        let account = (fields["account"] as? String).flatMap(ServerAccount.init(text:))
        return RecentEntry(choice: choice, account: account, seconds: Int64(seconds))
    }
}
