// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser

/// The models of the windows that are open, so that quitting can give up every connection first.
@MainActor
enum OpenWindows {
    private static var models: [ObjectIdentifier: WindowModel] = [:]

    static func add(_ model: WindowModel) {
        models[ObjectIdentifier(model)] = model
    }

    static func remove(_ model: WindowModel) {
        models[ObjectIdentifier(model)] = nil
    }

    /// Tells whether quitting would stop something in some window: an operation, a copy, or the upload of a file open for editing.
    static var interruptsOnQuitting: Bool {
        models.values.contains { $0.interruptsOnClosing }
    }

    /// The files open for editing, in every window, that hold changes not uploaded.
    static var unsentFiles: [OpenFiles.Row] {
        models.values.flatMap { $0.openFiles.rows.filter(\.hasChanges) }
    }

    /// Closes every window's connection at once, and returns once no `ssh` of the app is left.
    static func closeAll() async {
        let open = Array(models.values)
        await withTaskGroup(of: Void.self) { group in
            for model in open {
                group.addTask {
                    await model.close()
                }
            }
        }
        models.removeAll()
    }
}

/// Asks before quitting while an operation, a copy or the upload of a file open for editing runs, or while files open
/// for editing hold changes not uploaded, and waits, when the app quits, until every connection has been given up and
/// its `ssh` is gone.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quitting is not the default: Return and Escape keep the app open.
        if OpenWindows.interruptsOnQuitting, CloseQuestion.runningInApp.alert().runModal() != .alertSecondButtonReturn {
            return .terminateCancel
        }
        let unsent = OpenWindows.unsentFiles
        if !unsent.isEmpty {
            let question = CloseQuestion.unsent(count: unsent.count, accounts: Set(unsent.map(\.account)).map(\.text), quitting: true)
            guard question.alert().runModal() == .alertSecondButtonReturn else {
                return .terminateCancel
            }
        }
        Task {
            await OpenWindows.closeAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
