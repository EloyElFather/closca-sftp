// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI
import UniformTypeIdentifiers

/// The queue as a table, as the list of open files: what each item copies, from where to where, how far it went, where
/// it stands and its buttons. Its columns do not sort it: it is a queue, in the order its items go.
///
/// An item that waits can be dragged to another place in the queue. Its rows are plain, with a margin at each side, so
/// that it does not look like the panes of files above it.
struct TransferTable: View {
    let context: WindowContext
    @Binding var selection: TransferQueue.ID?

    private var queue: TransferQueue {
        context.model.transfers
    }

    // A column without a title, for the buttons.
    private static let noTitle = ""

    var body: some View {
        ScrollViewReader { proxy in
            Table(of: TransferQueue.Item.self, selection: $selection) {
                TableColumn("Name") { item in
                    HStack(spacing: 6) {
                        Image(systemName: item.direction == .upload ? "arrow.up" : "arrow.down")
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                            .help(item.direction == .upload ? String(localized: "Upload") : String(localized: "Download"))
                            .accessibilityLabel(item.direction == .upload ? String(localized: "Upload") : String(localized: "Download"))
                        Text(Texts.transferTitle(item))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .id(item.id)
                }
                .width(min: 120, ideal: 180)
                TableColumn("From → To") { item in
                    Text(Texts.transferPath(item))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Texts.transferRoute(item))
                }
                .width(min: 80, ideal: 130)
                TableColumn("Progress") { item in
                    VStack(alignment: .leading, spacing: 3) {
                        if TransferLook.showsBar(item) {
                            ProgressBar(fraction: item.progress.fraction)
                                .controlSize(.mini)
                        }
                        if TransferLook.showsAmount(item) {
                            Text(Texts.transferAmount(item))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .help(Texts.transferAmount(item))
                        }
                    }
                    .padding(.vertical, 2)
                }
                // As wide as «324,5 MB de 999,9 MB · 120 de 340» (175 pt in the font of the caption).
                .width(min: 110, ideal: 190)
                TableColumn("Status") { item in
                    TransferStatus(item: item, context: context)
                }
                // As wide as its symbol and «S’està copiant · 897 kB/s · temps restant: 35 s» (279 pt), its longest.
                .width(min: 160, ideal: 320)
                TableColumn(Self.noTitle) { item in
                    HStack(spacing: 2) {
                        TransferActions(item: item, context: context, inMenu: false)
                    }
                    .buttonStyle(.borderless)
                }
                .width(min: 84, ideal: 96, max: 120)
            } rows: {
                ForEach(queue.items) { item in
                    TableRow(item)
                        .draggable(TransferDrag(token: context.dragToken, id: item.id))
                }
                .dropDestination(for: TransferDrag.self) { index, drags in
                    drop(drags, at: index)
                }
            }
            .tableStyle(.inset)
            .alternatingRowBackgrounds(.disabled)
            .contextMenu(forSelectionType: TransferQueue.ID.self) { ids in
                if let id = ids.first, let item = queue.items.first(where: { $0.id == id }) {
                    TransferActions(item: item, context: context, inMenu: true)
                }
            }
            // The copy that runs comes into sight when it starts: new items go to the end of the queue.
            .onChange(of: queue.current?.id, initial: true) { _, id in
                if let id {
                    withAnimation {
                        proxy.scrollTo(id)
                    }
                }
            }
        }
    }

    // Moves the item dragged from this table to where it was dropped; one dragged from another window does nothing.
    private func drop(_ drags: [TransferDrag], at index: Int) {
        guard drags.count == 1, let drag = drags.first, drag.token == context.dragToken,
              let from = queue.items.firstIndex(where: { $0.id == drag.id }),
              TransferLook.canMove(queue.items[from], in: queue)
        else {
            return
        }
        TransfersView.move(IndexSet(integer: from), index, in: queue)
    }
}

extension UTType {
    /// An item of the queue of copies being dragged to another place in it, declared by the app in its `Info.plist`.
    static let transferQueueItem = UTType(exportedAs: "io.github.eloyelfather.sftpclient.transfer-queue-item")
}

/// An item of the queue being dragged to another place in it, and the window it comes from.
///
/// It goes as a type of the app's own, seen only by this process: the Finder and other apps see nothing to take, and
/// the table of another window takes it but moves nothing, since its window is not that one.
private struct TransferDrag: Codable, Transferable {
    let token: String
    let id: TransferQueue.ID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .transferQueueItem)
            .visibility(.ownProcess)
    }
}
