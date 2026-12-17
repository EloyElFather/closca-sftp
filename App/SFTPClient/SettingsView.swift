// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// The settings of the app (Command-Comma): the text editor files of the server and scripts open with.
struct SettingsView: View {
    let choice: EditorChoice

    // Asked of macOS when the window shows, not at each drawing.
    @State private var candidates: [URL] = []

    var body: some View {
        // The look of System Settings: the setting in a group, and what it does under it.
        Form {
            Section {
                EditorPicker(candidates: candidates, choice: choice, selection: Binding(
                    get: { choice.chosen },
                    set: { app in
                        if let app {
                            choice.choose(app)
                        }
                    }
                ))
            } footer: {
                Text(String(localized: "Files of the server and scripts open with this editor."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 460)
        // As tall as what it holds: the window of the settings takes the size of its content.
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            candidates = choice.candidates()
        }
    }
}
