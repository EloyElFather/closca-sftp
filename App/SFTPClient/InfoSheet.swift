// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// What is known of one row or several, and their permissions, which can be changed here.
///
/// Only the bits that are touched change: applying asks for each row again and keeps its other bits.
/// The boxes and the number move together; a box that is not the same in every row shows as mixed,
/// and then the number is empty until it is typed, which sets all twelve bits. Links have no boxes:
/// on a server, setting their permissions would set those of what they point to.
struct InfoSheet: View {
    let side: PaneSide
    let rows: [FileItem]
    /// Where the rows were chosen: their permissions change only if the pane is still there.
    let place: PaneOperations.Place
    let context: WindowContext

    @State private var info: PaneOperations.ItemInfo?
    @State private var touched: UInt32 = 0
    @State private var values: UInt32 = 0
    @State private var octal = ""
    @State private var showsAdvanced = false
    @FocusState private var applyFocused: Bool

    private static let read: [UInt32] = [0o400, 0o40, 0o4]
    private static let write: [UInt32] = [0o200, 0o20, 0o2]
    private static let execute: [UInt32] = [0o100, 0o10, 0o1]
    private static let special: [(bit: UInt32, title: LocalizedStringResource)] = [
        (0o4000, "Set user ID (setuid)"),
        (0o2000, "Set group ID (setgid)"),
        (0o1000, "Sticky"),
    ]

    init(side: PaneSide, rows: [FileItem], place: PaneOperations.Place, context: WindowContext) {
        self.side = side
        self.rows = rows
        self.place = place
        self.context = context
        let modes = rows.filter { $0.kind != .link }.map(\.permissions)
        _octal = State(initialValue: Self.bits(in: modes).map(PermissionChange.octal) ?? "")
    }

    // The rows whose permissions can change: every one but the links.
    private var changeable: [FileItem] {
        rows.filter { $0.kind != .link }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if rows.count == 1, let row = rows.first {
                facts(of: row)
            }
            Divider()
            permissions
            buttons
        }
        .padding(20)
        .frame(width: 460)
        .task {
            if rows.count == 1, let row = rows.first {
                info = await context.operations(side).info(of: row.id)
            }
        }
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: rows.count == 1 ? Formatting.icon(for: rows[0]) : NSWorkspace.shared.icon(for: .data))
                .resizable()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(rows.count == 1 ? Formatting.isolated(rows[0].displayName) : String(localized: "\(rows.count) items"))
                    .font(.headline)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Text(verbatim: rows.count == 1 ? "\(Texts.kind(of: rows[0])) · \(sideText)" : sideText)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    // Which side the rows are on: the same sheet changes permissions on this Mac and on a server.
    private var sideText: String {
        guard side == .remote else {
            return String(localized: "On this Mac")
        }
        return context.serverName.map { String(localized: "On the server \(Formatting.isolated($0))") } ?? String(localized: "On the server")
    }

    private func facts(of row: FileItem) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 5) {
            fact(String(localized: "Where"), info?.pathText ?? context.pane(side).paths(of: [row.id]).first?.displayText ?? Formatting.missing)
            if row.kind == .link {
                fact(String(localized: "Points to"), info?.linkDestination ?? Formatting.missing, monospaced: true)
            }
            if !row.opensAsDirectory {
                fact(String(localized: "Size"), Formatting.size(of: row))
            }
            fact(String(localized: "Modified"), Formatting.modified(of: row))
            fact(String(localized: "Owner"), Formatting.owner(of: row, onThisMac: side == .local))
            if side == .remote, row.owner != nil {
                GridRow {
                    Color.clear
                        .gridCellUnsizedAxes([.horizontal, .vertical])
                    Text(String(localized: "Numbers: SFTP v3 gives no names."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func fact(_ title: String, _ value: String, monospaced: Bool = false) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            Text(Formatting.isolated(value))
                .font(monospaced ? .system(.body, design: .monospaced) : .body)
                .lineLimit(4)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var permissions: some View {
        if changeable.isEmpty {
            Text(String(localized: "The permissions of a symbolic link are not changed: on a server, that would change those of what it points to."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 24) {
                    Grid(alignment: .center, horizontalSpacing: 18, verticalSpacing: 6) {
                        GridRow {
                            Color.clear
                                .gridCellUnsizedAxes([.horizontal, .vertical])
                            Text(String(localized: "Read"))
                            Text(String(localized: "Write"))
                            Text(String(localized: "Execute"))
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        ForEach(0..<3, id: \.self) { who in
                            GridRow {
                                Text(whoTitle(who))
                                    .gridColumnAlignment(.leading)
                                box(Self.read[who], String(localized: "\(whoTitle(who)), read"))
                                box(Self.write[who], String(localized: "\(whoTitle(who)), write"))
                                box(Self.execute[who], String(localized: "\(whoTitle(who)), execute"))
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "Number"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        TextField(String(localized: "mixed"), text: $octal)
                            .font(.system(.body, design: .monospaced))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 64)
                            .onChange(of: octal) { _, text in
                                // Typing the number sets all twelve bits, in every row.
                                if let bits = PermissionChange.bits(fromOctal: text), bits != shownBits {
                                    touched = PermissionChange.allBits
                                    values = bits
                                }
                            }
                    }
                }
                DisclosureGroup(isExpanded: $showsAdvanced) {
                    VStack(alignment: .leading, spacing: 4) {
                        // Each box with its title beside it, as a checkbox of macOS.
                        ForEach(Self.special, id: \.bit) { special in
                            box(special.bit, String(localized: special.title), titled: true)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    // The title opens and folds it too, not only its arrow.
                    Button(String(localized: "Advanced")) {
                        withAnimation {
                            showsAdvanced.toggle()
                        }
                    }
                    .buttonStyle(.plain)
                }
                let links = rows.count - changeable.count
                if links > 0 {
                    Text(String(localized: "\(links) symbolic links are left as they are."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            if changeable.isEmpty {
                Button(String(localized: "OK"), action: close)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(String(localized: "Cancel"), action: close)
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Apply"), action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(touched == 0 || !context.canOperate(side))
            }
        }
    }

    private func box(_ bit: UInt32, _ label: String, titled: Bool = false) -> some View {
        PermissionBox(state: state(of: bit), label: label, showsLabel: titled) {
            toggle(bit)
        }
        // As wide as the box and its title, never the whole width.
        .fixedSize()
    }

    private func whoTitle(_ who: Int) -> String {
        switch who {
        case 0: String(localized: "Owner")
        case 1: String(localized: "Group")
        default: String(localized: "Others")
        }
    }

    // MARK: Bits

    private func state(of bit: UInt32) -> PermissionChange.BitState {
        if touched & bit != 0 {
            return values & bit != 0 ? .on : .off
        }
        return PermissionChange.state(ofBit: bit, in: changeable.map(\.permissions))
    }

    // The bits the boxes show, or nil if one of them is mixed.
    private var shownBits: UInt32? {
        var bits: UInt32 = 0
        for shift in 0..<12 {
            let bit = UInt32(1) << shift
            switch state(of: bit) {
            case .on:
                bits |= bit
            case .off:
                break
            case .mixed:
                return nil
            }
        }
        return bits
    }

    private static func bits(in modes: [UInt32?]) -> UInt32? {
        var bits: UInt32 = 0
        for shift in 0..<12 {
            let bit = UInt32(1) << shift
            switch PermissionChange.state(ofBit: bit, in: modes) {
            case .on:
                bits |= bit
            case .off:
                break
            case .mixed:
                return nil
            }
        }
        return bits
    }

    // A mixed box goes on; a box that is on goes off, and one that is off goes on.
    private func toggle(_ bit: UInt32) {
        let turnsOn = state(of: bit) != .on
        touched |= bit
        if turnsOn {
            values |= bit
        } else {
            values &= ~bit
        }
        octal = shownBits.map(PermissionChange.octal) ?? ""
    }

    private func apply() {
        let change = PermissionChange(touched: touched, values: values)
        let names = Set(changeable.map(\.id))
        context.dismissOperationSheet()
        context.applyPermissions(change, to: names, side: side, place: place)
    }

    private func close() {
        context.dismissOperationSheet()
    }
}

/// A checkbox with a third, mixed state, as AppKit draws it, with its label beside it or only for accessibility.
private struct PermissionBox: NSViewRepresentable {
    let state: PermissionChange.BitState
    let label: String
    let showsLabel: Bool
    let toggle: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: showsLabel ? label : "", target: context.coordinator, action: #selector(Coordinator.clicked))
        button.allowsMixedState = true
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.toggle = toggle
        button.setAccessibilityLabel(label)
        let shown: NSControl.StateValue = switch state {
        case .on: .on
        case .off: .off
        case .mixed: .mixed
        }
        if button.state != shown {
            button.state = shown
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var toggle: (() -> Void)?

        @objc func clicked() {
            toggle?()
        }
    }
}
