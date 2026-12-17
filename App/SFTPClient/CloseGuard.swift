// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser

/// Something closing a window or quitting would leave behind, asked about before it happens.
@MainActor
struct CloseQuestion: Equatable {
    /// What it is about: a question confirmed once is not asked again for the same close.
    enum Kind: Hashable {
        case running, unsent
    }

    let kind: Kind
    let message: String
    let information: String
    /// The title of the button that closes or quits anyway.
    let confirmTitle: String

    /// An operation, a copy or the upload of a file open for editing runs in a window, and closing it stops it.
    static var runningInWindow: CloseQuestion {
        CloseQuestion(
            kind: .running,
            message: String(localized: "An operation or a copy is running in this window."),
            information: String(localized: "If you close the window, it stops where it is: what is done stays done and the rest is not done. A copy left halfway goes on when the same files are copied again."),
            confirmTitle: String(localized: "Close Anyway")
        )
    }

    /// An operation, a copy or the upload of a file open for editing runs in some window, and quitting stops it.
    static var runningInApp: CloseQuestion {
        CloseQuestion(
            kind: .running,
            message: String(localized: "An operation or a copy is running."),
            information: String(localized: "If you quit, it stops where it is: what is done stays done and the rest is not done. A copy left halfway goes on when the same files are copied again."),
            confirmTitle: String(localized: "Quit Anyway")
        )
    }

    /// Files open for editing hold changes the server does not have; their copies stay on this Mac.
    ///
    /// - Parameter accounts: The accounts of their servers, as `user@host:port`; one is named, several are not.
    static func unsent(count: Int, accounts: [String], quitting: Bool) -> CloseQuestion {
        let information = if accounts.count == 1, let account = accounts.first {
            String(localized: "They stay on this Mac: upload them when you connect to \(Formatting.isolated(account)) again.")
        } else {
            String(localized: "They stay on this Mac: upload them when you connect to their servers again.")
        }
        return CloseQuestion(
            kind: .unsent,
            message: String(localized: "\(count) files have changes not uploaded."),
            information: information,
            confirmTitle: quitting ? String(localized: "Quit") : String(localized: "Close")
        )
    }

    /// Makes the alert of the question, with Cancel first and as the button of Return and Escape.
    func alert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: confirmTitle)
        alert.makeFirstButtonDefault()
        return alert
    }
}

/// Asks before a window closes while closing would leave something behind: an operation, a copy or the upload of a
/// file open for editing, which closing stops, or changes of files open for editing that are not uploaded.
///
/// SwiftUI has no way to keep a window from closing, so the guard stands in front of the window's
/// delegate: it answers whether the window should close, and passes every other message on.
/// Closing is not the default: Return and the first button keep the window.
@MainActor
final class CloseGuard: NSObject, NSWindowDelegate {
    // Read by the messages NSObject sends from any isolation; it is set once, before the guard is the delegate.
    nonisolated(unsafe) private weak var original: NSWindowDelegate?
    private let questions: () -> [CloseQuestion]
    // What the person chose to close anyway, for the close that follows.
    private var confirmed: Set<CloseQuestion.Kind> = []
    // Set while a question shows: the shortcut pressed again does not stack another.
    private var asking = false
    // Set once the window closes.
    private var isClosed = false

    // The guards are kept here: a window holds its delegate weakly.
    private static var guards: [ObjectIdentifier: CloseGuard] = [:]

    private init(original: NSWindowDelegate?, questions: @escaping () -> [CloseQuestion]) {
        self.original = original
        self.questions = questions
    }

    /// Puts a guard in front of the delegate of a window, once.
    static func install(on window: NSWindow, questions: @escaping () -> [CloseQuestion]) {
        guard !(window.delegate is CloseGuard) else {
            return
        }
        let closeGuard = CloseGuard(original: window.delegate, questions: questions)
        guards[ObjectIdentifier(window)] = closeGuard
        window.delegate = closeGuard
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : nil
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        if let question = questions().first(where: { !confirmed.contains($0.kind) }) {
            ask(question, before: window)
            return false
        }
        confirmed = []
        return original?.windowShouldClose?(window) ?? true
    }

    func windowWillClose(_ notification: Notification) {
        isClosed = true
        original?.windowWillClose?(notification)
        if let window = notification.object as? NSWindow {
            Self.guards[ObjectIdentifier(window)] = nil
        }
    }

    private func ask(_ question: CloseQuestion, before window: NSWindow) {
        guard !asking else {
            return
        }
        asking = true
        let alert = question.alert()
        let watch = window.watchSheet(alert.window)
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            MainActor.assumeIsolated {
                watch.end()
                guard let self else {
                    return
                }
                self.asking = false
                guard response == .alertSecondButtonReturn, let window else {
                    self.confirmed = []
                    return
                }
                self.confirmed.insert(question.kind)
                self.closeOnceSheetIsGone(window, tries: Self.closeTries)
            }
        }
    }

    /// How many times closing waits for a sheet still on the window, a twentieth of a second each, before giving up.
    private static let closeTries = 20

    // Closes the window once no sheet is on it: while the alert is still going away, closing does nothing. If it does
    // not close and asks nothing more, what was confirmed is forgotten, so that the next close asks again.
    private func closeOnceSheetIsGone(_ window: NSWindow, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (tries == Self.closeTries ? 0 : 0.05)) { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else {
                    return
                }
                guard let window else {
                    self.confirmed = []
                    return
                }
                if window.attachedSheet != nil, tries > 0 {
                    self.closeOnceSheetIsGone(window, tries: tries - 1)
                    return
                }
                window.performClose(nil)
                if !self.isClosed, !self.asking {
                    self.confirmed = []
                }
            }
        }
    }
}
