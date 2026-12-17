// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Darwin
import UniformTypeIdentifiers

/// What the window asks of macOS to open files; the app gives `WorkspaceOpener`, nothing else touches `NSWorkspace`.
@MainActor protocol AppOpening {
    /// Opens files with the app macOS has for each, as the Finder does; tells whether macOS took them.
    func open(_ files: [URL]) async -> Bool
    /// Opens files with one app.
    func open(_ files: [URL], with app: URL) async -> Bool
    /// Opens a private copy of a file of the server with one app, leaving it out of the recent items of macOS.
    func openCopy(_ file: URL, with app: URL) async -> Bool
    /// The apps macOS gives for a file, and which of them it opens it with.
    func applications(toOpen file: URL) -> (preferred: URL?, all: [URL])
    /// Lets the person choose an app in a panel that shows only apps; `nil` if they cancel.
    func chooseApplication() async -> URL?
    /// Shows files selected in a window of the Finder, opening none of them.
    func reveal(_ files: [URL])
    /// Shows what a folder holds in a window of the Finder.
    func showFolder(_ folder: URL)
}

/// Opens files through `NSWorkspace`, as the Finder does.
@MainActor
struct WorkspaceOpener: AppOpening {
    private var workspace: NSWorkspace {
        .shared
    }

    /// Opens each file with the app macOS has for it; a file with none is not handed to macOS, and the window says so itself.
    func open(_ files: [URL]) async -> Bool {
        var opened = true
        for file in files {
            guard workspace.urlForApplication(toOpen: file) != nil else {
                opened = false
                continue
            }
            let configuration = NSWorkspace.OpenConfiguration()
            let took = await withCheckedContinuation { continuation in
                workspace.open(file, configuration: configuration) { @Sendable _, error in
                    continuation.resume(returning: error == nil)
                }
            }
            opened = opened && took
        }
        return opened
    }

    func open(_ files: [URL], with app: URL) async -> Bool {
        guard !files.isEmpty else {
            return true
        }
        return await open(files, with: app, configuration: NSWorkspace.OpenConfiguration())
    }

    func openCopy(_ file: URL, with app: URL) async -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        return await open([file], with: app, configuration: configuration)
    }

    private func open(_ files: [URL], with app: URL, configuration: NSWorkspace.OpenConfiguration) async -> Bool {
        await withCheckedContinuation { continuation in
            workspace.open(files, withApplicationAt: app, configuration: configuration) { @Sendable _, error in
                continuation.resume(returning: error == nil)
            }
        }
    }

    func applications(toOpen file: URL) -> (preferred: URL?, all: [URL]) {
        (workspace.urlForApplication(toOpen: file), workspace.urlsForApplications(toOpen: file))
    }

    func chooseApplication() async -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = String(localized: "Choose")
        let response = await withCheckedContinuation { continuation in
            panel.begin { response in
                continuation.resume(returning: response)
            }
        }
        return response == .OK ? panel.url : nil
    }

    func reveal(_ files: [URL]) {
        workspace.activateFileViewerSelecting(files)
    }

    func showFolder(_ folder: URL) {
        workspace.selectFile(nil, inFileViewerRootedAtPath: folder.path)
    }

    /// The apps macOS gives for files of a type.
    func applications(toOpen type: UTType) -> [URL] {
        workspace.urlsForApplications(toOpen: type)
    }

    /// The apps macOS gives for a URL, such as the browsers for one that starts with `https:`.
    func applications(toOpenURL url: URL) -> [URL] {
        workspace.urlsForApplications(toOpen: url)
    }
}

/// Tells whether a file of this Mac is a script or a program, or leads macOS to one: what it is opened with must never
/// run it. True for a type that conforms to `public.script`, `public.executable`, `com.apple.terminal.shell-script`,
/// `com.apple.terminal.settings`, `com.sun.java-web-start` (`jnlp`) or `com.apple.file-internet-location` (`fileloc`,
/// which macOS opens as the file it leads to), and for a regular file with any execute permission. A Finder alias is
/// judged by the file it leads to.
///
/// A symbolic link is judged by the file it leads to, which is what macOS opens; a file it cannot look at counts as runnable.
func isRunnable(_ file: URL) -> Bool {
    isRunnable(file, followingAlias: true)
}

private func isRunnable(_ file: URL, followingAlias: Bool) -> Bool {
    let target = file.resolvingSymlinksInPath()
    var info = stat()
    guard target.withUnsafeFileSystemRepresentation({ $0.map { stat($0, &info) } }) == 0 else {
        return true
    }
    if info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0 {
        return true
    }
    guard let type = (try? target.resourceValues(forKeys: [.contentTypeKey]))?.contentType else {
        return true
    }
    if type.conforms(to: .aliasFile) {
        // A Finder alias is judged by what it leads to, once: a folder opens in the Finder as ever, a script goes to the
        // editor. One that cannot be resolved without asking or mounting, or that leads to another alias, counts as runnable.
        guard followingAlias, let led = try? URL(resolvingAliasFileAt: target, options: [.withoutUI, .withoutMounting]) else {
            return true
        }
        return isRunnable(led, followingAlias: false)
    }
    return runnableTypes.contains { type.conforms(to: $0) }
}

// The types macOS runs instead of showing: scripts, programs, the settings of Terminal, which can run commands, and
// Java Web Start; and those it opens as another file, which may be one of them: file locations.
private let runnableTypes: [UTType] = [.script, .executable]
    + ["com.apple.terminal.shell-script", "com.apple.terminal.settings", "com.sun.java-web-start", "com.apple.file-internet-location"]
        .compactMap { UTType($0) }
