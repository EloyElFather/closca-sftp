// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser

extension WindowAlert {
    /// The most names the question before deleting lists; the rest are counted.
    static let namesShown = 10

    /// Asks before deleting for good: what, from where, and that it cannot be undone.
    ///
    /// Cancel is the button of Return and Escape, and Delete is red. Command-Delete confirms too, but only as a new press:
    /// the Delete key has to have been let go after the alert appeared, and a key held down that repeats does not count.
    /// Otherwise holding Command-Delete a moment too long would open the alert and confirm it. If the pane can no longer
    /// operate when the person confirms, nothing is deleted.
    static func delete(
        _ rows: [FileItem], side: PaneSide, noTrash: Bool, place: PaneOperations.Place, identity: AlertIdentity,
        context: WindowContext
    ) -> WindowAlert {
        let single = rows.count == 1 ? rows.first.map { Formatting.isolated($0.displayName) } : nil
        let title: String
        if noTrash || side == .local {
            title = single.map { String(localized: "Delete “\($0)” for good?") } ?? String(localized: "Delete \(rows.count) items for good?")
        } else if let name = context.serverName {
            let server = Formatting.isolated(name)
            title = single.map { String(localized: "Delete “\($0)” from \(server)?") }
                ?? String(localized: "Delete \(rows.count) items from \(server)?")
        } else {
            title = single.map { String(localized: "Delete “\($0)” from the server?") }
                ?? String(localized: "Delete \(rows.count) items from the server?")
        }
        // Where: the title names the server, or says it is this Mac.
        var sentences = [
            side == .remote
                ? String(localized: "In “\(folderName(place.directory))”.")
                : String(localized: "In “\(folderName(place.directory))”, on this Mac."),
        ]
        if noTrash {
            sentences.append(String(localized: "This disk has no Trash."))
        }
        // A folder says that what it holds goes too, and so does a row whose kind the server did not say, which is
        // emptied if it turns out to be a folder; a link does not, because the link alone is deleted.
        if rows.count == 1, let row = rows.first {
            switch row.kind {
            case .directory:
                sentences.append(String(localized: "It is deleted with everything in it."))
            case .unknown:
                sentences.append(String(localized: "If it is a folder, it is deleted with everything in it."))
            case .file, .link, .other:
                break
            }
        }
        sentences.append(String(localized: "This cannot be undone."))
        let alert = basic(
            title, sentences.joined(separator: " "), buttons: [String(localized: "Cancel"), String(localized: "Delete")], destructive: 1
        )
        // One row is named in the title already; several are listed under the text.
        if rows.count > 1 {
            alert.accessoryView = AlertAccessory.names(rows.prefix(namesShown).map(line), more: rows.count - namesShown)
        }
        let keys = DeleteKeyWatcher()
        let names = Set(rows.map(\.id))
        return WindowAlert(
            alert, identity: identity,
            onShow: { [weak alert] in
                keys.window = alert?.window
                keys.start {
                    alert?.buttons.last?.performClick(nil)
                }
            },
            onEnd: {
                keys.stop()
            }
        ) { [weak context] index in
            guard let context, let index else {
                return
            }
            context.dismissOperationSheet()
            if index == 1, context.canOperate(side) {
                context.confirmDelete(names, side: side, place: place)
            }
        }
    }

    // A row as the list of what is deleted names it: a folder says that what it holds goes too.
    private static func line(for row: FileItem) -> String {
        let name = Formatting.isolated(row.displayName)
        switch row.kind {
        case .directory:
            return String(localized: "\(name), and everything in it")
        case .unknown:
            return String(localized: "\(name), and everything in it if it is a folder")
        case .file, .link, .other:
            return name
        }
    }
}

/// Watches the Delete key while an alert is up, and tells a new press of Command-Delete in its window.
@MainActor
final class DeleteKeyWatcher {
    /// The window of the alert: keys of other windows are not looked at.
    weak var window: NSWindow?
    private var monitor: Any?
    // Whether the Delete key has been seen up since the alert appeared.
    private var released = false

    /// The code of the Delete key, the one left of Return on a Mac keyboard.
    private static let deleteKey: UInt16 = 51

    func start(onConfirm: @escaping @MainActor () -> Void) {
        guard monitor == nil else {
            return
        }
        // A Delete key already up when the alert appears has been let go.
        released = !CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(Self.deleteKey))
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            let swallowed = MainActor.assumeIsolated { self?.handle(event, onConfirm: onConfirm) ?? false }
            return swallowed ? nil : event
        }
    }

    // Returns whether the event is taken here and goes no further.
    private func handle(_ event: NSEvent, onConfirm: @MainActor () -> Void) -> Bool {
        guard event.keyCode == Self.deleteKey, let window, event.window === window else {
            return false
        }
        if event.type == .keyUp {
            released = true
            return false
        }
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else {
            return false
        }
        // The press that opened the alert, and its repeats, are swallowed and confirm nothing.
        if released, !event.isARepeat {
            onConfirm()
        }
        return true
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }
}
