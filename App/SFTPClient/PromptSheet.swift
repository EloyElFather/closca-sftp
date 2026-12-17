// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// The sheet of a question `ssh` asks while it connects, with one look for each kind of question.
///
/// What is typed lives only in this sheet: it is handed to the connection, the field is emptied,
/// and it goes with the sheet. An answer only reaches the question it was typed for.
struct PromptSheet: View {
    let target: String
    let question: PromptQuestion
    let connection: ConnectionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(asker, systemImage: question.origin == .jump ? "arrow.triangle.branch" : "network")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            content
        }
        .padding(20)
        .frame(width: 540)
    }

    // Which of the two servers asks: the jump on the way, or the destination. It comes from which ssh asked, never from the text.
    private var asker: String {
        guard let jump = connection.jumpServer else {
            return String(localized: "Connecting to \(target)…")
        }
        if question.origin == .jump {
            return String(localized: "Jump server \(jump), on the way to \(target)")
        }
        return String(localized: "Connecting to \(target) through \(jump)…")
    }

    @ViewBuilder
    private var content: some View {
        switch question.kind {
        case .newHostKey(let host, let keyType, let fingerprint, let otherLines):
            HostKeyQuestion(host: host ?? target, keyType: keyType, fingerprint: fingerprint, otherLines: otherLines) {
                reply($0)
            }
        case .password(let account, let keySetAside):
            TextQuestion(
                label: String(localized: "Password for \(account)"),
                notes: notes(keySetAside: keySetAside, isPassphrase: false),
                allowsEmpty: false,
                remembersInitially: question.offersRemember ? question.remembersByDefault : nil,
                useSaved: question.offersSaved ? { reply(.useSaved) } : nil,
                answer: answer
            )
        case .passphrase(let keyPath):
            TextQuestion(
                label: String(localized: "Passphrase for key \(keyPath)"),
                notes: notes(keySetAside: false, isPassphrase: true),
                allowsEmpty: true,
                remembersInitially: question.offersRemember ? question.remembersByDefault : nil,
                useSaved: question.offersSaved ? { reply(.useSaved) } : nil,
                answer: answer
            )
        case .server(let lines):
            TextQuestion(
                header: String(localized: "The server asks:"),
                lines: Self.joined(lines.lines(saying:)),
                label: String(localized: "Answer for the server"),
                notes: notes(keySetAside: false, isPassphrase: false),
                canReveal: true,
                allowsEmpty: true,
                answer: answer
            )
        case .unknown(let lines):
            TextQuestion(
                header: String(localized: "ssh asks:"),
                lines: Self.joined(lines.lines(saying:)),
                label: String(localized: "Answer for ssh"),
                notes: notes(keySetAside: false, isPassphrase: false),
                canReveal: true,
                allowsEmpty: true,
                answer: answer
            )
        case .confirmation(let lines):
            ConfirmationQuestion(lines: Self.joined(lines.lines(saying:))) {
                reply($0)
            }
        }
    }

    private func notes(keySetAside: Bool, isPassphrase: Bool) -> [String] {
        var notes: [String] = []
        if let notice = question.notice {
            notes.append(Texts.savedSecretNotice(notice, isPassphrase: isPassphrase))
        }
        // The notice already says that the saved one was not accepted.
        if question.attempt > 1, question.notice != .savedNotAccepted {
            notes.append(String(localized: "Not accepted, try again."))
        }
        if keySetAside {
            notes.append(String(localized: "The key was set aside because its passphrase was left empty."))
        }
        return notes
    }

    // What was typed, kept in the keychain once in if the person chose so, or nil to give the connection up.
    private func answer(_ text: String?, remembering: Bool) {
        guard let text else {
            reply(.cancel)
            return
        }
        reply(remembering ? .textToRemember(text) : .text(text))
    }

    private func reply(_ reply: ConnectionModel.Reply) {
        connection.answer(reply, to: question.id)
    }

    // Joins the lines of a question, with the one that says how many were left out in its place.
    private static func joined(_ lines: (_ note: (Int) -> String) -> [String]) -> String {
        lines { String(localized: "(\($0) lines not shown)") }.joined(separator: "\n")
    }
}

/// Whether to trust the key of a server this Mac does not know.
///
/// Cancel is the default button: Return and Escape both cancel, so trusting takes going to its button.
private struct HostKeyQuestion: View {
    let host: String
    let keyType: String
    let fingerprint: String
    let otherLines: [String]
    let reply: (ConnectionModel.Reply) -> Void

    @FocusState private var cancelFocused: Bool

    var body: some View {
        Text(String(localized: "Trust the key of \(host)?"))
            .font(.headline)
            .lineLimit(2)
        Text(String(localized: "This Mac has not connected to this server before. Compare the fingerprint with the one the server should have before trusting it."))
            .fixedSize(horizontal: false, vertical: true)
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
            GridRow {
                Text(String(localized: "Key"))
                    .foregroundStyle(.secondary)
                Text(keyType)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
            GridRow {
                Text(String(localized: "Fingerprint"))
                    .foregroundStyle(.secondary)
                // On one line: wrapped, it would get a hyphen that is not part of it.
                Text(fingerprint)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        if !otherLines.isEmpty {
            VerbatimLines(text: otherLines.joined(separator: "\n"))
                .foregroundStyle(.secondary)
        }
        HStack {
            Spacer()
            Button(String(localized: "Trust")) {
                reply(.accept)
            }
            Button(String(localized: "Cancel")) {
                reply(.cancel)
            }
            .keyboardShortcut(.defaultAction)
            .focused($cancelFocused)
        }
        // With keyboard navigation on, the first button would take the focus, and Space would press it.
        .defaultFocus($cancelFocused, true)
        .background(EscapeKey { reply(.cancel) })
    }
}

/// A question answered with text: a password, a passphrase, or what the server or `ssh` asks.
///
/// The label that says who asks sits right above the field, where text from the server cannot push it out of sight.
private struct TextQuestion: View {
    var header: String?
    var lines: String?
    let label: String
    let notes: [String]
    var canReveal = false
    let allowsEmpty: Bool
    // Whether the box to keep what is typed in the keychain shows, and how it starts; nil: it does not show.
    var remembersInitially: Bool?
    // Answers with the secret saved for the account; nil: the question does not offer it.
    var useSaved: (() -> Void)?
    // The text typed and whether to keep it, or nil to give the connection up.
    let answer: (String?, Bool) -> Void

    @State private var text = ""
    @State private var reveals = false
    @State private var remembers = false
    @FocusState private var focused: Bool

    var body: some View {
        if let header {
            Text(header)
                .font(.headline)
        }
        if let lines {
            VerbatimLines(text: lines)
        }
        ForEach(notes, id: \.self) { note in
            Label(note, systemImage: "exclamationmark.circle")
                .foregroundStyle(.orange)
        }
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .lineLimit(2)
                .truncationMode(.middle)
            HStack(spacing: 6) {
                field
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit(submit)
                if canReveal {
                    Button {
                        reveals.toggle()
                        focused = true
                    } label: {
                        Image(systemName: reveals ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(reveals ? String(localized: "Hide what is typed") : String(localized: "Show what is typed"))
                }
            }
            if remembersInitially != nil {
                Toggle(String(localized: "Remember in Keychain"), isOn: $remembers)
                    .toggleStyle(.checkbox)
            }
        }
        HStack {
            // Never the default button: Return always sends what is typed.
            if let useSaved {
                Button(String(localized: "Use Saved")) {
                    text = ""
                    useSaved()
                }
                .keyboardShortcut("u", modifiers: .command)
            }
            Spacer()
            Button(String(localized: "Cancel")) {
                text = ""
                answer(nil, false)
            }
            .keyboardShortcut(.cancelAction)
            Button(String(localized: "Continue"), action: submit)
                .keyboardShortcut(.defaultAction)
                .disabled(!allowsEmpty && text.isEmpty)
        }
        .onAppear {
            remembers = remembersInitially ?? false
            focused = true
        }
    }

    @ViewBuilder
    private var field: some View {
        if reveals {
            TextField(text: $text, prompt: Text(verbatim: "")) { Text(label) }
        } else {
            SecureField(text: $text, prompt: Text(verbatim: "")) { Text(label) }
        }
    }

    private func submit() {
        guard allowsEmpty || !text.isEmpty else {
            return
        }
        let typed = text
        text = ""
        answer(typed, remembersInitially != nil && remembers)
    }
}

/// A question of `ssh` answered with a yes or a no, where no is the default.
private struct ConfirmationQuestion: View {
    let lines: String
    let reply: (ConnectionModel.Reply) -> Void

    @FocusState private var declineFocused: Bool

    var body: some View {
        Text(String(localized: "ssh asks:"))
            .font(.headline)
        VerbatimLines(text: lines)
        HStack {
            Spacer()
            Button(String(localized: "Allow")) {
                reply(.accept)
            }
            Button(String(localized: "Don't Allow")) {
                reply(.decline)
            }
            .keyboardShortcut(.defaultAction)
            .focused($declineFocused)
        }
        // With keyboard navigation on, the first button would take the focus, and Space would press it.
        .defaultFocus($declineFocused, true)
        .background(EscapeKey { reply(.decline) })
    }
}

/// Lines written by `ssh` or the server, shown as they are: fixed-width and never wrapped,
/// so that no line break or hyphen appears that the text does not have. Long lines scroll sideways.
private struct VerbatimLines: View {
    let text: String

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 220)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Answers the Escape key of a sheet whose default button is not Cancel.
struct EscapeKey: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(verbatim: "") }
            .keyboardShortcut(.cancelAction)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}
