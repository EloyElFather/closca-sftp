// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

/// The text editor the app opens files with: the one chosen in Settings, kept in `UserDefaults` as a bookmark-free path.
@MainActor
@Observable
final class EditorChoice {
    /// Apps known to save by themselves into the file, shown with a note: Xcode (`com.apple.dt.Xcode`).
    static let savesByThemselves: Set<String> = ["com.apple.dt.Xcode"]

    /// The key of the path in `UserDefaults`.
    static let defaultsKey = "editor.path"

    /// The editors offered, by bundle identifier, when macOS gives them for plain text; also any that starts with
    /// `knownEditorPrefix`. Asking macOS which apps open text gives word processors, notes and browsers too.
    static let knownEditors: Set<String> = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium", "com.todesktop.230313mzl4w4u92",
        "dev.zed.Zed", "dev.zed.Zed-Preview", "com.sublimetext.4", "com.sublimetext.3", "com.barebones.bbedit",
        "com.coteditor.CotEditor", "com.panic.Nova", "com.macromates.TextMate", "org.vim.MacVim", "org.gnu.Emacs",
        "com.apple.dt.Xcode",
    ]

    /// The start of the bundle identifiers of the editors of JetBrains.
    static let knownEditorPrefix = "com.jetbrains."

    @ObservationIgnored private let opener: WorkspaceOpener
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var asking: Task<URL?, Never>?

    /// The path chosen, as it is kept; changes to it are seen by the views.
    private var path: String?

    init(opener: WorkspaceOpener = WorkspaceOpener(), defaults: UserDefaults = .standard) {
        self.opener = opener
        self.defaults = defaults
        path = defaults.string(forKey: Self.defaultsKey)
    }

    /// The apps offered: those macOS gives for plain text that are known editors and that `refusal(of:)` lets
    /// through, with Visual Studio Code (any `com.microsoft.VSCode*`) first and the rest by name.
    func candidates() -> [URL] {
        let browsers = browserPaths()
        let home = SFTPClientApp.accountHome()
        var seen: Set<String> = []
        let apps = opener.applications(toOpen: .plainText).map(Self.normalized).filter { app in
            guard seen.insert(app.standardizedFileURL.path).inserted, Self.isKnownEditor(app) else {
                return false
            }
            return Self.refusal(of: app, browsers: browsers, home: home) == nil
        }
        return apps.sorted { first, second in
            let firstCode = Self.isCode(first)
            if firstCode != Self.isCode(second) {
                return firstCode
            }
            return Self.name(of: first).localizedStandardCompare(Self.name(of: second)) == .orderedAscending
        }
    }

    /// The editor chosen, if it is still an app at that path and `refusal(of:)` still lets it through; otherwise the
    /// person is asked again.
    var chosen: URL? {
        guard let path else {
            return nil
        }
        let app = Self.normalized(URL(filePath: path))
        guard (try? app.resourceValues(forKeys: [.isApplicationKey]))?.isApplication == true, refusal(of: app) == nil else {
            return nil
        }
        return app
    }

    /// Tells why an app cannot be the text editor, or `nil` if it can.
    func refusal(of app: URL) -> EditorRefusal? {
        Self.refusal(of: app, browsers: browserPaths(), home: SFTPClientApp.accountHome())
    }

    /// Keeps an app as the editor.
    func choose(_ app: URL) {
        let kept = app.standardizedFileURL.path
        defaults.set(kept, forKey: Self.defaultsKey)
        path = kept
    }

    /// Lets the person choose an app in a panel; `nil` if they cancel, or if the app cannot be the editor, which an
    /// alert says why.
    func chooseOther() async -> URL? {
        guard let app = await opener.chooseApplication().map(Self.normalized) else {
            return nil
        }
        if let refusal = refusal(of: app) {
            let alert = NSAlert()
            alert.messageText = refusal.message(for: app)
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
            return nil
        }
        return app
    }

    /// The editor chosen, or asks for one in a sheet of the window the first time; `nil` if the person cancels.
    ///
    /// Asked while the sheet shows, it waits for the same answer: one sheet, however many files ask.
    func editor(asking window: NSWindow?) async -> URL? {
        if let chosen {
            return chosen
        }
        if let asking {
            return await asking.value
        }
        let question = Task { await ask(in: window) }
        asking = question
        let answer = await question.value
        asking = nil
        return answer
    }

    // Shows the sheet, keeps what the person chose, and gives it.
    private func ask(in window: NSWindow?) async -> URL? {
        // Not while another sheet is on the window, not even one going away: begun then, it would show without the keys.
        while let window, window.attachedSheet != nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        var closing: NSObjectProtocol?
        var watch: SheetWatch?
        let answer = await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
            let pending = PendingAnswer(continuation)
            let view = EditorSheet(candidates: candidates(), choice: self) { pending.give($0) }
            sheet.contentViewController = NSHostingController(rootView: view)
            guard let window else {
                sheet.center()
                sheet.makeKeyAndOrderFront(nil)
                return
            }
            // A window closed with the sheet on it takes the question away unanswered.
            closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated {
                    pending.give(nil)
                }
            }
            watch = window.watchSheet(sheet)
            window.beginSheet(sheet)
        }
        watch?.end()
        if let closing {
            NotificationCenter.default.removeObserver(closing)
        }
        if let parent = sheet.sheetParent {
            parent.endSheet(sheet)
        } else {
            sheet.orderOut(nil)
        }
        if let answer {
            choose(answer)
        }
        return answer
    }

    /// The URL of an app written one way only, so that the same app from macOS, the panel or the settings is equal.
    static func normalized(_ app: URL) -> URL {
        URL(filePath: app.standardizedFileURL.path, directoryHint: .isDirectory)
    }

    /// The name of an app as the Finder shows it, without `.app`.
    static func name(of app: URL) -> String {
        let shown = FileManager.default.displayName(atPath: app.path)
        // The Finder shows `.app` when it shows every extension; an app is named without it.
        return shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown
    }

    /// The name of an app with the note «saves by itself» when it is known to.
    static func label(of app: URL) -> String {
        let name = name(of: app)
        guard savesByThemselves.contains(identifier(of: app) ?? "") else {
            return name
        }
        return String(localized: "\(name) (saves by itself)")
    }

    /// Tells why an app cannot be the text editor, with the paths of the browsers and the home of the account given.
    ///
    /// The app is looked at as named and, when that is a link, as the app it leads to: the one that would run.
    static func refusal(of app: URL, browsers: Set<String>, home: String) -> EditorRefusal? {
        let named = app.standardizedFileURL.path
        let real = app.resolvingSymlinksInPath().standardizedFileURL.path
        if runsScripts(app) {
            return .runsScripts
        }
        if browsers.contains(named) || browsers.contains(real) {
            return .browser
        }
        if identifier(of: app) == "com.apple.TextEdit" {
            return .textEdit
        }
        if isOfAnotherAccount(named, home: home) || isOfAnotherAccount(real, home: home) {
            return .otherAccount
        }
        return nil
    }

    /// Tells whether an app runs scripts: one of its document types has the role Shell, or takes programs or the
    /// scripts of Terminal.
    static func runsScripts(_ app: URL) -> Bool {
        guard let types = Bundle(url: app)?.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]] else {
            return false
        }
        return types.contains { type in
            let contents = type["LSItemContentTypes"] as? [String] ?? []
            return type["CFBundleTypeRole"] as? String == "Shell"
                || contents.contains("public.unix-executable") || contents.contains("com.apple.terminal.shell-script")
        }
    }

    // Tells whether what is at a path, not followed if it is a link, is of another account: owned by someone who is
    // neither root nor this account, or under a folder of `/Users` that is not the home of this account. Something
    // that cannot be looked at counts as of another account.
    private static func isOfAnotherAccount(_ path: String, home: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return true
        }
        if info.st_uid != 0, info.st_uid != getuid() {
            return true
        }
        let parts = URL(filePath: path).standardizedFileURL.pathComponents
        guard parts.count >= 3, parts[1].lowercased() == "users" else {
            return false
        }
        let own = URL(filePath: home).standardizedFileURL.pathComponents
        return !(own.count >= 3 && own[1].lowercased() == "users" && own[2].lowercased() == parts[2].lowercased())
    }

    // The paths of the apps registered for `https`, as macOS gives them and with their links followed.
    private func browserPaths() -> Set<String> {
        let browsers = opener.applications(toOpenURL: URL(string: "https://localhost/")!)
        return Set(browsers.map(\.standardizedFileURL.path) + browsers.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
    }

    private static func isKnownEditor(_ app: URL) -> Bool {
        guard let identifier = identifier(of: app) else {
            return false
        }
        return knownEditors.contains(identifier) || identifier.hasPrefix(knownEditorPrefix)
    }

    private static func identifier(of app: URL) -> String? {
        Bundle(url: app)?.bundleIdentifier
    }

    private static func isCode(_ app: URL) -> Bool {
        identifier(of: app)?.hasPrefix("com.microsoft.VSCode") == true
    }
}

/// Why an app cannot be the text editor.
enum EditorRefusal: Equatable {
    /// It runs scripts, as Terminal, Ghostty and iTerm do: a script opened with it would run.
    case runsScripts
    /// It is a browser, which shows a page instead of its text.
    case browser
    /// TextEdit, which saves by itself and rewrites a web page as it shows it.
    case textEdit
    /// It belongs to another account of this Mac, which can change what it does.
    case otherAccount

    /// Says why, naming the app.
    @MainActor
    func message(for app: URL) -> String {
        let name = Formatting.isolated(EditorChoice.name(of: app))
        return switch self {
        case .runsScripts:
            String(localized: "\(name) runs scripts: it cannot be the editor.")
        case .browser:
            String(localized: "\(name) is a browser.")
        case .textEdit:
            String(localized: "TextEdit rewrites web pages when it saves.")
        case .otherAccount:
            String(localized: "That app belongs to another account of this Mac.")
        }
    }
}

/// The answer of the sheet of the first time, given once.
@MainActor
private final class PendingAnswer {
    private var continuation: CheckedContinuation<URL?, Never>?

    init(_ continuation: CheckedContinuation<URL?, Never>) {
        self.continuation = continuation
    }

    func give(_ app: URL?) {
        continuation?.resume(returning: app)
        continuation = nil
    }
}

/// The list of editors, as Settings and the sheet of the first time show it: the apps offered, the one chosen if it is
/// not among them, and «Other…».
struct EditorPicker: View {
    let candidates: [URL]
    let choice: EditorChoice
    @Binding var selection: URL?

    // What a row of the list stands for.
    private enum Row: Hashable {
        case unchosen
        case app(URL)
        case other
    }

    var body: some View {
        if shown.isEmpty {
            // Nothing to choose from: «Other…» is all there is, and a button runs it each time it is pressed.
            LabeledContent(String(localized: "Text Editor")) {
                Button(String(localized: "Other…"), action: chooseOther)
            }
        } else {
            picker
        }
    }

    private var picker: some View {
        Picker(String(localized: "Text Editor"), selection: row) {
            if selection == nil {
                Text(String(localized: "Choose an Editor")).tag(Row.unchosen)
            }
            ForEach(shown, id: \.self) { app in
                Text(EditorChoice.label(of: app)).tag(Row.app(app))
            }
            Divider()
            Text(String(localized: "Other…")).tag(Row.other)
        }
    }

    // The apps offered, and the one chosen when it is another.
    private var shown: [URL] {
        guard let selection, !candidates.contains(selection) else {
            return candidates
        }
        return candidates + [selection]
    }

    private var row: Binding<Row> {
        Binding(
            get: { selection.map(Row.app) ?? .unchosen },
            set: { row in
                switch row {
                case .app(let app):
                    selection = app
                case .other:
                    // The list goes back to what it showed; an app chosen in the panel takes its place.
                    chooseOther()
                case .unchosen:
                    break
                }
            }
        )
    }

    private func chooseOther() {
        Task {
            if let app = await choice.chooseOther() {
                selection = app
            }
        }
    }
}

/// The sheet that asks for an editor the first time one is needed, with Cancel as the button of Escape.
struct EditorSheet: View {
    let candidates: [URL]
    let choice: EditorChoice
    let finish: (URL?) -> Void

    @State private var selection: URL?

    init(candidates: [URL], choice: EditorChoice, finish: @escaping (URL?) -> Void) {
        self.candidates = candidates
        self.choice = choice
        self.finish = finish
        _selection = State(initialValue: candidates.first)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Choose an Editor"))
                .font(.headline)
            Text(String(localized: "Files of the server and scripts open with this editor."))
                .fixedSize(horizontal: false, vertical: true)
            if candidates.isEmpty {
                Text(String(localized: "There is no known editor: choose one with Other…"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            EditorPicker(candidates: candidates, choice: choice, selection: $selection)
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) {
                    finish(nil)
                }
                .keyboardShortcut(.cancelAction)
                Button(String(localized: "Open")) {
                    finish(selection)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
