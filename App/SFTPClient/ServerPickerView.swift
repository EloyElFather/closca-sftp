// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The list of servers: a field that searches or takes a place to connect to, and the recent servers,
/// the saved sites and the names of `~/.ssh/config` under it.
///
/// It decides nothing: the rows and the one chosen come from `ServerPicker`, and every action is a
/// call to the context. It shows in the pane of the server while there is no connection, and floats
/// over the window when Command-K asks for it while there is one.
struct ServerPickerView: View {
    /// Where the list shows.
    enum Placement {
        /// In the pane of the server, in place of its files.
        case pane
        /// Over the window, which has a connection: choosing opens a new tab.
        case floating
    }

    let context: WindowContext
    let placement: Placement

    // Whether a password was just taken out of the field: what it said stays until something else is typed.
    @State private var tookOutPassword = false

    private var picker: ServerPicker {
        context.model.picker
    }

    private var catalog: ServerCatalog {
        context.model.catalog
    }

    var body: some View {
        VStack(spacing: 0) {
            top
            Divider()
            if let notice = catalog.notice {
                CatalogNoticeBar(notice: notice) {
                    catalog.dismissNotice()
                }
                Divider()
            }
            if UnsentEditsBand.hasLines(catalog.unsentEdits) {
                UnsentEditsBand(summary: catalog.unsentEdits, context: context)
                Divider()
            }
            if picker.rows.sections.isEmpty {
                emptyState
            } else {
                rows
            }
            Divider()
            bottom
        }
        .task {
            // The names of `~/.ssh/config` are read again each time the list appears.
            await catalog.refreshAliases()
        }
    }

    // MARK: The field

    private var top: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if placement == .pane {
                    // Which side this pane shows; the one the menus and the keys act on has it in the accent color.
                    Image(systemName: "server.rack")
                        .foregroundStyle(context.active == .remote ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .frame(width: 26)
                        .help(String(localized: "Server"))
                        .accessibilityLabel(String(localized: "Server"))
                }
                ServerField(
                    text: query,
                    placeholder: String(localized: "Search or type user@host:port"),
                    focusRequests: placement == .pane ? context.serverFieldRequests : 0,
                    // The list takes the keys each time it shows: floating, or back in the pane once a connection ends or is given up.
                    focusOnAppear: true,
                    onMove: { picker.moveSelection(by: $0) },
                    onSubmit: connectSelected,
                    onCancel: cancel,
                    onFocus: {
                        if placement == .pane {
                            context.active = .remote
                        }
                    }
                )
                Button(String(localized: "Connect"), action: connectSelected)
                    .disabled(!context.hasHelper || picker.selected == nil)
            }
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, placement == .pane ? 32 : 0)
            }
        }
        .padding(.horizontal, placement == .pane ? 4 : 12)
        .padding(.vertical, placement == .pane ? 4 : 10)
    }

    // What is typed goes to the list; a password is taken out of the field at once, so it is never chosen nor kept.
    private var query: Binding<String> {
        Binding(
            get: { picker.query },
            set: { text in
                picker.query = text
                if picker.rows.problem == .passwordInAddress {
                    picker.query = ""
                    tookOutPassword = true
                } else if !text.isEmpty {
                    tookOutPassword = false
                }
            }
        )
    }

    private var caption: String? {
        if !context.hasHelper {
            return String(localized: "The askpass helper is missing from the app, so it cannot connect. Build the app again.")
        }
        if tookOutPassword {
            return Texts.passwordTakenOut
        }
        return Texts.targetError(of: picker.rows)
    }

    // MARK: The rows

    private var rows: some View {
        ScrollViewReader { proxy in
            List(selection: selection) {
                ForEach(picker.rows.sections, id: \.section) { section in
                    Section {
                        ForEach(section.entries) { entry in
                            ServerRow(entry: entry, context: context)
                                .tag(entry.id)
                        }
                    } header: {
                        if let title = Texts.sectionTitle(section.section) {
                            Text(title)
                        }
                    }
                }
            }
            .contextMenu(forSelectionType: ServerEntry.ID.self) { ids in
                if let entry = entry(of: ids) {
                    menu(for: entry)
                }
            } primaryAction: { ids in
                if let entry = entry(of: ids) {
                    choose(entry)
                }
            }
            .onDeleteCommand {
                if let entry = picker.selected {
                    delete(entry)
                }
            }
            .onChange(of: picker.selection) { _, id in
                if let id {
                    proxy.scrollTo(id)
                }
            }
        }
    }

    private var selection: Binding<ServerEntry.ID?> {
        Binding(
            get: { picker.selection },
            set: { picker.selection = $0 }
        )
    }

    private func entry(of ids: Set<ServerEntry.ID>) -> ServerEntry? {
        guard let id = ids.first else {
            return nil
        }
        return picker.rows.sections.lazy.flatMap(\.entries).first { $0.id == id }
    }

    @ViewBuilder
    private func menu(for entry: ServerEntry) -> some View {
        Button(String(localized: "Connect")) {
            choose(entry)
        }
        .disabled(!context.hasHelper)
        Button(String(localized: "Connect in New Tab")) {
            if placement == .floating {
                context.closeFloatingServers()
            }
            context.connectInNewTab(entry)
        }
        .disabled(!context.hasHelper)
        Divider()
        if WindowContext.isSite(entry) {
            Button(String(localized: "Edit Site…")) {
                context.editSite(entry)
            }
            Button(String(localized: "Duplicate Site")) {
                context.duplicateSite(entry)
            }
            .disabled(!catalog.canAddSites)
            Button(String(localized: "Delete Site…")) {
                context.askToDeleteSite(entry)
            }
        } else {
            Button(String(localized: "Save as Site…")) {
                context.saveAsSite(entry)
            }
            .disabled(!catalog.canAddSites)
        }
        if let request = catalog.forgetRequest(for: entry) {
            Divider()
            Button(String(localized: "Forget Password…")) {
                if placement == .floating {
                    context.closeFloatingServers()
                }
                context.askToForget(request)
            }
        }
        if entry.section == .recents {
            Divider()
            Button(String(localized: "Remove from Recents")) {
                context.removeRecent(entry)
            }
            Button(String(localized: "Clear Recents")) {
                context.clearRecents()
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 6) {
            if picker.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(String(localized: "No servers yet"))
                    .font(.headline)
                Text(String(localized: "Type user@host:port above and press Return, or save a server with New Site…"))
            } else if caption == nil {
                Text(String(localized: "Nothing matches."))
            }
        }
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: The bottom

    private var bottom: some View {
        HStack(spacing: 8) {
            Button {
                context.newSite()
            } label: {
                Label(String(localized: "New Site…"), systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .disabled(
                !catalog.canAddSites,
                help: catalog.canAddSites ? String(localized: "Save a server under a name, with its folders and a color") : Texts.newerSitesFile
            )
            Spacer()
            if placement == .floating {
                Button(String(localized: "Cancel")) {
                    context.closeFloatingServers()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: Actions

    private func connectSelected() {
        guard let entry = picker.selected else {
            return
        }
        choose(entry)
    }

    private func choose(_ entry: ServerEntry) {
        if placement == .floating {
            context.closeFloatingServers()
        }
        context.connect(entry)
    }

    // Escape closes the floating list, and empties the field of the pane.
    private func cancel() {
        if placement == .floating {
            context.closeFloatingServers()
        } else {
            picker.query = ""
            tookOutPassword = false
        }
    }

    // The Delete key asks before deleting a site, and takes a recent out of the recents.
    private func delete(_ entry: ServerEntry) {
        if WindowContext.isSite(entry), entry.section == .saved {
            context.askToDeleteSite(entry)
        } else if entry.section == .recents {
            context.removeRecent(entry)
        }
    }
}

/// One row of the list: its colour, its name and, beside it, where it connects to in a fixed-width font.
private struct ServerRow: View {
    let entry: ServerEntry
    let context: WindowContext

    var body: some View {
        HStack(spacing: 8) {
            SiteColorDot(color: entry.color)
            content
            if context.model.catalog.hasSavedPassword(entry) {
                Image(systemName: "key.fill")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
                    .help(String(localized: "Password saved in the keychain"))
                    .accessibilityLabel(String(localized: "Password saved in the keychain"))
            }
            if entry.hasJump {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundStyle(.secondary)
                    .help(String(localized: "Goes through another server on the way"))
                    .accessibilityLabel(String(localized: "Goes through another server on the way"))
            }
            if showsStar {
                let canSave = context.model.catalog.canAddSites
                Button {
                    context.saveAsSite(entry)
                } label: {
                    Label(String(localized: "Save as Site…"), systemImage: "star")
                        .labelStyle(.iconOnly)
                        .iconHitArea(20)
                }
                .buttonStyle(.borderless)
                .disabled(!canSave, help: canSave ? String(localized: "Save as Site…") : Texts.newerSitesFile)
            }
        }
        .help(Formatting.isolated(entry.destination))
    }

    // A recent that is not a site, and a name of `~/.ssh/config`, can be saved as a site.
    private var showsStar: Bool {
        switch entry.section {
        case .recents:
            !WindowContext.isSite(entry)
        case .config:
            true
        case .typed, .saved:
            false
        }
    }

    @ViewBuilder
    private var content: some View {
        switch entry.kind {
        case .typed(let typed) where entry.section == .typed:
            // What is typed, as the place it connects to, before Return is pressed.
            Text("Connect to \(Text(Formatting.isolated(entry.destination)).font(.system(.body, design: .monospaced)))")
                .lineLimit(1)
                .truncationMode(.middle)
            if let folder = typed.folder {
                Text(Formatting.isolated(folder))
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        case .site:
            // The name is always next to where it goes: a site named as another server does not pass for it.
            // Where it goes takes the room first, but never all of it: a long one leaves some to the name.
            Text(Formatting.isolated(entry.title))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 100, alignment: .leading)
            Spacer(minLength: 8)
            Text(Formatting.isolated(entry.destination))
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
        case .alias, .typed:
            // Its name in the font of the system, and beside it, as a site shows where it goes, the account it went
            // to the last time, when it is another than its name.
            Text(Formatting.isolated(entry.title))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 100, alignment: .leading)
            if let account = entry.account?.text, account != entry.destination {
                Spacer(minLength: 8)
                Text(Formatting.isolated(account))
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            } else {
                Spacer(minLength: 0)
            }
        }
    }
}

/// The dot of the colour of a site, or the room of one when it has none, so that the names line up.
struct SiteColorDot: View {
    let color: SiteDraft.Color?

    var body: some View {
        Circle()
            .fill(color.map(Self.paint) ?? .clear)
            .frame(width: 9, height: 9)
            .accessibilityHidden(color == nil)
            .accessibilityLabel(color.map(Self.name) ?? "")
    }

    /// The colour a site is drawn in.
    static func paint(_ color: SiteDraft.Color) -> Color {
        switch color {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        case .gray: .gray
        }
    }

    /// The name of a colour, for VoiceOver and for the help of its button.
    static func name(_ color: SiteDraft.Color) -> String {
        switch color {
        case .red: String(localized: "Red")
        case .orange: String(localized: "Orange")
        case .yellow: String(localized: "Yellow")
        case .green: String(localized: "Green")
        case .blue: String(localized: "Blue")
        case .purple: String(localized: "Purple")
        case .gray: String(localized: "Gray")
        }
    }
}

/// What the person should know about the file of saved sites, above the list, until closed.
private struct CatalogNoticeBar: View {
    let notice: ServerCatalog.Notice
    let close: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(Texts.catalogNotice(notice))
                    .fixedSize(horizontal: false, vertical: true)
                if case .setAside(let path) = notice {
                    Text(Formatting.isolated(path))
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                close()
            } label: {
                Label(String(localized: "Close"), systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .iconHitArea(20)
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Close"))
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// The copies of files of the server kept on this Mac with changes not uploaded, under the notices: one line for each
/// account, one for the copies whose record cannot be read, and one when there are more than are looked at.
///
/// Its own band, apart from the notices, so that it never hides what is said about the file of sites. Every line can
/// show the folder of the copies in the Finder; only the lines of an account can discard: a copy whose record cannot
/// be read may be of a newer app, with changes this one cannot tell, so it is left to the person.
private struct UnsentEditsBand: View {
    let summary: ServerCatalog.EditsSummary
    let context: WindowContext

    /// Tells whether a summary has something to show.
    static func hasLines(_ summary: ServerCatalog.EditsSummary) -> Bool {
        !summary.unsent.isEmpty || summary.unreadable > 0 || summary.overLimit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(accounts, id: \.server) { line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    icon
                    Text(Self.unsentText(line.count, of: line.server))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    showInFinder
                    Button(String(localized: "Discard…")) {
                        context.askToDiscardUnsent(of: line.server, count: line.count)
                    }
                    .controlSize(.small)
                }
            }
            if summary.unreadable > 0 {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    icon
                    Text(String(localized: "\(summary.unreadable) copies of files of the server cannot be read: they may be of a newer version of the app."))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    showInFinder
                }
            }
            if summary.overLimit {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    icon
                    Text(String(localized: "The folder of the copies has more entries than the app looks at: some are not counted, and none of those is deleted."))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    showInFinder
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }

    // The accounts, each with its jump, with copies that hold changes, as `user@host:port` sorts them: of one account,
    // the one with no jump first, then by the jump.
    private var accounts: [(server: ServerCatalog.EditsSummary.Server, count: Int)] {
        summary.unsent
            .map { (server: $0.key, count: $0.value) }
            .sorted { first, second in
                let order = first.server.account.text.localizedStandardCompare(second.server.account.text)
                guard order == .orderedSame else {
                    return order == .orderedAscending
                }
                return (first.server.jump?.text ?? "").localizedStandardCompare(second.server.jump?.text ?? "") == .orderedAscending
            }
    }

    // Says how many copies of an account hold changes, and through which jump when they were opened through one.
    private static func unsentText(_ count: Int, of server: ServerCatalog.EditsSummary.Server) -> String {
        let account = Formatting.isolated(server.account.text)
        guard let jump = server.jump else {
            return String(localized: "Changes not uploaded in \(count) files of \(account)")
        }
        return String(localized: "Changes not uploaded in \(count) files of \(account) via \(Formatting.isolated(jump.text))")
    }

    private var icon: some View {
        Image(systemName: "arrow.up.doc")
            .foregroundStyle(.orange)
            .accessibilityHidden(true)
    }

    private var showInFinder: some View {
        Button(String(localized: "Show in Finder")) {
            context.showEditingFolder()
        }
        .controlSize(.small)
    }
}

/// The field of the list of servers.
///
/// It is an `NSTextField` so that Up and Down move the row chosen, Return connects and Escape
/// cancels, which a field of SwiftUI keeps for itself. It keeps no undo: a password taken out of
/// it never comes back with Command-Z.
private struct ServerField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    /// Grows each time the field is asked to take the focus.
    let focusRequests: Int
    /// Whether the field takes the focus as soon as it is in a window.
    let focusOnAppear: Bool
    let onMove: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onFocus: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FocusingTextField {
        let field = FocusingTextField()
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.cell?.allowsUndo = false
        field.isAutomaticTextCompletionEnabled = false
        field.delegate = context.coordinator
        field.stringValue = text
        field.wantsFocus = focusOnAppear
        context.coordinator.focusRequests = focusRequests
        return field
    }

    func updateNSView(_ field: FocusingTextField, context: Context) {
        context.coordinator.parent = self
        field.onFocus = onFocus
        if field.stringValue != text {
            field.stringValue = text
        }
        if context.coordinator.focusRequests != focusRequests {
            context.coordinator.focusRequests = focusRequests
            field.takeFocus()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ServerField
        var focusRequests = 0

        init(_ parent: ServerField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else {
                return
            }
            parent.text = field.stringValue
            // The list may keep less than was typed, as when it takes out a password: the field shows what it keeps.
            if parent.text != field.stringValue {
                field.stringValue = parent.text
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)):
                parent.onMove(1)
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
            default:
                return false
            }
            return true
        }
    }
}

/// A text field that can be asked for the focus before it is in a window, and tells when it takes it.
final class FocusingTextField: NSTextField {
    /// Whether the field takes the focus once it is in a window.
    var wantsFocus = false
    var onFocus: (() -> Void)?

    /// Takes the focus now, or as soon as the field is in a window.
    func takeFocus() {
        guard let window else {
            wantsFocus = true
            return
        }
        // After the view is updated: the window may give the focus to another view meanwhile.
        DispatchQueue.main.async { [weak self] in
            if let self {
                window.makeFirstResponder(self)
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if wantsFocus, window != nil {
            wantsFocus = false
            takeFocus()
        }
    }

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took {
            onFocus?()
        }
        return took
    }
}
