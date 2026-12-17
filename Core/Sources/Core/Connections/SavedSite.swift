// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// One of the colours a site can be marked with.
public enum SiteColor: String, CaseIterable, Sendable {
    case red, orange, yellow, green, blue, purple, gray
}

/// A server a person saved under a name, with what to connect with and where to start.
///
/// It can only be made of fields that pass their rules, so a site read from a file another
/// program wrote holds nothing that could reach `ssh` as an option or show as something else.
/// It has no password field.
public struct SavedSite: Equatable, Identifiable, Sendable {
    /// Why a field of a site cannot be used.
    public enum Problem: Error, Equatable, Sendable {
        case nameEmpty
        case nameTooLong
        /// The name has a control character, such as a tab or an escape.
        case nameHasControl
        /// The name has a character that does not show, or a blank that is not the plain space; or a joiner, a selector or
        /// a tag where it joins or marks nothing that shows; or an object or a character for private use.
        case nameHasHidden
        /// A path of this Mac does not start with `/`.
        case pathNotAbsolute
        /// A path of this Mac has a control character, a NUL included, or is too long; or the path of the key has `${`.
        case pathInvalid
        /// The folder on the server has a NUL or is too long.
        case folderInvalid
    }

    /// The most Unicode scalars a name has.
    public static let maxNameLength = 80

    /// The most bytes a path of this Mac has.
    public static let maxPathBytes = 1024

    /// The most bytes the folder on the server has.
    public static let maxFolderBytes = 4096

    /// The identifier the app gives the site.
    public let id: UUID

    /// The name, without blanks at either end.
    public let name: String

    /// Where to connect.
    public let target: ConnectionTarget

    /// The absolute path of a key of this Mac to log in with.
    public let identityFile: String?

    /// The server to go through on the way.
    public let jump: ConnectionTarget?

    /// The folder to start in on the server, as typed: the server resolves it.
    public let remoteFolder: String?

    /// The absolute path of the folder of this Mac to start in.
    public let localFolder: String?

    /// The colour the site is marked with.
    public let color: SiteColor?

    /// The account the last connection to the site resolved to.
    public let lastAccount: ServerAccount?

    /// Creates a site whose fields pass their rules, with the name trimmed of blanks at either end.
    ///
    /// - Throws: `Problem` for the first field that does not pass.
    public init(
        id: UUID = UUID(),
        name: String,
        target: ConnectionTarget,
        identityFile: String? = nil,
        jump: ConnectionTarget? = nil,
        remoteFolder: String? = nil,
        localFolder: String? = nil,
        color: SiteColor? = nil,
        lastAccount: ServerAccount? = nil
    ) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Problem.nameEmpty
        }
        guard !trimmed.unicodeScalars.contains(where: DisplayScalar.isControl) else {
            throw Problem.nameHasControl
        }
        guard !DisplayScalar.hasHidden(trimmed), Self.showsWhole(trimmed) else {
            throw Problem.nameHasHidden
        }
        guard trimmed.unicodeScalars.count <= Self.maxNameLength else {
            throw Problem.nameTooLong
        }
        try identityFile.map(Self.checkKeyPath)
        try localFolder.map(Self.checkPath)
        if let remoteFolder {
            guard !remoteFolder.utf8.contains(0), remoteFolder.utf8.count <= Self.maxFolderBytes else {
                throw Problem.folderInvalid
            }
        }
        self.init(
            checkedID: id, name: trimmed, target: target, identityFile: identityFile, jump: jump,
            remoteFolder: remoteFolder, localFolder: localFolder, color: color, lastAccount: lastAccount
        )
    }

    private init(
        checkedID id: UUID, name: String, target: ConnectionTarget, identityFile: String?, jump: ConnectionTarget?,
        remoteFolder: String?, localFolder: String?, color: SiteColor?, lastAccount: ServerAccount?
    ) {
        self.id = id
        self.name = name
        self.target = target
        self.identityFile = identityFile
        self.jump = jump
        self.remoteFolder = remoteFolder
        self.localFolder = localFolder
        self.color = color
        self.lastAccount = lastAccount
    }

    /// Returns the same site with another last account.
    public func with(lastAccount: ServerAccount?) -> SavedSite {
        SavedSite(
            checkedID: id, name: name, target: target, identityFile: identityFile, jump: jump,
            remoteFolder: remoteFolder, localFolder: localFolder, color: color, lastAccount: lastAccount
        )
    }

    // Tells whether the characters a name keeps although they are not drawn are where real text needs them: a joiner
    // between two that are drawn, a selector or a tag after one that is (or after other selectors and tags that follow
    // it, as in a flag or in ❤️‍🔥), and never an object or a character for private use. With the blanks trimmed and
    // `hasHidden` before, a name that passes has at least one character that is drawn.
    private static func showsWhole(_ name: String) -> Bool {
        let scalars = Array(name.unicodeScalars)
        // Whether the last character that is not a selector nor a tag is drawn.
        var afterDrawn = false
        for (index, scalar) in scalars.enumerated() {
            if scalar.value == 0xFFFC || scalar.properties.generalCategory == .privateUse {
                return false
            }
            if scalar.value == 0x200C || scalar.value == 0x200D {
                // What follows is drawn, and it is what the next character looks back at.
                guard afterDrawn, index + 1 < scalars.count, isDrawn(scalars[index + 1]) else {
                    return false
                }
            } else if DisplayScalar.isNeeded(scalar) {
                guard afterDrawn else {
                    return false
                }
            } else {
                afterDrawn = isDrawn(scalar)
            }
        }
        return true
    }

    // Controls are refused before: what is left is drawn unless it takes no room or shows as a blank.
    private static func isDrawn(_ scalar: Unicode.Scalar) -> Bool {
        !DisplayScalar.isNotDrawn(scalar) && !DisplayScalar.looksBlank(scalar)
    }

    // ssh reads a `${` in the path of a key as the start of a variable, and no way of writing it stops that.
    private static func checkKeyPath(_ path: String) throws {
        try checkPath(path)
        guard !path.contains("${") else {
            throw Problem.pathInvalid
        }
    }

    private static func checkPath(_ path: String) throws {
        guard path.utf8.first == UInt8(ascii: "/") else {
            throw Problem.pathNotAbsolute
        }
        guard path.utf8.count <= maxPathBytes, !path.unicodeScalars.contains(where: DisplayScalar.isControl) else {
            throw Problem.pathInvalid
        }
    }
}
