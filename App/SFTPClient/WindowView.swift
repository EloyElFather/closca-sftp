// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// A window: this Mac on the left, the server on the right (or the list of servers, with no connection), and the status at the bottom.
///
/// Each window has its own model and its own connection; closing the window gives the connection up.
struct WindowView: View {
    /// The name of the scene every window comes from.
    static let sceneID = "window"

    /// The servers of the whole app.
    let catalog: ServerCatalog

    /// The text editor of the whole app.
    let editors: EditorChoice

    /// Why files of the server cannot be opened in this app, if they cannot.
    let editingProblem: String?

    @State private var context: WindowContext?
    // What the close guard asks whether an operation runs: a box, so that it sees the context
    // whichever comes first, the window or the context.
    @State private var current = CurrentContext()
    @AppStorage("local.lastFolder") private var lastLocalFolder = Data()

    var body: some View {
        Group {
            if let context {
                WindowContent(context: context, lastLocalFolder: $lastLocalFolder)
            } else {
                Color.clear
            }
        }
        .frame(minWidth: 760, minHeight: 420)
        .background(WindowReader { window in
            TabRequest.place(window)
            CloseGuard.install(on: window) { [current] in
                current.context?.closeQuestions ?? []
            }
        })
        .onAppear(perform: open)
        .onDisappear(perform: close)
    }

    private func open() {
        guard context == nil else {
            return
        }
        let helper = Bundle.main.bundleURL.appending(path: "Contents/MacOS/sftp-askpass")
        let hasHelper = FileManager.default.isExecutableFile(atPath: helper.path)
        // The copies of files of the server open through the context, which the model is made before.
        let opening = CopyOpening()
        let model = Self.model(askpassURL: helper, catalog: catalog) { [opening] request in
            await opening.context?.openCopy(request) ?? false
        }
        let context = WindowContext(model: model, hasHelper: hasHelper, editors: editors, editingProblem: editingProblem)
        opening.context = context
        self.context = context
        current.context = context
        OpenWindows.add(context.model)
        context.watchKeys()
        let remembered = FilePath(absolute: [UInt8](lastLocalFolder))
        // A tab asked for to connect to a server connects to it as it appears; any other starts in the field of the list.
        let pending = TabRequest.takePendingEntry()
        Task {
            await context.model.start(at: remembered)
            if let pending {
                context.connect(pending)
            } else {
                context.focusServerField()
            }
        }
    }

    /// Makes the model of a window, which launches the system's `ssh` with the known hosts of the person.
    ///
    /// A debug build launches instead the program `SFTPCLIENT_SSH` names, and uses as known hosts the file
    /// `SFTPCLIENT_KNOWN_HOSTS` names, each if it is set to a full path, so that the app can be tried
    /// against a test server without touching `~/.ssh`: `ssh` reads no configuration once launched, so a
    /// test program can no longer set them for it. A release build has no such way.
    private static func model(
        askpassURL: URL, catalog: ServerCatalog, opener: @escaping @MainActor (Opening) async -> Bool
    ) -> WindowModel {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let knownHosts = environment["SFTPCLIENT_KNOWN_HOSTS"].flatMap { path in
            path.hasPrefix("/") ? WindowModel.KnownHosts(user: [path], global: ["/dev/null"]) : nil
        } ?? .standard
        if let path = environment["SFTPCLIENT_SSH"], path.hasPrefix("/") {
            return WindowModel(
                askpassURL: askpassURL, sshURL: URL(filePath: path), knownHosts: knownHosts, catalog: catalog, opener: opener
            )
        }
        return WindowModel(askpassURL: askpassURL, knownHosts: knownHosts, catalog: catalog, opener: opener)
        #else
        return WindowModel(askpassURL: askpassURL, knownHosts: .standard, catalog: catalog, opener: opener)
        #endif
    }

    private func close() {
        guard let context else {
            return
        }
        context.stopWatchingKeys()
        let model = context.model
        Task {
            await model.close()
            OpenWindows.remove(model)
        }
    }
}

private struct WindowContent: View {
    let context: WindowContext
    @Binding var lastLocalFolder: Data
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    /// The least height the panes keep, however tall the area under them is dragged.
    static let panesMinimum: CGFloat = 180

    /// The least width each pane keeps, however far the divider between them is dragged.
    static let paneMinimum: CGFloat = 300

    var body: some View {
        VStack(spacing: 0) {
            // The divider of macOS between the panes and the area under them, which it remembers for every window.
            StackedSplit(
                autosaveName: "SFTPClient.PanesAndBottom",
                topMinimum: Self.panesMinimum,
                bottomMinimum: BottomArea.minimumHeight(showsOpenFiles: showsOpenFiles),
                showsBottom: context.bottomPanel != nil
            ) {
                // The panes side by side behind the divider of macOS, which is taken a few points to each side of its line.
                StackedSplit(
                    autosaveName: "SFTPClient.Panes", topMinimum: Self.paneMinimum, bottomMinimum: Self.paneMinimum,
                    sideBySide: true
                ) {
                    PaneView(side: .local, context: context)
                        .focusedSceneValue(\.windowContext, context)
                        .focusedSceneValue(\.activePane, context.active)
                } bottom: {
                    PaneView(side: .remote, context: context)
                        .focusedSceneValue(\.windowContext, context)
                        .focusedSceneValue(\.activePane, context.active)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } bottom: {
                BottomArea(context: context)
                    .focusedSceneValue(\.windowContext, context)
                    .focusedSceneValue(\.activePane, context.active)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            StatusBar(context: context)
        }
        // A question of ssh, the information of rows, a site and the list of servers are sheets of SwiftUI; the rest are
        // alerts of AppKit, one at a time, in the same order.
        .sheet(item: sheet) { sheet in
            switch sheet {
            case .question(let target, let question):
                PromptSheet(target: target, question: question, connection: context.model.connection)
            case .operation(let request):
                if case .info(let side, let rows, let place) = request.sheet {
                    InfoSheet(side: side, rows: rows, place: place, context: context)
                }
            case .site(let request):
                SiteSheet(request: request, context: context)
            case .servers:
                ServerPickerView(context: context, placement: .floating)
                    .frame(width: 560, height: 440)
            case .failure, .report, .conflict, .transferReport, .deleteSite, .forget:
                EmptyView()
            }
        }
        .onChange(of: context.shownSheet?.alertIdentity, initial: true) {
            context.showWindowAlert()
        }
        .toolbar {
            // A new tab with the mouse, as Command-T: the tab bar and its own + show only once there are two.
            ToolbarItem(placement: .primaryAction) {
                Button {
                    context.openNewTab()
                } label: {
                    Label(String(localized: "New Tab"), systemImage: "plus")
                }
                .help(String(localized: "New Tab"))
            }
        }
        .onAppear {
            context.openWindow = openWindow
            context.openSettings = openSettings
        }
        .onChange(of: context.model.openFiles.rows.isEmpty) { _, isEmpty in
            if !isEmpty {
                context.openFilesAppeared()
            }
        }
        // The questions about open files are alerts of AppKit, one at a time.
        .onChange(of: context.model.openFiles.question) {
            context.showOpenFileQuestion()
        }
        .onChange(of: context.model.connection.state) { _, state in
            if case .failed(let target, let failure) = state {
                context.showFailure(of: target, failure)
            } else if context.shownFailure != nil {
                context.shownFailure = nil
            }
        }
        .focusedSceneValue(\.windowContext, context)
        .focusedSceneValue(\.activePane, context.active)
        .navigationTitle(title)
        .onChange(of: context.model.local.path) { _, path in
            if let path {
                lastLocalFolder = Data(path.bytes)
            }
        }
    }

    // Whether the area under the panes shows the files open for editing, above the copies or the log.
    private var showsOpenFiles: Bool {
        context.bottomPanel != nil && !context.model.openFiles.rows.isEmpty
    }

    // The sheet of SwiftUI the window shows: what it shows, unless that is an alert.
    private var sheet: Binding<WindowSheet?> {
        Binding(
            get: {
                context.shownSheet.flatMap { $0.alertIdentity == nil ? $0 : nil }
            },
            set: { sheet in
                guard sheet == nil else {
                    return
                }
                switch context.shownSheet {
                case .operation(let request)? where request.isInfo:
                    context.dismissOperationSheet()
                case .site?:
                    context.shownSiteSheet = nil
                case .servers?:
                    context.closeFloatingServers()
                default:
                    // A question goes only when it is answered or taken back, and an alert is not a sheet of SwiftUI.
                    break
                }
            }
        )
    }

    // The name of the site, or the place connected to, as the window and its tab are called.
    private var title: String {
        let connection = context.model.connection
        guard connection.state != .disconnected, let entry = connection.entry else {
            return "Closca"
        }
        return Formatting.isolated(entry.title)
    }
}

/// The context of a window, for what has to read it after the window was set up.
@MainActor
private final class CurrentContext {
    var context: WindowContext?
}

/// The context that opens the copies of files of the server, given once it is made: the model is made before it.
@MainActor
private final class CopyOpening {
    weak var context: WindowContext?
}
