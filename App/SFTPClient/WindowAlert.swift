// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// What a window shows over its panes, one at a time: a question of `ssh`, why there is no connection, an operation of a
/// pane, a file of a copy that already exists, a report, a site, or the list of servers.
///
/// A question of `ssh`, the information of rows, the fields of a site and the list of servers are sheets of SwiftUI;
/// everything else is an alert of AppKit.
enum WindowSheet: Identifiable {
    case question(target: String, question: PromptQuestion)
    case failure(FailureNotice)
    case operation(OperationSheetRequest)
    case report(side: PaneSide, report: PaneOperations.Report)
    case conflict(item: TransferQueue.Item, conflict: TransferQueue.Conflict)
    case transferReport(item: TransferQueue.Item, report: TransferQueue.Report)
    case site(SiteSheetRequest)
    case deleteSite(ServerEntry)
    case forget(ForgetRequest)
    case servers

    var id: String {
        switch self {
        case .question(_, let question):
            "question-\(question.id)-\(question.attempt)"
        case .failure(let notice):
            "failure-\(notice.id)"
        case .operation(let request):
            "operation-\(request.id)"
        case .report(let side, _):
            "report-\(side.rawValue)"
        case .conflict(let item, let conflict):
            // Each file asked about is a sheet of its own, even with the same name in another folder.
            "conflict-\(item.id)-\(conflict.folder)/\(conflict.name)"
        case .transferReport(let item, _):
            "transfer-report-\(item.id)"
        case .site(let request):
            "site-\(request.id)"
        case .deleteSite(let entry):
            "delete-site-\(entry.id)"
        case .forget(let request):
            "forget-" + (request.passwords + request.passphrases).joined(separator: "\n")
        case .servers:
            "servers"
        }
    }

    /// What its alert asks about, or `nil` for what is a sheet of SwiftUI.
    var alertIdentity: AlertIdentity? {
        switch self {
        case .question, .site, .servers:
            nil
        case .operation(let request):
            if case .info = request.sheet {
                nil
            } else {
                .operation(request.id)
            }
        case .failure(let notice):
            .failure(notice.id)
        case .report(let side, let report):
            .report(side, report)
        case .conflict(let item, let conflict):
            .conflict(item.id, folder: conflict.folder, name: conflict.name)
        case .transferReport(let item, let report):
            .transferReport(item.id, report)
        case .deleteSite(let entry):
            .deleteSite(entry.id)
        case .forget(let request):
            .forget(request)
        }
    }
}

/// What an alert of a window asks about: its answer counts only while the window still shows that.
enum AlertIdentity: Equatable {
    case failure(Int)
    case operation(Int)
    case conflict(TransferQueue.ID, folder: String, name: String)
    case report(PaneSide, PaneOperations.Report)
    case transferReport(TransferQueue.ID, TransferQueue.Report)
    case deleteSite(String)
    case forget(ForgetRequest)
}

/// An alert of AppKit for what a window shows, what each of its buttons does, and what it needs while it shows.
///
/// The button that loses nothing is the one of Return and of Escape; red marks only what is lost for good.
@MainActor
final class WindowAlert {
    let alert: NSAlert
    let identity: AlertIdentity

    // Does what a button says, by its place among the buttons; `nil` when the alert ended without one.
    private let respond: @MainActor (Int?) -> Void
    private let onShow: (@MainActor () -> Void)?
    private let onEnd: (@MainActor () -> Void)?
    private var isShown = false

    init(
        _ alert: NSAlert, identity: AlertIdentity, onShow: (@MainActor () -> Void)? = nil,
        onEnd: (@MainActor () -> Void)? = nil, respond: @escaping @MainActor (Int?) -> Void
    ) {
        self.alert = alert
        self.identity = identity
        self.onShow = onShow
        self.onEnd = onEnd
        self.respond = respond
    }

    /// Makes the alert of what a window shows, or returns `nil` for what is a sheet of SwiftUI.
    static func make(_ sheet: WindowSheet, context: WindowContext) -> WindowAlert? {
        guard let identity = sheet.alertIdentity else {
            return nil
        }
        switch sheet {
        case .failure(let notice):
            return failure(notice, identity: identity, context: context)
        case .operation(let request):
            switch request.sheet {
            case .newItem(let kind, let side, let place):
                return newItem(kind, side: side, place: place, request: request.id, identity: identity, context: context)
            case .rename(let side, let row, let place):
                return rename(row, side: side, place: place, request: request.id, identity: identity, context: context)
            case .delete(let side, let rows, let noTrash, let place):
                return delete(rows, side: side, noTrash: noTrash, place: place, identity: identity, context: context)
            case .failure(let title, let message):
                return operationFailure(title: title, message: message, identity: identity, context: context)
            case .info:
                return nil
            }
        case .report(let side, let report):
            return operationReport(report, side: side, identity: identity, context: context)
        case .conflict(let item, let conflict):
            return self.conflict(conflict, of: item, identity: identity, queue: context.model.transfers)
        case .transferReport(let item, let report):
            return transferReport(report, of: item, identity: identity, context: context)
        case .deleteSite(let entry):
            return deleteSite(entry, identity: identity, context: context)
        case .forget(let request):
            return forget(request, identity: identity, context: context)
        case .question, .site, .servers:
            return nil
        }
    }

    /// Starts what the alert needs once it is on screen, once.
    func shown() {
        guard !isShown else {
            return
        }
        isShown = true
        onShow?()
    }

    /// Stops what the alert needed while it showed.
    func finish() {
        onEnd?()
    }

    /// Does what the button the alert ended with says; an alert that ended without one does nothing.
    func answer(_ response: NSApplication.ModalResponse) {
        respond(isButton(response) ? response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue : nil)
    }

    /// Tells whether the alert ended with one of its buttons.
    func isButton(_ response: NSApplication.ModalResponse) -> Bool {
        alert.buttons.indices.contains(response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
    }

    /// Ends the alert as if its button at this place had been pressed.
    func end(as index: Int) {
        let code = NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
        if let parent = alert.window.sheetParent {
            parent.endSheet(alert.window, returnCode: code)
        } else if NSApp.modalWindow === alert.window {
            NSApp.stopModal(withCode: code)
        }
    }

    /// Returns the name of a folder as an alert names it: its last name, or the path of the root, laid out on its own.
    static func folderName(_ path: FilePath) -> String {
        Formatting.isolated(path.lastComponent.map { DisplayName.text(for: $0.bytes).text } ?? path.displayText)
    }

    /// Says in which folder and on which side something is: on this Mac, or on the server by the name of the connection.
    static func place(_ folder: FilePath, side: PaneSide, context: WindowContext) -> String {
        let name = folderName(folder)
        guard side == .remote else {
            return String(localized: "In “\(name)”, on this Mac.")
        }
        guard let server = context.serverName else {
            return String(localized: "In “\(name)”, on the server.")
        }
        return String(localized: "In “\(name)”, on \(Formatting.isolated(server)).")
    }

    /// Makes an alert with a title, a line under it, and its buttons in order; the first is the button of Return and Escape.
    static func basic(_ title: String, _ text: String, buttons: [String], destructive: Int? = nil) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        for (index, button) in buttons.enumerated() {
            alert.addButton(withTitle: button).hasDestructiveAction = index == destructive
        }
        alert.makeFirstButtonDefault()
        return alert
    }
}

/// The parts an alert of a window shows under its text.
@MainActor
enum AlertAccessory {
    /// The width of what shows under the text of an alert.
    static let width: CGFloat = 280


    /// Fits a view of SwiftUI to what it shows, to go under the text of an alert.
    static func hosting<Content: View>(_ content: Content) -> NSView {
        let view = NSHostingView(rootView: content)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        return view
    }

    /// Returns names one under another, each on one line cut in the middle, and how many more there are.
    static func names(_ names: [String], more: Int) -> NSView {
        hosting(NameList(names: names, more: more))
    }

    /// Returns failures one under another, in a box that scrolls past a height and can be selected: each name and, under
    /// it in grey, its reason when it has one, then how many more there are.
    static func failures(_ failures: [(name: String, reason: String?)], more: Int, upTo height: CGFloat) -> NSView {
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let spaced = NSMutableParagraphStyle()
        spaced.paragraphSpacing = 4
        // Each item is its name and, under it, its reason; the space under an item goes after its last line.
        var items = failures.map { failure in
            [(failure.name, NSColor.labelColor)] + (failure.reason.map { [($0, NSColor.secondaryLabelColor)] } ?? [])
        }
        if more > 0 {
            items.append([(String(localized: "and \(more) more"), .secondaryLabelColor)])
        }
        let text = NSMutableAttributedString()
        for (itemIndex, item) in items.enumerated() {
            for (lineIndex, line) in item.enumerated() {
                let isLast = itemIndex + 1 == items.count && lineIndex + 1 == item.count
                var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: line.1]
                if lineIndex + 1 == item.count {
                    attributes[.paragraphStyle] = spaced
                }
                text.append(NSAttributedString(string: line.0 + (isLast ? "" : "\n"), attributes: attributes))
            }
        }
        return scrolling(text, upTo: height)
    }

    // Selectable text in a box with a border, as tall as it is up to a height, and scrolling past it.
    //
    // The text is laid out and measured before its view is made, with a layout manager of its own: a text view that is
    // sized before it has its text shrinks to nothing, and measured so, it left an empty box two points tall.
    private static func scrolling(_ text: NSAttributedString, upTo most: CGFloat) -> NSView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: most))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let inset = NSSize(width: 4, height: 4)
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(
            size: NSSize(width: scroll.contentSize.width - 2 * inset.width, height: CGFloat.greatestFiniteMagnitude)
        )
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let height = ceil(layout.usedRect(for: container).height) + 2 * inset.height
        let textView = ReadingTextView(frame: NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: height), textContainer: container)
        textView.textContainerInset = inset
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = textView
        let border = scroll.frame.height - scroll.contentSize.height
        scroll.setFrameSize(NSSize(width: width, height: min(height, most) + border))
        return scroll
    }

    /// Returns a name as it shows inside the folder an operation was done in, when it is in it; otherwise the name as it is.
    static func relative(_ name: String, to folder: FilePath?) -> String {
        guard let folder else {
            return name
        }
        let prefix = (folder.isRoot ? "/" : folder.displayText + "/").unicodeScalars
        let scalars = name.unicodeScalars
        guard scalars.count > prefix.count, scalars.starts(with: prefix) else {
            return name
        }
        return String(String.UnicodeScalarView(scalars.dropFirst(prefix.count)))
    }
}

/// Text to read and to select with the mouse, which leaves Return, Enter and Escape to the buttons of its window.
///
/// A text view with the keys takes Return for itself even when it cannot be edited: an alert with one did not close with
/// Return until the person clicked elsewhere.
private final class ReadingTextView: NSTextView {
    /// The codes of Return, Enter and Escape.
    private static let buttonKeys: Set<UInt16> = [36, 76, 53]

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if plain, Self.buttonKeys.contains(event.keyCode), window?.performKeyEquivalent(with: event) == true {
            return
        }
        super.keyDown(with: event)
    }
}

/// Names one under another, each on one line cut in the middle, and how many more there are.
private struct NameList: View {
    let names: [String]
    let more: Int

    var body: some View {
        VStack(spacing: 2) {
            ForEach(names.indices, id: \.self) { index in
                Text(names[index])
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if more > 0 {
                Text(String(localized: "and \(more) more"))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: NSFont.smallSystemFontSize))
        .frame(width: AlertAccessory.width)
    }
}

/// Views one under another across the width of an alert, laid out again when one of them changes or hides.
final class AlertStack: NSView {
    private let views: [NSView]
    private let spacing: CGFloat

    init(_ views: [NSView], spacing: CGFloat = 6) {
        self.views = views
        self.spacing = spacing
        super.init(frame: NSRect(x: 0, y: 0, width: AlertAccessory.width, height: 0))
        for view in views {
            addSubview(view)
        }
        relayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool {
        true
    }

    /// Lays the views that show out from the top, each as tall as it needs at the width of the stack.
    func relayout() {
        let width = AlertAccessory.width
        var top: CGFloat = 0
        for view in views where !view.isHidden {
            if let label = view as? NSTextField, !label.isEditable {
                label.preferredMaxLayoutWidth = width
            }
            let height = view.fittingSize.height
            view.frame = NSRect(x: 0, y: top, width: width, height: height)
            top += height + spacing
        }
        setFrameSize(NSSize(width: width, height: max(0, top - spacing)))
    }
}
