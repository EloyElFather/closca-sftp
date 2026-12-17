// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// Opens a window as a tab of the window in front, which a plain new window does not do.
///
/// The tab bar's + button does it because AppKit adds the window it gets to the tab group;
/// a menu that asks for a window gets a window of its own. So the window that asks is kept,
/// and the next window to appear joins its tabs.
@MainActor
enum TabRequest {
    /// How long a new tab has to appear to take the entry it was asked for; a later window takes none.
    private static let pendingLifetime: TimeInterval = 5

    private static weak var parent: NSWindow?
    // The entry the next window connects to, and when it was asked for.
    private static var pending: (entry: ServerEntry, asked: Date)?

    /// Opens a new window and makes it a tab of a window, or of the window in front if none is given.
    ///
    /// - Parameter entry: What the new tab connects to as it appears; `nil` for a tab with the list of servers.
    static func open(besides window: NSWindow?, with openWindow: OpenWindowAction, connectingTo entry: ServerEntry? = nil) {
        parent = window ?? NSApp.keyWindow
        pending = entry.map { ($0, Date()) }
        openWindow(id: WindowView.sceneID)
    }

    /// Takes the entry a window that has just appeared connects to, if a tab was asked for one a moment ago.
    ///
    /// A window that appears later, such as one Command-N opens, takes nothing: it starts with the list.
    static func takePendingEntry() -> ServerEntry? {
        defer { pending = nil }
        guard let pending, Date().timeIntervalSince(pending.asked) < pendingLifetime else {
            return nil
        }
        return pending.entry
    }

    /// Puts a window that has just appeared among the tabs of the window that asked for it, if one did.
    static func place(_ window: NSWindow) {
        guard let parent, parent !== window else {
            return
        }
        self.parent = nil
        parent.addTabbedWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
    }
}

/// Tells once which window a view has been put in.
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let onWindow else {
                return
            }
            self.onWindow = nil
            onWindow(window)
        }
    }
}
