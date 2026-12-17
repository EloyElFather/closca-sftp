// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import Darwin
import os
import SwiftUI

@main
struct SFTPClientApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    // The servers every window picks from: one for the whole app.
    private let catalog: ServerCatalog

    // The text editor files of the server and scripts open with: one for the whole app.
    private let editors = EditorChoice()

    // Why files of the server cannot be opened in this app, when the folder of their copies cannot be used.
    private let editingProblem: String?

    init() {
        // Help shows after 0.4 s and not the second of the system: what a button does should come at once.
        // Registered, not saved: it is only this app's starting value, and a value the person set wins.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 400])
        let editing = Self.makeEditing()
        editingProblem = editing.problem
        let catalog = Self.makeCatalog(editing: editing.store)
        self.catalog = catalog
        Task { await catalog.start() }
        if let store = editing.store {
            Self.sweepEveryHour(store)
        }
    }

    var body: some Scene {
        WindowGroup(id: WindowView.sceneID) {
            WindowView(catalog: catalog, editors: editors, editingProblem: editingProblem)
        }
        .defaultSize(width: 1100, height: 680)
        .commands {
            WindowCommands()
        }

        Settings {
            SettingsView(choice: editors)
        }
    }

    /// Makes the catalog of the app: its files in Application Support, under the identifier of the app, and the names of `~/.ssh/config`.
    ///
    /// A debug build keeps the files in the folder `SFTPCLIENT_SITES` names and reads the names from the
    /// folder `SFTPCLIENT_SSH_FOLDER` names, if they are set to full paths, so that the app can be tried
    /// without touching the person's own. A release build has no such way.
    private static func makeCatalog(editing: ServerCatalog.Editing?) -> ServerCatalog {
        let home = accountHome()
        let folder = debugPath("SFTPCLIENT_SITES").map { URL(filePath: $0) } ?? URL(filePath: supportFolder(home: home))
        let sshFolder = debugPath("SFTPCLIENT_SSH_FOLDER") ?? home + "/.ssh"
        // One keychain and one folder of copies for the whole app: the catalog gives them to every connection and window.
        return ServerCatalog(storeFolder: folder, sshFolder: sshFolder, home: home, secrets: makeKeychain(), editing: editing)
    }

    /// The folder of the app in Application Support, under its identifier.
    private static func supportFolder(home: String) -> String {
        let identifier = Bundle.main.bundleIdentifier ?? "io.github.eloyelfather.sftpclient"
        return home + "/Library/Application Support/" + identifier
    }

    /// Opens the folder of the copies of files being edited, `Editing.noindex` in the folder of the app, which it makes
    /// in 700 if it is not there; without it, files of the server are not opened, and the reason is kept to say so.
    ///
    /// A debug build keeps the copies in the folder `SFTPCLIENT_EDITING` names, if it is set to a full path, so that
    /// the app can be tried without touching the person's own. A release build has no such way.
    private static func makeEditing() -> (store: ServerCatalog.Editing?, problem: String?) {
        let parent = debugPath("SFTPCLIENT_EDITING") ?? supportFolder(home: accountHome())
        // Made as the store of sites makes it when it first saves: `EditStore` does not make the folder it goes in.
        guard mkdir(parent, 0o700) == 0 || errno == EEXIST else {
            return (nil, Texts.editingProblem(.cannotCreate(errno)))
        }
        do {
            return (try ServerCatalog.Editing(parent: Array(parent.utf8)), nil)
        } catch let error as ServerCatalog.EditingError {
            return (nil, Texts.editingProblem(error))
        } catch {
            return (nil, Texts.editingProblem(.cannotCreate(EIO)))
        }
    }

    /// Removes the copies nobody needs any more, at once and then every hour, on a thread of its own: it waits for the
    /// disk and for the lock of each copy, which must never hold up the main thread nor the threads of `async` code.
    private static func sweepEveryHour(_ store: ServerCatalog.Editing) {
        let thread = Thread {
            while true {
                _ = store.sweep(now: Date())
                Thread.sleep(forTimeInterval: 3_600)
            }
        }
        thread.name = "edit-sweep"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Opens the login keychain of the account by its path, in the home the system has for the account, asking no
    /// setting which keychain to use; `nil` if it cannot be opened, said once in the log of the system. Without it,
    /// nothing is saved, offered or sent.
    ///
    /// A debug build saves under the service `SFTPCLIENT_KEYCHAIN_SERVICE` names, if it is letters, digits, dots,
    /// dashes and underscores, so that the app can be tried without touching the person's own items; launched with
    /// `SFTPCLIENT_SSH` and without one, it opens no keychain, so that the program a variable names never gets the
    /// person's passwords. A release build has no such way.
    private static func makeKeychain() -> ServerCatalog.Keychain? {
        #if DEBUG
        let testService = debugKeychainService()
        if ProcessInfo.processInfo.environment["SFTPCLIENT_SSH"] != nil, testService == nil {
            return nil
        }
        let service = testService ?? ServerCatalog.Keychain.service
        #else
        let service = ServerCatalog.Keychain.service
        #endif
        guard let path = ServerCatalog.Keychain.loginKeychainPath(),
              let keychain = ServerCatalog.Keychain(keychainAt: path, service: service)
        else {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "io.github.eloyelfather.sftpclient", category: "keychain")
                .error("No password is saved, offered or sent: the login keychain could not be opened at its path")
            return nil
        }
        return keychain
    }

    #if DEBUG
    /// Returns the service `SFTPCLIENT_KEYCHAIN_SERVICE` names, if it is letters, digits, dots, dashes and underscores.
    private static func debugKeychainService() -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_".unicodeScalars)
        guard let name = ProcessInfo.processInfo.environment["SFTPCLIENT_KEYCHAIN_SERVICE"],
              (1...100).contains(name.unicodeScalars.count), name.unicodeScalars.allSatisfy(allowed.contains)
        else {
            return nil
        }
        return name
    }
    #endif

    /// Returns the full path a variable of the environment gives, in a debug build; a release build reads none.
    private static func debugPath(_ name: String) -> String? {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment[name], path.hasPrefix("/") {
            return path
        }
        #endif
        return nil
    }

    /// Returns the home directory of the account the app runs as.
    ///
    /// It is that of the account, not the one `HOME` says: a variable can be set to anywhere.
    static func accountHome() -> String {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else {
            return NSHomeDirectory()
        }
        return String(cString: directory)
    }
}
