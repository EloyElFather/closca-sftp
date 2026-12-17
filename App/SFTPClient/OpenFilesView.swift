// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// The files of the server open for editing, above the copies: a table with columns, as the Finder lists files, that
/// sorts by any of them.
///
/// Each action has a button in its row and an entry in its menu. With a row selected and the table holding the keys,
/// Return or a double click opens it again, Delete takes it away and Command-U uploads it now.
struct OpenFilesView: View {
    let context: WindowContext

    @FocusState private var focused: Bool
    @State private var sortOrder = [KeyPathComparator(\OpenFileLine.name, comparator: .localizedStandard)]

    private var files: OpenFiles {
        context.model.openFiles
    }

    /// The height of its title.
    static let titleHeight: CGFloat = 26

    /// The least height it takes: its title, the header of the table and one whole row.
    static let minimumHeight: CGFloat = titleHeight + 70

    // A column without a title, for the buttons.
    private static let noTitle = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(String(localized: "Open Files"))
                    .fontWeight(.semibold)
                if files.unsentCount > 0 {
                    Text(String(localized: "\(files.unsentCount) with changes not uploaded"))
                        .foregroundStyle(.orange)
                }
                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .frame(height: Self.titleHeight)
            Table(lines, selection: selection, sortOrder: $sortOrder) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { line in
                    HStack(spacing: 6) {
                        Image(nsImage: Formatting.icon(forName: line.name))
                            .resizable()
                            .frame(width: 20, height: 20)
                            .accessibilityHidden(true)
                        Text(Formatting.isolated(line.name))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .width(min: 120, ideal: 180)
                TableColumn("Folder", value: \.folder, comparator: .localizedStandard) { line in
                    // Opened through a link: the real folder, where its saves upload, behind an arrow that the
                    // truncation in the middle never hides; the help says both.
                    Text(line.realFolder.map { "→ " + Formatting.isolated($0) } ?? Formatting.isolated(line.folder))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(line.realFolder.map {
                            line.folder + "\n" + String(localized: "Opened through a link: saves upload to “\(Formatting.isolated($0))”.")
                        } ?? line.folder)
                }
                .width(min: 80, ideal: 170)
                TableColumn("Status", value: \.stateOrder) { line in
                    OpenFileState(state: line.row.state)
                }
                .width(min: 130, ideal: 220)
                TableColumn("Upload on Save", value: \.uploadsOrder) { line in
                    Toggle(isOn: uploadsOnSave(line.row)) {
                        Text(String(localized: "Upload on Save"))
                    }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(Self.isDownloading(line.row))
                    .help(String(localized: "Uploads each save of this file by itself."))
                }
                .width(min: 60, ideal: 110)
                TableColumn(Self.noTitle) { line in
                    OpenFileActions(row: line.row, context: context, inMenu: false)
                }
                .width(min: 84, ideal: 84, max: 100)
            }
            // Plain rows with a margin at each side, as the copies under it: not the look of the panes of files above.
            .tableStyle(.inset)
            .alternatingRowBackgrounds(.disabled)
            .focused($focused)
            .contextMenu(forSelectionType: OpenFiles.Row.ID.self) { ids in
                if let id = ids.first, let row = files.rows.first(where: { $0.id == id }) {
                    OpenFileActions(row: row, context: context, inMenu: true)
                }
            } primaryAction: { ids in
                ids.forEach(context.reopenOpenFile)
            }
            .onDeleteCommand {
                if let id = context.selectedOpenFile {
                    files.remove(id)
                }
            }
        }
        .onChange(of: focused, initial: true) { _, focused in
            context.openFilesFocused = focused
        }
        .onDisappear {
            context.openFilesFocused = false
        }
    }

    // The rows, as the table sorts them.
    private var lines: [OpenFileLine] {
        files.rows.map(OpenFileLine.init).sorted(using: sortOrder)
    }

    private var selection: Binding<OpenFiles.Row.ID?> {
        Binding(
            get: { context.selectedOpenFile },
            set: { context.selectedOpenFile = $0 }
        )
    }

    private func uploadsOnSave(_ row: OpenFiles.Row) -> Binding<Bool> {
        Binding(
            get: { row.uploadsOnSave },
            set: { context.model.openFiles.setUploadsOnSave($0, row: row.id) }
        )
    }

    /// Tells whether a row is still being downloaded, with no copy yet.
    static func isDownloading(_ row: OpenFiles.Row) -> Bool {
        if case .downloading = row.state {
            return true
        }
        return false
    }
}

/// A row of the table of open files, with what each column sorts it by.
private struct OpenFileLine: Identifiable {
    let row: OpenFiles.Row
    /// The name as it is shown.
    let name: String
    /// The folder on the server as it is shown.
    let folder: String
    /// The folder REALPATH gave, which saves upload to, as it is shown, when it is another.
    let realFolder: String?
    /// What needs the person first: failures, changes not uploaded, what runs, then what is up to date.
    let stateOrder: Int
    let uploadsOrder: Int

    var id: OpenFiles.Row.ID {
        row.id
    }

    init(_ row: OpenFiles.Row) {
        self.row = row
        name = DisplayName.text(for: row.name.bytes).text
        folder = row.folder.displayText
        realFolder = row.realFolder?.displayText
        stateOrder = switch row.state {
        case .unsent(.failed): 0
        case .missing: 1
        case .unsent: 2
        case .uploading: 3
        case .saving: 4
        case .downloading: 5
        case .open(uploaded: .some): 6
        case .open(uploaded: nil): 7
        }
        uploadsOrder = row.uploadsOnSave ? 1 : 0
    }
}

/// Where a file open for editing stands: a symbol in a color of the system that tells it without reading, its text,
/// grey unless it warns, and a thin bar under it while it downloads or uploads.
private struct OpenFileState: View {
    let state: OpenFiles.State

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            symbol
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(Texts.openFileState(state))
                    .foregroundStyle(textStyle)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(Texts.openFileState(state))
                if let fraction = transfer {
                    ProgressBar(fraction: fraction)
                        .controlSize(.mini)
                        .frame(maxWidth: 180)
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var symbol: some View {
        switch state {
        case .downloading:
            Image(systemName: "arrow.down.circle")
                .foregroundStyle(.blue)
        case .uploading:
            Image(systemName: "arrow.up.circle")
                .foregroundStyle(.blue)
        case .saving:
            ProgressView()
                .controlSize(.mini)
        case .open(uploaded: .some):
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .open(uploaded: nil):
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .unsent(.failed):
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(.red)
        case .unsent:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
        case .missing:
            Image(systemName: "questionmark.circle")
                .foregroundStyle(.orange)
        }
    }

    private var textStyle: AnyShapeStyle {
        switch state {
        case .unsent(.failed):
            AnyShapeStyle(.red)
        case .unsent, .missing:
            AnyShapeStyle(.orange)
        case .downloading, .uploading, .saving, .open:
            AnyShapeStyle(.secondary)
        }
    }

    // How far a download or an upload went, if one runs: `nil` inside when its size is not known yet.
    private var transfer: Double?? {
        switch state {
        case .downloading(let done, let size), .uploading(let done, let size):
            guard let size, size > 0 else {
                return .some(nil)
            }
            return .some(min(1, Double(done) / Double(size)))
        default:
            return nil
        }
    }
}

/// What can be done with a file open for editing: as buttons in its row, or as entries of its menu.
private struct OpenFileActions: View {
    let row: OpenFiles.Row
    let context: WindowContext
    let inMenu: Bool

    var body: some View {
        let files = context.model.openFiles
        let downloading = OpenFilesView.isDownloading(row)
        if inMenu {
            Button(String(localized: "Open Again")) { context.reopenOpenFile(row.id) }
                .disabled(downloading)
            Button(String(localized: "Show in Finder")) { context.showCopyInFinder(row.id) }
                .disabled(downloading)
            Divider()
            Button(String(localized: "Upload Now")) { files.uploadNow(row.id) }
                .disabled(!WindowContext.canUploadNow(row))
            Toggle(String(localized: "Upload on Save"), isOn: Binding(
                get: { row.uploadsOnSave },
                set: { files.setUploadsOnSave($0, row: row.id) }
            ))
            .disabled(downloading)
            Divider()
            Button(String(localized: "Remove from List")) { files.remove(row.id) }
        } else {
            HStack(spacing: 2) {
                button(String(localized: "Upload Now"), key: "⌘U", "arrow.up.circle") { files.uploadNow(row.id) }
                    .disabled(!WindowContext.canUploadNow(row))
                button(String(localized: "Show in Finder"), key: nil, "magnifyingglass") { context.showCopyInFinder(row.id) }
                    .disabled(downloading)
                button(String(localized: "Remove from List"), key: "⌫", "xmark.circle") { files.remove(row.id) }
            }
            .buttonStyle(.borderless)
        }
    }

    // A button with an icon, whose help names its key too.
    private func button(_ title: String, key: String?, _ symbol: String, perform: @escaping () -> Void) -> some View {
        let help = key.map { "\(title) (\($0))" } ?? title
        return Button(action: perform) {
            Image(systemName: symbol)
                .iconHitArea()
        }
        .help(help)
        .accessibilityLabel(title)
    }
}
