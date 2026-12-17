// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import CoreFoundation
import Foundation

/// Reads and writes the file of saved sites, which any program of the same user can write.
///
/// Each site is checked on its own with the rules of `SavedSite` and `ConnectionTarget`; one that
/// does not pass is skipped and counted, and the others are read.
public enum SiteFile {
    /// The version of the files this app writes and reads.
    public static let version = 1

    /// The most bytes a file is read with.
    public static let maxBytes = 1 << 20

    /// The most sites read from a file.
    public static let maxSites = 1000

    /// Why a whole file could not be read.
    public enum Problem: Error, Equatable, Sendable {
        /// It has more than `maxBytes` bytes.
        case tooLarge
        /// It is not JSON.
        case notJSON
        /// It is JSON, but not an object with a version and a list.
        case wrongShape
        /// It was written by a newer app, with this version.
        case newerVersion(Int)
    }

    /// Returns the sites a file holds and how many were skipped because they did not pass their rules.
    ///
    /// - Throws: `Problem`.
    public static func decode(_ bytes: [UInt8]) throws -> (sites: [SavedSite], skipped: Int) {
        var sites: [SavedSite] = []
        var ids = Set<UUID>()
        var skipped = 0
        for item in try entries(of: bytes, under: "sites") {
            guard sites.count < maxSites, let site = site(from: item), ids.insert(site.id).inserted else {
                skipped += 1
                continue
            }
            sites.append(site)
        }
        return (sites, skipped)
    }

    /// Returns the bytes of a file that holds these sites, with its keys in order and indented.
    public static func encode(_ sites: [SavedSite]) -> [UInt8] {
        let list: [[String: Any]] = sites.map { site in
            var fields: [String: Any] = ["id": site.id.uuidString, "name": site.name, "host": site.target.host]
            fields["user"] = site.target.user
            fields["port"] = site.target.port.map { Int($0) }
            fields["identityFile"] = site.identityFile
            fields["jump"] = site.jump?.text
            fields["remoteFolder"] = site.remoteFolder
            fields["localFolder"] = site.localFolder
            fields["color"] = site.color?.rawValue
            fields["lastAccount"] = site.lastAccount?.text
            return fields
        }
        return written(["version": version, "sites": list])
    }

    // MARK: - Shared with the file of recent entries

    // Returns the list a file of this version holds under a key, after checking its size and its shape.
    static func entries(of bytes: [UInt8], under key: String) throws -> [Any] {
        guard bytes.count <= maxBytes else {
            throw Problem.tooLarge
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: Data(bytes))
        } catch {
            throw Problem.notJSON
        }
        guard let top = object as? [String: Any], let found = integer(top["version"]), found >= 1 else {
            throw Problem.wrongShape
        }
        guard found == version else {
            throw Problem.newerVersion(found)
        }
        guard let list = top[key] as? [Any] else {
            throw Problem.wrongShape
        }
        return list
    }

    // Returns the bytes of a JSON object made only of strings, whole numbers, lists and objects.
    static func written(_ object: [String: Any]) -> [UInt8] {
        // Such an object is always valid JSON, so this never fails.
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { Array($0) } ?? []
    }

    // Returns a whole number, refusing booleans, which JSON numbers bridge to as well, and fractions.
    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        return value as? Int
    }

    // Reads a key that may be left out: `.some(nil)` when it is not there, and `nil` when its value does not pass.
    static func optional<Value>(_ value: Any?, _ read: (Any) -> Value?) -> Value?? {
        guard let value else {
            return .some(nil)
        }
        return read(value).map { .some($0) }
    }

    // MARK: - A site

    private static func site(from item: Any) -> SavedSite? {
        guard let fields = item as? [String: Any],
              let id = (fields["id"] as? String).flatMap(UUID.init(uuidString:)),
              let name = fields["name"] as? String,
              let host = fields["host"] as? String,
              let user = optional(fields["user"], { $0 as? String }),
              let port = optional(fields["port"], { integer($0).flatMap(UInt16.init(exactly:)) }),
              let target = try? ConnectionTarget(user: user, host: host, port: port),
              let identityFile = optional(fields["identityFile"], { $0 as? String }),
              let jump = optional(fields["jump"], { ($0 as? String).flatMap { try? ConnectionTarget(parsing: $0) } }),
              let remoteFolder = optional(fields["remoteFolder"], { $0 as? String }),
              let localFolder = optional(fields["localFolder"], { $0 as? String }),
              let color = optional(fields["color"], { ($0 as? String).flatMap(SiteColor.init(rawValue:)) })
        else {
            return nil
        }
        // Only remembered: one that is not an account is dropped and the site is read without it.
        let lastAccount = (fields["lastAccount"] as? String).flatMap(ServerAccount.init(text:))
        return try? SavedSite(
            id: id, name: name, target: target, identityFile: identityFile, jump: jump, remoteFolder: remoteFolder,
            localFolder: localFolder, color: color, lastAccount: lastAccount
        )
    }
}
