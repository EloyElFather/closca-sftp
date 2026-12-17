// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser

/// What the alert of a new item makes: a folder or an empty file.
enum NewItemKind {
    case folder, file

    /// Returns "untitled folder" or "untitled file", or the first with " 2", " 3"… that no row of the folder shows.
    func proposedName(among items: [FileItem]) -> String {
        let base = self == .folder ? String(localized: "untitled folder") : String(localized: "untitled file")
        let taken = Set(items.map(\.displayName))
        guard taken.contains(base) else {
            return base
        }
        var number = 2
        while taken.contains("\(base) \(number)") {
            number += 1
        }
        return "\(base) \(number)"
    }
}

extension WindowAlert {
    /// Asks the name of a new folder or a new empty file, and makes it with that name.
    ///
    /// Nothing is made first to be renamed after: on a server that is two requests, and if the second failed something
    /// nobody asked for would stay. Create is the button of Return, since it changes nothing that exists, and Cancel the
    /// one of Escape; Create does not close the alert: it does so once the item is made, and otherwise says under the
    /// field what is wrong with the name.
    static func newItem(
        _ kind: NewItemKind, side: PaneSide, place: PaneOperations.Place, request: Int, identity: AlertIdentity,
        context: WindowContext
    ) -> WindowAlert {
        let folder = folderName(place.directory)
        let line: String = if side == .local {
            String(localized: "It is created in “\(folder)”, on this Mac.")
        } else if let server = context.serverName {
            String(localized: "It is created in “\(folder)”, on \(Formatting.isolated(server)).")
        } else {
            String(localized: "It is created in “\(folder)”, on the server.")
        }
        let operations = context.operations(side)
        let entry = NameEntry(text: kind.proposedName(among: context.pane(side).items), above: []) { [weak context] in
            context?.canOperate(side) == true
        } use: { name in
            switch kind {
            case .folder:
                await operations.makeDirectory(named: name, at: place)
            case .file:
                await operations.makeFile(named: name, at: place)
            }
        }
        return named(
            kind == .folder ? String(localized: "New Folder") : String(localized: "New File"),
            line, button: String(localized: "Create"), entry: entry, request: request,
            identity: identity, context: context
        )
    }

    /// Renames a row whose name does not show as what it is, in an alert and not in its row.
    ///
    /// What is shown of such a name is not its bytes, so the alert says that the new name is exactly what is typed, and
    /// shows the bytes of the old one. Leaving the text as it is renames nothing.
    static func rename(
        _ row: FileItem, side: PaneSide, place: PaneOperations.Place, request: Int, identity: AlertIdentity,
        context: WindowContext
    ) -> WindowAlert {
        let bytes = NSTextField(wrappingLabelWithString: String(localized: "Bytes: \(row.hexName)"))
        bytes.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        bytes.textColor = .secondaryLabelColor
        bytes.isSelectable = true
        bytes.maximumNumberOfLines = 3
        bytes.cell?.truncatesLastVisibleLine = true
        let operations = context.operations(side)
        let original = row.id
        let entry = NameEntry(text: row.displayName, above: [bytes]) { [weak context] in
            context?.canOperate(side) == true
        } use: { name in
            await operations.rename(original, to: name, at: place)
        }
        return named(
            String(localized: "Rename “\(Formatting.isolated(row.displayName))”"),
            String(localized: "This name has characters that do not show. The new name is exactly what you type."),
            button: String(localized: "Rename"), entry: entry, request: request, identity: identity, context: context
        )
    }

    // An alert with a field for a name, whose first button uses the name and closes the alert only once that worked.
    private static func named(
        _ title: String, _ text: String, button: String, entry: NameEntry, request: Int, identity: AlertIdentity,
        context: WindowContext
    ) -> WindowAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        let made = WindowAlert(
            alert, identity: identity,
            onShow: {
                entry.focus()
            },
            onEnd: {
                entry.detach()
            }
        ) { [weak context] index in
            if index != nil {
                context?.dismissOperationSheet()
            }
        }
        entry.attach(to: alert) { [weak made, weak context] in
            // Done, whatever the window shows now: the alert goes, and so does its request if it is still the one shown.
            if let context, context.shownOperation?.id == request {
                context.dismissOperationSheet()
            }
            made?.end(as: 0)
        }
        return made
    }
}

/// The field of an alert that asks for a name, what is wrong with that name, and the button that uses it.
///
/// The button does not close the alert: it uses the name, and the alert closes only once that worked; otherwise what is
/// wrong shows under the field, small and in red, until the name is typed again. While it works, the button is off.
@MainActor
final class NameEntry: NSObject, NSTextFieldDelegate {
    private let field: NSTextField
    private let problem: NSTextField
    private let stack: AlertStack
    private let canUse: @MainActor () -> Bool
    private let use: @MainActor (String) async -> OperationFailure?
    private weak var alert: NSAlert?
    private var done: (@MainActor () -> Void)?
    private var isWorking = false

    /// Creates the field with a text, under the views given.
    ///
    /// - Parameters:
    ///   - canUse: Tells whether the name can be used now.
    ///   - use: Uses the name, and returns why it could not, or `nil` once it worked.
    init(
        text: String, above: [NSView], canUse: @escaping @MainActor () -> Bool,
        use: @escaping @MainActor (String) async -> OperationFailure?
    ) {
        field = NSTextField(string: text)
        problem = NSTextField(wrappingLabelWithString: "")
        problem.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        problem.textColor = .systemRed
        problem.isSelectable = true
        problem.isHidden = true
        stack = AlertStack(above + [field, problem])
        self.canUse = canUse
        self.use = use
        super.init()
        field.delegate = self
    }

    /// Puts the field under the text of an alert, and makes its first button use the name instead of closing it.
    ///
    /// - Parameter done: Closes the alert once the name was used.
    func attach(to alert: NSAlert, done: @escaping @MainActor () -> Void) {
        self.alert = alert
        self.done = done
        alert.accessoryView = stack
        alert.layout()
        alert.window.initialFirstResponder = field
        if let button = alert.buttons.first {
            button.target = self
            button.action = #selector(useName(_:))
        }
    }

    /// Gives the field the keys, with its whole text selected.
    func focus() {
        field.selectText(nil)
    }

    /// Lets go of what the alert held, once it ended.
    func detach() {
        done = nil
        field.delegate = nil
    }

    @objc private func useName(_ sender: Any?) {
        guard !isWorking else {
            return
        }
        guard canUse() else {
            // The pane let go of the folder, or another operation runs: nothing is tried.
            show(Texts.operationFailure(.placeChanged))
            return
        }
        isWorking = true
        alert?.buttons.first?.isEnabled = false
        let typed = field.stringValue
        Task {
            let failure = await use(typed)
            isWorking = false
            alert?.buttons.first?.isEnabled = true
            if let failure {
                show(Texts.operationFailure(failure))
            } else {
                done?()
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        show(nil)
    }

    // Shows what is wrong under the field, or nothing, and fits the alert to it, keeping where the typing was.
    private func show(_ text: String?) {
        guard problem.isHidden != (text == nil) || problem.stringValue != (text ?? "") else {
            return
        }
        problem.stringValue = text ?? ""
        problem.isHidden = text == nil
        guard let alert else {
            return
        }
        let editor = field.currentEditor()
        let selection = editor?.selectedRange
        stack.relayout()
        alert.layout()
        if editor != nil, alert.window.firstResponder !== field.currentEditor() {
            alert.window.makeFirstResponder(field)
            if let selection {
                field.currentEditor()?.selectedRange = selection
            }
        }
    }
}
