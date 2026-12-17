// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// A connection that could not be made, or that was lost, to tell the person about.
struct FailureNotice: Identifiable {
    let id: Int
    let target: String
    let failure: ConnectionFailure
    let isLost: Bool
    /// The command that removes the saved key of the server, shown when its key changed.
    var keyRemovalCommand: String?
    /// The jump server the connection failed at, or `nil` if it failed at the destination or had no jump.
    var jumpServer: String?
}

extension WindowAlert {
    /// Says why there is no connection, with OK as the button of Return and Escape, and a button that shows the log, where
    /// `ssh` wrote what it said and how it ended.
    ///
    /// A changed server key has a critical alert with no way to go on: that is fixed outside the app. The app knows the key
    /// changed by comparing the key the server presented with the known hosts, never from what `ssh` wrote, and shows that
    /// key so that it can be compared with the one whoever runs the server gives.
    static func failure(_ notice: FailureNotice, identity: AlertIdentity, context: WindowContext) -> WindowAlert {
        let keyChanged = notice.failure.reason == .hostKeyChanged
        let title: String = if keyChanged, let jump = notice.jumpServer {
            String(localized: "The key of the jump server \(jump) has changed")
        } else if keyChanged {
            String(localized: "The key of \(notice.target) has changed")
        } else if let jump = notice.jumpServer {
            String(localized: "Could not connect to the jump server \(jump)")
        } else if notice.isLost {
            String(localized: "The connection to \(notice.target) was lost")
        } else {
            String(localized: "Could not connect to \(notice.target)")
        }
        let text: String = if keyChanged {
            String(localized: "The server answered with a key that is not the one this Mac has saved for it. It may have been reinstalled, or someone may be standing in between.")
        } else if notice.isLost {
            (Texts.exit(of: notice.failure) ?? String(localized: "ssh ended."))
                + " " + String(localized: "The server pane keeps what it showed, in grey, until you reconnect.")
        } else {
            Texts.connectionFailure(notice.failure)
        }
        let alert = basic(title, text, buttons: [String(localized: "OK"), String(localized: "Show Log")])
        if keyChanged {
            alert.alertStyle = .critical
            // Both parts of the key were checked to be letters, digits and a few signs: nothing in them can mislead.
            let key = notice.failure.presentedKey.map { $0.type + " " + $0.fingerprint }
            if key != nil || notice.keyRemovalCommand != nil {
                alert.accessoryView = AlertAccessory.hosting(ChangedKey(key: key, command: notice.keyRemovalCommand))
            }
        }
        return WindowAlert(alert, identity: identity) { [weak context] index in
            guard let context, index != nil else {
                return
            }
            context.shownFailure = nil
            if index == 1 {
                context.showsLog = true
            }
        }
    }
}

/// The key a server presented, to read and to select, and the command that removes the old one.
private struct ChangedKey: View {
    let key: String?
    let command: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let key {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Key the server presented"))
                        .foregroundStyle(.secondary)
                    Text(verbatim: key)
                        .font(.system(size: NSFont.smallSystemFontSize, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let command {
                Text(String(localized: "Once you know why it changed, remove the old key in Terminal and connect again:"))
                    .fixedSize(horizontal: false, vertical: true)
                CommandBox(command: command)
            }
        }
        .font(.system(size: NSFont.smallSystemFontSize))
        .frame(width: AlertAccessory.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A command to run in Terminal, as it is, with a button that copies it.
private struct CommandBox: View {
    let command: String

    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(verbatim: command)
                .font(.system(size: NSFont.smallSystemFontSize, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = true
            } label: {
                Label(
                    copied ? String(localized: "Copied") : String(localized: "Copy"),
                    systemImage: copied ? "checkmark" : "doc.on.doc"
                )
            }
            .controlSize(.small)
            .help(String(localized: "Copy the command"))
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
    }
}
