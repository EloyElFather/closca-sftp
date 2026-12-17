// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser

/// The alert of AppKit for a question about files of the server open for editing, and the answer of each of its buttons.
///
/// The button that loses nothing goes first, as the button of Return and of Escape; the one exception is «Upload Again»
/// once an upload was cut, which takes Return, and then «Don't Upload» takes Escape. Either way the button that loses
/// nothing has the keys first, for Space with keyboard navigation on. What loses something says what.
@MainActor
struct OpenFileAlert {
    let alert: NSAlert
    /// The answer of each button, in the order they were added.
    private let answers: [OpenFiles.Answer]

    private struct Choice {
        let title: String
        let answer: OpenFiles.Answer
        /// Marks in red what loses something on this Mac for good, as macOS does; replacing on the server is plain, as in the Finder.
        var destructive = false
    }

    /// Makes the alert of a question.
    ///
    /// - Parameter place: Where on the server the file asked about is, said first in the text; `nil` for none.
    init(_ question: OpenFiles.Question, editingProblem: String?, place: String? = nil) {
        let cancel = Choice(title: String(localized: "Cancel"), answer: .keep)
        let ok = Choice(title: String(localized: "OK"), answer: .keep)
        let dontUpload = Choice(title: String(localized: "Don't Upload"), answer: .keep)
        let download = Choice(title: String(localized: "Download to Mac"), answer: .downloadToMac)
        var title: String
        var text: String?
        var choices: [Choice]
        var accessory: NSView?
        var returnIsFirst = true
        switch question {
        case .confirmOpen(let count, let bytes):
            title = String(localized: "Open \(count) files?")
            text = bytes.map { String(localized: "They take \(Formatting.bytes($0)) in all.") }
                ?? String(localized: "Some sizes are not known: each file is downloaded up to \(Formatting.bytes(OpenRule.askAboveBytes)).")
            choices = [cancel, Choice(title: String(localized: "Open"), answer: .go)]
        case .cannotOpen(let name, let refusal):
            title = String(localized: "“\(Self.shown(name))” was not opened.")
            text = Texts.openRefusal(refusal)
            // A name or a kind the app refuses, the queue refuses too: downloading it is offered only for what is not text.
            choices = refusal == .notText ? [cancel, download] : [ok]
        case .tooLarge(let name, let size):
            title = String(localized: "“\(Self.shown(name))” is larger than its row showed.")
            text = size.map { String(localized: "The server now gives \(Formatting.bytes($0)).") }
                ?? String(localized: "The server did not say how large it is.")
            choices = [cancel, download] + (size == nil ? [] : [Choice(title: String(localized: "Open Anyway"), answer: .go)])
        case .editingUnavailable:
            title = String(localized: "Files of the server cannot be opened here.")
            text = editingProblem
            choices = [cancel, download]
        case .tooMany(let count):
            title = String(localized: "\(count) files were not opened.")
            text = String(localized: "A window keeps \(OpenFiles.mostOpen) files open at most.")
            choices = [ok]
        case .changedOnServer(let name, let mine, let theirs):
            title = String(localized: "“\(Self.shown(name))” changed on the server.")
            text = String(localized: "Replacing it with your copy loses what was changed there.")
            choices = [dontUpload, Choice(title: String(localized: "Replace on the Server"), answer: .go)]
            accessory = Self.compared(
                name,
                [(String(localized: "When you opened it"), mine.size, mine.times?.modified),
                 (String(localized: "On the server now"), theirs.size, theirs.times?.modified)]
            )
        case .goneFromServer(let name):
            title = String(localized: "“\(Self.shown(name))” is no longer on the server.")
            text = String(localized: "Created again, it has its old permissions and your user as owner.")
            choices = [dontUpload, Choice(title: String(localized: "Create Again"), answer: .go)]
        case .notAFile(let name):
            title = String(localized: "“\(Self.shown(name))” is now a link or a folder on the server.")
            text = String(localized: "It is never uploaded over, and Upload on Save is off for it.")
            choices = [ok]
        case .cutShort(let name):
            title = String(localized: "The upload of “\(Self.shown(name))” was cut.")
            text = String(localized: "The file on the server may be incomplete.")
            choices = [Choice(title: String(localized: "Upload Again"), answer: .go), dontUpload]
            returnIsFirst = false
        case .emptied(let name):
            title = String(localized: "“\(Self.shown(name))” is empty on this Mac.")
            text = String(localized: "Uploading it empties the file on the server.")
            choices = [dontUpload, Choice(title: String(localized: "Upload Empty"), answer: .go)]
        case .otherKey(_, let keyKnown):
            if keyKnown {
                title = String(localized: "The server presents another key.")
                text = String(localized: "Upload to it only if you know why its key changed.")
            } else {
                title = String(localized: "The key of the server is not known.")
                text = String(localized: "This connection could not tell whether it is the same server.")
            }
            choices = [dontUpload, Choice(title: String(localized: "Upload Anyway"), answer: .go)]
        case .discard(let name):
            title = String(localized: "Discard the changes of “\(Self.shown(name))”?")
            text = String(localized: "Its copy is deleted with what was not uploaded.")
            choices = [cancel, Choice(title: String(localized: "Discard Changes"), answer: .go, destructive: true)]
        case .newerOnServer(let name, let unsent, let size):
            title = String(localized: "“\(Self.shown(name))” changed on the server since you opened it.")
            let openMine = Choice(title: String(localized: "Open My Copy"), answer: .keep)
            let newSize = size.map { String(localized: "The server now gives \(Formatting.bytes($0)).") }
                ?? String(localized: "The server did not say how large it is.")
            if unsent {
                text = newSize + " " + String(localized: "Your copy has changes not uploaded, so it opens as it is.")
                choices = [openMine]
            } else {
                text = newSize + " " + String(localized: "Downloading the new one replaces your copy: close it in the editor first.")
                choices = [openMine, Choice(title: String(localized: "Download the New One"), answer: .go)]
            }
        case .openElsewhere(let name):
            title = String(localized: "“\(Self.shown(name))” is open in another window.")
            text = String(localized: "Use it there.")
            choices = [ok]
        }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = [place, text].compactMap { $0 }.joined(separator: " ")
        for choice in choices {
            alert.addButton(withTitle: choice.title).hasDestructiveAction = choice.destructive
        }
        alert.accessoryView = accessory
        if returnIsFirst {
            alert.makeFirstButtonDefault()
        } else if alert.buttons.count > 1 {
            alert.buttons[1].keyEquivalent = "\u{1b}"
            // Space presses the button with the keys: never the one that uploads over the server.
            alert.window.initialFirstResponder = alert.buttons[1]
        }
        self.alert = alert
        answers = choices.map(\.answer)
    }

    /// The answer of the button the alert ended with; `nil` when it ended without one.
    func answer(for response: NSApplication.ModalResponse) -> OpenFiles.Answer? {
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return answers.indices.contains(index) ? answers[index] : nil
    }

    // A name of the server as it is shown, laid out on its own.
    private static func shown(_ name: FileItem.ID) -> String {
        Formatting.isolated(DisplayName.text(for: name.bytes).text)
    }

    // The files compared, side by side under the text, as the Finder shows a file that already exists: the icon of
    // their kind, what each is, its size and its date.
    private static func compared(_ name: FileItem.ID, _ files: [(label: String, size: UInt64?, modified: UInt32?)]) -> NSView {
        ComparedFiles.view(
            icon: Formatting.icon(forName: DisplayName.text(for: name.bytes).text),
            files.map { file in
                ComparedFile(label: file.label, size: file.size, modified: file.modified.map { Date(timeIntervalSince1970: TimeInterval($0)) })
            }
        )
    }
}
