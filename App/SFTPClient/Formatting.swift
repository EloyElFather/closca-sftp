// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import UniformTypeIdentifiers

/// Turns the numbers of a row into text, and its kind and name into an icon.
@MainActor
enum Formatting {
    /// The text shown where there is no value.
    static let missing = "—"

    /// Returns the size as the Finder writes it, or a dash for a directory and for a size that is not known.
    static func size(of item: FileItem) -> String {
        guard !item.opensAsDirectory, let size = item.size else {
            return missing
        }
        return Int64(clamping: size).formatted(.byteCount(style: .file))
    }

    /// Returns the date of the last change in the format of the system, or a dash.
    static func modified(of item: FileItem) -> String {
        guard let seconds = item.modified else {
            return missing
        }
        return Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .numeric, time: .shortened)
    }

    /// Returns the mode as `ls -l` writes it, or a dash.
    static func permissions(of item: FileItem) -> String {
        item.permissions.map(FileMode.symbolic) ?? missing
    }

    /// Returns the owner and group of a row: their numbers, which are all SFTP v3 gives, and on this Mac their names too.
    static func owner(of item: FileItem, onThisMac: Bool) -> String {
        guard let owner = item.owner else {
            return missing
        }
        let user = owner.userID
        let group = owner.groupID
        guard onThisMac else {
            return "\(user):\(group)"
        }
        let userName = getpwuid(user).map { String(cString: $0.pointee.pw_name) }
        let groupName = getgrgid(group).map { String(cString: $0.pointee.gr_name) }
        return "\(userName.map { "\($0) " } ?? "")(\(user)), \(groupName.map { "\($0) " } ?? "")(\(group))"
    }

    /// Returns a number of bytes as the Finder writes it.
    static func bytes(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(.byteCount(style: .file))
    }

    /// Returns a part and its total, as the Finder writes bytes, both in the unit of the total: «0 bytes» and «14 bytes»,
    /// never «0 kB» of «14 bytes».
    static func bytes(_ part: UInt64, of total: UInt64) -> (part: String, total: String) {
        let unit: ByteCountFormatStyle.Units = switch total {
        case ..<1_000: .bytes
        case ..<1_000_000: .kb
        case ..<1_000_000_000: .mb
        case ..<1_000_000_000_000: .gb
        case ..<1_000_000_000_000_000: .tb
        default: .pb
        }
        let style = ByteCountFormatStyle(style: .file, allowedUnits: unit, spellsOutZero: false)
        return (Int64(clamping: part).formatted(style), Int64(clamping: total).formatted(style))
    }

    /// Returns a speed, in bytes a second.
    static func speed(_ bytesPerSecond: Double) -> String {
        let bytes = bytes(UInt64(min(max(0, bytesPerSecond), 1e18)))
        return String(localized: "\(bytes)/s")
    }

    /// Returns a time left in its largest unit only: "2 h", "1 min", "20 s".
    static func timeLeft(_ seconds: Double) -> String {
        Duration.seconds(min(max(1, seconds.rounded(.up)), 3_600_000))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 1))
    }

    /// Wraps text in marks that lay it out left to right on its own: a name with Hebrew or Arabic
    /// letters inside a sentence can then neither turn around nor move the words of the sentence.
    static func isolated(_ text: String) -> String {
        "\u{2066}" + text + "\u{2069}"
    }

    /// Gives the last name of a path as it is shown, or the path itself when it has none (the root).
    /// A name never holds a slash, so what follows the last one is a whole name.
    static func lastName(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), path.index(after: slash) < path.endIndex else {
            return path
        }
        return String(path[path.index(after: slash)...])
    }

    // Icons of the system, kept by extension: asking for one costs a few milliseconds.
    // A server chooses the extensions, so both lists start over once this many are kept.
    private static let iconLimit = 512
    private static var iconsByExtension: [String: NSImage] = [:]
    private static var badged: [String: NSImage] = [:]

    /// Returns the icon of a row: the system one for its kind and extension, with a mark for a link or a warning.
    static func icon(for item: FileItem) -> NSImage {
        let base: NSImage
        let isLink = item.kind == .link
        switch item.kind {
        case .directory:
            base = systemIcon(for: .folder, key: "/folder")
        case .link where item.linkTarget == .directory:
            base = systemIcon(for: .folder, key: "/folder")
        case .link where item.linkTarget == .broken:
            base = systemIcon(for: .item, key: "/item")
        case .other:
            base = systemIcon(for: .item, key: "/item")
        case .file, .unknown, .link:
            let fileExtension = item.fileExtension?.lowercased()
            let type = fileExtension.flatMap { UTType(filenameExtension: $0) } ?? .data
            base = systemIcon(for: type, key: fileExtension ?? "")
        }
        let isBroken = isLink && item.linkTarget == .broken
        let warns = !item.warnings.isEmpty
        guard isLink || warns else {
            return base
        }
        let key = "\(ObjectIdentifier(base).hashValue) \(isLink) \(isBroken) \(warns)"
        if let image = badged[key] {
            return image
        }
        let image = badge(base, link: isLink, broken: isBroken, warning: warns)
        badged[key] = image
        return image
    }

    /// Returns the icon of the system for the kind of a file, by the extension of its name as it is shown.
    ///
    /// Only an extension a row would have counts: up to 16 ASCII letters, digits, `+`, `-` and `_` after a dot that
    /// neither starts the name nor ends it.
    static func icon(forName name: String) -> NSImage {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+-_".unicodeScalars)
        var fileExtension: String?
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let tail = name[name.index(after: dot)...].unicodeScalars
            if !tail.isEmpty, tail.count <= FileItem.maxExtensionLength, tail.allSatisfy(allowed.contains) {
                fileExtension = String(String.UnicodeScalarView(tail)).lowercased()
            }
        }
        let type = fileExtension.flatMap { UTType(filenameExtension: $0) } ?? .data
        return systemIcon(for: type, key: fileExtension ?? "")
    }

    /// Returns a date as the Finder writes a recent one: «today 17:42», «yesterday 9:15», or the short date before.
    static func shortDate(_ date: Date) -> String {
        relativeDates.string(from: date)
    }

    private static let relativeDates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private static func systemIcon(for type: UTType, key: String) -> NSImage {
        if let icon = iconsByExtension[key] {
            return icon
        }
        if iconsByExtension.count >= iconLimit {
            // The marked icons go too: they are kept by the identity of the icon under the mark.
            iconsByExtension.removeAll()
            badged.removeAll()
        }
        let icon = NSWorkspace.shared.icon(for: type)
        iconsByExtension[key] = icon
        return icon
    }

    // Draws the base icon with an arrow at its lower left for a link, red if the link is broken,
    // and a warning sign at its upper right.
    private static func badge(_ base: NSImage, link: Bool, broken: Bool, warning: Bool) -> NSImage {
        let size = NSSize(width: 32, height: 32)
        return NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: broken ? 0.5 : 1)
            if link {
                let corner = NSRect(x: 0, y: 0, width: rect.width * 0.5, height: rect.height * 0.5)
                NSColor.white.setFill()
                NSBezierPath(roundedRect: corner.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3).fill()
                symbol("arrow.up.right", color: broken ? .systemRed : .black)?
                    .draw(in: corner.insetBy(dx: 3, dy: 3))
            }
            if warning {
                let corner = NSRect(x: rect.width * 0.5, y: rect.height * 0.5, width: rect.width * 0.5, height: rect.height * 0.5)
                symbol("exclamationmark.triangle.fill", color: .systemYellow)?.draw(in: corner)
            }
            return true
        }
    }

    private static func symbol(_ name: String, color: NSColor) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
    }
}

extension NSAlert {
    /// Makes the first button, the one that changes nothing, the button of Return, and the one that has the keys first.
    ///
    /// AppKit gives a button titled «Cancel» the key Escape, which leaves no button for Return; the alerts of the app
    /// put Cancel first so that Return never goes on by mistake. With keyboard navigation on, AppKit gives the keys to
    /// the last button, the one that acts, and Space would press it.
    func makeFirstButtonDefault() {
        buttons.first?.keyEquivalent = "\r"
        window.initialFirstResponder = buttons.first
        // A button takes one key only: Escape presses Cancel too while the alert shows.
        let token = MonitorToken()
        token.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, token] event in
            guard let self else {
                token.remove()
                return event
            }
            guard event.keyCode == 53, window.isVisible, event.window === window else {
                return event
            }
            buttons.first?.performClick(nil)
            token.remove()
            return nil
        }
    }
}

/// The local event monitor an alert installs, removed once.
@MainActor
private final class MonitorToken {
    var monitor: Any?

    func remove() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }
}
