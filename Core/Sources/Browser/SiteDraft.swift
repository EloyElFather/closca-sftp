// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// The fields of a site as a person types them, before they are a site, with what is wrong with each.
///
/// Each field is checked with the rules of `SavedSite` and `ConnectionTarget`, the only rules there
/// are, so a sheet can say under each field what is wrong and a site is made only once nothing is.
public struct SiteDraft: Equatable, Sendable {
    /// The colours a site can be marked with, by a name the views can use without importing `Core`.
    public typealias Color = SiteColor

    /// A field of the sheet.
    public enum Field: Hashable, Sendable {
        case name, host, port, user, identityFile, jump, remoteFolder, localFolder
    }

    /// What is wrong with a field.
    public enum FieldProblem: Error, Equatable, Sendable {
        case site(SavedSite.Problem)
        case target(ConnectionTargetError)
        /// The port has something that is not a digit.
        case portNotANumber
        /// The host has a colon and is not an IPv6 address: the port goes in its own field.
        case portInHost
    }

    public var name = ""
    public var host = ""
    public var port = ""
    public var user = ""
    /// The key to log in with, as a path of this Mac.
    public var identityFile = ""
    /// The server to go through on the way, as `[user@]host[:port]`.
    public var jump = ""
    public var remoteFolder = ""
    public var localFolder = ""
    public var color: SiteColor?

    /// Creates an empty draft.
    public init() {}

    /// Creates a draft with the fields of a site.
    public init(site: SavedSite) {
        name = site.name
        host = site.target.host
        port = site.target.port.map(String.init) ?? ""
        user = site.target.user ?? ""
        identityFile = site.identityFile ?? ""
        jump = site.jump?.text ?? ""
        remoteFolder = site.remoteFolder ?? ""
        localFolder = site.localFolder ?? ""
        color = site.color
    }

    /// Creates a draft with the fields of a row of the list, named as its target; a row of a site gives that site's fields.
    public init(entry: ServerEntry) {
        if case .site(let site) = entry.kind {
            self.init(site: site)
            return
        }
        self.init()
        name = entry.destination
        host = entry.target.host
        port = entry.target.port.map(String.init) ?? ""
        user = entry.target.user ?? ""
        remoteFolder = entry.remoteFolder ?? ""
    }

    /// Returns what is wrong with each field that has something wrong.
    ///
    /// - Parameter home: The home directory of this Mac, for a folder written with `~`.
    public func problems(home: String) -> [Field: FieldProblem] {
        var problems: [Field: FieldProblem] = [:]
        // Each field is checked alone, with the others set to values that pass.
        problems[.name] = Self.siteProblem { try SavedSite(name: name, target: Self.placeholder) }
        if case .failure(let problem) = checkedHost {
            problems[.host] = problem
        }
        if case .failure(let problem) = checkedPort {
            problems[.port] = problem
        }
        if case .failure(let problem) = checkedUser {
            problems[.user] = problem
        }
        problems[.identityFile] = Self.siteProblem {
            try SavedSite(name: "x", target: Self.placeholder, identityFile: Self.expanded(identityFile, home: home))
        }
        if case .failure(let problem) = checkedJump {
            problems[.jump] = problem
        }
        problems[.remoteFolder] = Self.siteProblem {
            try SavedSite(name: "x", target: Self.placeholder, remoteFolder: Self.folder(remoteFolder))
        }
        problems[.localFolder] = Self.siteProblem {
            try SavedSite(name: "x", target: Self.placeholder, localFolder: Self.expanded(localFolder, home: home))
        }
        return problems
    }

    // `SavedSite` throws only its own problems.
    private static func siteProblem(_ make: () throws -> SavedSite) -> FieldProblem? {
        do {
            _ = try make()
            return nil
        } catch {
            return (error as? SavedSite.Problem).map { .site($0) }
        }
    }

    /// Makes the site the fields describe, or returns `nil` if a field has a problem.
    ///
    /// - Parameters:
    ///   - id: The identifier of the site, or `nil` for a new one.
    ///   - old: The site the draft was made from: its last account is kept while the place to connect to stays the same.
    ///   - home: The home directory of this Mac, for a folder written with `~`.
    public func site(id: UUID?, keeping old: SavedSite?, home: String) -> SavedSite? {
        // The name and the folders are checked again by the site itself.
        guard case .success(let host) = checkedHost,
              case .success(let port) = checkedPort,
              case .success(let user) = checkedUser,
              case .success(let jump) = checkedJump,
              let target = try? ConnectionTarget(user: user, host: host, port: port)
        else {
            return nil
        }
        return try? SavedSite(
            id: id ?? UUID(),
            name: name,
            target: target,
            identityFile: Self.expanded(identityFile, home: home),
            jump: jump,
            remoteFolder: Self.folder(remoteFolder),
            localFolder: Self.expanded(localFolder, home: home),
            color: color,
            // The account of another place would say it has a password saved that is not its own.
            lastAccount: old?.target == target ? old?.lastAccount : nil
        )
    }

    // MARK: - Checking each field

    // A target every rule takes, to check one field at a time.
    private static let placeholder = try! ConnectionTarget(user: nil, host: "localhost", port: nil)

    private var checkedHost: Result<String, FieldProblem> {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        // An IPv6 address is the only host with a colon: anything else with one is `host:port`. One between brackets is
        // a host with a character that is not allowed, and is said so below.
        if trimmed.contains(":"), !(trimmed.hasPrefix("[") && trimmed.hasSuffix("]")), !Self.isIPv6(trimmed) {
            return .failure(.portInHost)
        }
        return Self.checked { try ConnectionTarget(user: nil, host: trimmed, port: nil).host }
    }

    // Tells whether text is an IPv6 address, with or without a zone after `%`; a zone is a name, with no colon.
    private static func isIPv6(_ text: String) -> Bool {
        let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 1 || (!parts[1].isEmpty && !parts[1].contains(":")) else {
            return false
        }
        var address = in6_addr()
        return inet_pton(AF_INET6, String(parts[0]), &address) == 1
    }

    // A server on the way is a place to connect to, with the same rules; an empty field is none.
    private var checkedJump: Result<ConnectionTarget?, FieldProblem> {
        let trimmed = jump.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .success(nil)
        }
        return Self.checked { try ConnectionTarget(parsing: trimmed) }
    }

    private var checkedUser: Result<String?, FieldProblem> {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .success(nil)
        }
        return Self.checked { try ConnectionTarget(user: trimmed, host: "localhost", port: nil).user }
    }

    // `ConnectionTarget` throws only its own errors.
    private static func checked<Value>(_ make: () throws -> Value) -> Result<Value, FieldProblem> {
        do {
            return .success(try make())
        } catch {
            return .failure(.target(error as? ConnectionTargetError ?? .invalidHost))
        }
    }

    private var checkedPort: Result<UInt16?, FieldProblem> {
        let trimmed = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .success(nil)
        }
        let digits = Array(trimmed.utf8)
        guard digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
            return .failure(.portNotANumber)
        }
        // At most five digits, as for a typed target: more could not fit, and would overflow the sum.
        guard digits.count <= 5,
              let value = UInt16(exactly: digits.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }),
              value != 0
        else {
            return .failure(.target(.invalidPort))
        }
        return .success(value)
    }

    // A folder of blanks alone is no folder.
    private static func folder(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    // Writes `~` and `~/…` of a path of this Mac from the home directory; anything else stays as typed.
    private static func expanded(_ text: String, home: String) -> String? {
        guard let folder = folder(text) else {
            return nil
        }
        if folder == "~" {
            return home
        }
        if folder.hasPrefix("~/") {
            return home + folder.dropFirst()
        }
        return folder
    }
}
