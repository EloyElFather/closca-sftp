// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Observation

extension NSWindow {
    /// Starts watching a sheet of AppKit this window shows, until the watch is ended when the sheet is answered.
    ///
    /// While it lasts, the menus know the window is covered (as they do for a sheet of SwiftUI), and the sheet has the
    /// keys: one that shows while another is still going away can be left without them, and they stay with this window,
    /// where typing selects rows. It looks at once, a few times while a sheet comes and goes, and each time this window
    /// takes the keys or a sheet of it ends.
    func watchSheet(_ sheet: NSWindow) -> SheetWatch {
        let watch = SheetWatch(window: self, sheet: sheet)
        watch.start()
        return watch
    }
}

/// The windows that have a sheet of AppKit on them, as SwiftUI sees them: the menus of such a window do nothing.
@MainActor
@Observable
final class CoveredWindows {
    static let shared = CoveredWindows()

    // How many sheets each window has on it or waiting for it.
    private var sheets: [ObjectIdentifier: Int] = [:]

    /// Tells whether a window has a sheet of AppKit on it, or waiting for it.
    func covers(_ window: NSWindow?) -> Bool {
        window.map { sheets[ObjectIdentifier($0), default: 0] > 0 } ?? false
    }

    fileprivate func add(_ window: ObjectIdentifier) {
        sheets[window, default: 0] += 1
    }

    fileprivate func remove(_ window: ObjectIdentifier) {
        let left = sheets[window, default: 0] - 1
        sheets[window] = left > 0 ? left : nil
    }
}

/// A sheet of AppKit on a window, from the moment it is begun until it is answered: the window is covered, and the
/// sheet keeps the keys.
@MainActor
final class SheetWatch {
    private weak var window: NSWindow?
    private weak var sheet: NSWindow?
    private let windowID: ObjectIdentifier
    private var tokens: [any NSObjectProtocol] = []
    private var hasEnded = false

    /// The moments after each change it looks again, in seconds: a sheet takes about a fifth of a second to come or go.
    private static let looks: [TimeInterval] = [0, 0.1, 0.25, 0.5, 1]

    fileprivate init(window: NSWindow, sheet: NSWindow) {
        self.window = window
        self.sheet = sheet
        windowID = ObjectIdentifier(window)
    }

    // Holds itself through its observers until it ends.
    fileprivate func start() {
        CoveredWindows.shared.add(windowID)
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification, NSWindow.willCloseNotification] {
            let closes = name == NSWindow.willCloseNotification
            tokens.append(center.addObserver(forName: name, object: window, queue: .main) { [self] _ in
                MainActor.assumeIsolated {
                    if closes {
                        end()
                    } else {
                        lookSoon()
                    }
                }
            })
        }
        lookSoon()
    }

    /// Ends the watch, once the sheet was answered or its window closed: the window takes its menus back.
    func end() {
        guard !hasEnded else {
            return
        }
        hasEnded = true
        CoveredWindows.shared.remove(windowID)
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
        tokens = []
    }

    private func lookSoon() {
        for delay in Self.looks {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    self?.look()
                }
            }
        }
    }

    // Gives the sheet the keys when the window under it has them instead.
    private func look() {
        guard !hasEnded, let window, let sheet else {
            return
        }
        if sheet.sheetParent === window, sheet.isVisible, !sheet.isKeyWindow, window.isKeyWindow {
            sheet.makeKey()
        }
    }
}
