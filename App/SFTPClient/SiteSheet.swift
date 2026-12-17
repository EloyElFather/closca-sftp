// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI
import UniformTypeIdentifiers

/// The fields of a site: a new one, one saved, a copy of one, or a row of the list saved as one.
///
/// The fields go in groups, as in System Settings, all in the font of the system. What is wrong with a field is said
/// under it, as `SiteDraft` finds it, once the field has something or was changed; Save stays off while anything is
/// wrong. The key and the jump server are under Advanced, folded unless the site has one of them.
struct SiteSheet: View {
    /// What a file panel of the sheet is choosing.
    private enum Choice {
        case localFolder, key
    }

    let request: SiteSheetRequest
    let context: WindowContext

    @State private var draft: SiteDraft
    // The fields the person changed: an empty field says what it lacks only once it was touched.
    @State private var touched: Set<SiteDraft.Field> = []
    @State private var choosing: Choice?
    @State private var showsAdvanced: Bool
    @State private var isSaving = false
    @FocusState private var focused: SiteDraft.Field?

    private let home = SFTPClientApp.accountHome()

    init(request: SiteSheetRequest, context: WindowContext) {
        self.request = request
        self.context = context
        var draft: SiteDraft
        switch request.purpose {
        case .new:
            draft = SiteDraft()
        case .edit(let entry), .saveAs(let entry):
            draft = SiteDraft(entry: entry)
        case .duplicate(let entry):
            draft = SiteDraft(entry: entry)
            draft.name = String(localized: "\(draft.name) copy")
        }
        _draft = State(initialValue: draft)
        _showsAdvanced = State(initialValue: !draft.identityFile.isEmpty || !draft.jump.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.headline)
                .padding([.horizontal, .top], 20)
            // The look of System Settings: the fields in groups, each name on the left and what it holds on the right.
            Form {
                Section {
                    row(String(localized: "Name"), .name) {
                        TextField(String(localized: "Name"), text: $draft.name)
                    }
                    row(String(localized: "Server"), .host) {
                        TextField(String(localized: "Server"), text: $draft.host, prompt: Text(String(localized: "Host name or address")))
                    }
                    row(String(localized: "Port"), .port) {
                        TextField(String(localized: "Port"), text: $draft.port, prompt: Text(String(localized: "~/.ssh/config or 22")))
                    }
                    row(String(localized: "User"), .user) {
                        TextField(String(localized: "User"), text: $draft.user, prompt: Text(String(localized: "~/.ssh/config or \(NSUserName())")))
                    }
                }
                Section {
                    row(String(localized: "Folder on the server"), .remoteFolder) {
                        TextField(
                            String(localized: "Folder on the server"), text: $draft.remoteFolder,
                            prompt: Text(String(localized: "The one the server starts in"))
                        )
                    }
                    row(String(localized: "Folder on this Mac"), .localFolder) {
                        HStack(spacing: 6) {
                            TextField(
                                String(localized: "Folder on this Mac"), text: $draft.localFolder,
                                prompt: Text(String(localized: "The one the pane shows now"))
                            )
                            Button(String(localized: "Choose…")) {
                                choosing = .localFolder
                            }
                        }
                    }
                }
                Section {
                    LabeledContent(String(localized: "Color")) {
                        ColorChoice(color: $draft.color)
                    }
                }
                Section {
                    DisclosureGroup(isExpanded: $showsAdvanced) {
                        row(String(localized: "Key"), .identityFile) {
                            HStack(spacing: 6) {
                                TextField(String(localized: "Key"), text: $draft.identityFile, prompt: Text(String(localized: "The keys ssh offers")))
                                Button(String(localized: "Choose…")) {
                                    choosing = .key
                                }
                            }
                        }
                        row(String(localized: "Jump server"), .jump) {
                            TextField(String(localized: "Jump server"), text: $draft.jump, prompt: Text(String(localized: "user@host:port")))
                        }
                    } label: {
                        // The title opens and folds the section too, not only its arrow.
                        Button {
                            withAnimation {
                                showsAdvanced.toggle()
                            }
                        } label: {
                            Text(String(localized: "Advanced"))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button(String(localized: "Cancel")) {
                    close()
                }
                .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 520)
        .onAppear {
            focused = .name
        }
        .onChange(of: draft) { old, new in
            for field in Self.changedFields(from: old, to: new) {
                touched.insert(field)
            }
        }
        .fileImporter(
            isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
            allowedContentTypes: choosing == .key ? [.item] : [.folder]
        ) { result in
            guard case .success(let url) = result else {
                return
            }
            switch choosing {
            case .key:
                draft.identityFile = url.path(percentEncoded: false)
            case .localFolder, nil:
                draft.localFolder = url.path(percentEncoded: false)
            }
        }
        // Keys live in a folder that is hidden.
        .fileDialogBrowserOptions(choosing == .key ? [.includeHiddenFiles] : [])
        .fileDialogDefaultDirectory(choosing == .key ? URL(filePath: home).appending(path: ".ssh", directoryHint: .isDirectory) : nil)
    }

    private var title: String {
        switch request.purpose {
        case .new, .duplicate, .saveAs:
            String(localized: "New Site")
        case .edit:
            String(localized: "Edit Site")
        }
    }

    private var problems: [SiteDraft.Field: SiteDraft.FieldProblem] {
        draft.problems(home: home)
    }

    // A field says its problem once it has something in it or the person changed it.
    private func shownProblem(_ field: SiteDraft.Field) -> String? {
        guard let problem = problems[field], touched.contains(field) || !text(of: field).isEmpty else {
            return nil
        }
        return Texts.fieldProblem(problem)
    }

    private func text(of field: SiteDraft.Field) -> String {
        switch field {
        case .name: draft.name
        case .host: draft.host
        case .port: draft.port
        case .user: draft.user
        case .identityFile: draft.identityFile
        case .jump: draft.jump
        case .remoteFolder: draft.remoteFolder
        case .localFolder: draft.localFolder
        }
    }

    private static func changedFields(from old: SiteDraft, to new: SiteDraft) -> [SiteDraft.Field] {
        let fields: [(SiteDraft.Field, KeyPath<SiteDraft, String>)] = [
            (.name, \.name), (.host, \.host), (.port, \.port), (.user, \.user), (.identityFile, \.identityFile),
            (.jump, \.jump), (.remoteFolder, \.remoteFolder), (.localFolder, \.localFolder),
        ]
        return fields.filter { old[keyPath: $0.1] != new[keyPath: $0.1] }.map(\.0)
    }

    // A field with its name on the left and, under the field, what is wrong with it, small and in red.
    private func row(_ label: String, _ field: SiteDraft.Field, @ViewBuilder content: () -> some View) -> some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 3) {
                content()
                    .labelsHidden()
                    .focused($focused, equals: field)
                if let problem = shownProblem(field) {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } label: {
            Text(label)
        }
    }

    // MARK: Saving

    /// Returns what saves the site the fields make, or `nil` while a field has a problem.
    ///
    /// A saved site keeps its id when edited; one edited or copied keeps the server on the way the sheet
    /// does not show, and its last account while it connects to the same place.
    private func saving(in catalog: ServerCatalog) -> (@MainActor () async -> Bool)? {
        switch request.purpose {
        case .new, .saveAs:
            guard let site = draft.site(id: nil, keeping: nil, home: home) else {
                return nil
            }
            return { await catalog.save(site) }
        case .edit(let entry):
            guard case .site(let old) = entry.kind, let site = draft.site(id: old.id, keeping: old, home: home) else {
                return nil
            }
            return { await catalog.save(site) }
        case .duplicate(let entry):
            guard case .site(let old) = entry.kind, let site = draft.site(id: nil, keeping: old, home: home) else {
                return nil
            }
            return { await catalog.save(site) }
        }
    }

    private var canSave: Bool {
        !isSaving && context.model.catalog.canAddSites && saving(in: context.model.catalog) != nil
    }

    private func save() {
        guard canSave, let write = saving(in: context.model.catalog) else {
            return
        }
        isSaving = true
        Task {
            // What could not be written is said above the list, which the sheet goes back to.
            _ = await write()
            isSaving = false
            close()
        }
    }

    private func close() {
        context.shownSiteSheet = nil
    }
}

/// The colours a site can take, and none, as a row of buttons.
private struct ColorChoice: View {
    @Binding var color: SiteDraft.Color?

    var body: some View {
        HStack(spacing: 6) {
            swatch(nil)
            ForEach(SiteDraft.Color.allCases, id: \.self) { choice in
                swatch(choice)
            }
        }
    }

    private func swatch(_ choice: SiteDraft.Color?) -> some View {
        let name = choice.map(SiteColorDot.name) ?? String(localized: "No Color")
        let isChosen = color == choice
        return Button {
            color = choice
        } label: {
            Group {
                if let choice {
                    Circle()
                        .fill(SiteColorDot.paint(choice))
                } else {
                    Image(systemName: "circle.slash")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 16, height: 16)
            .padding(3)
            .overlay(Circle().strokeBorder(isChosen ? Color.accentColor : .clear, lineWidth: 2))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
