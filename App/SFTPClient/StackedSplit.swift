// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// Two parts of a window, one above the other or, `sideBySide`, the top one on the left and the bottom one on the right,
/// with the divider of macOS between them.
///
/// macOS drags the divider, shows its cursor and keeps each part to its least size, and the split view remembers where
/// the divider was under its autosave name, the same for every window and when the app opens again. A part that does not
/// show is folded away, with no divider to drag it out by, and comes back with the size it had.
struct StackedSplit<Top: View, Bottom: View>: NSViewControllerRepresentable {
    let autosaveName: String
    let topMinimum: CGFloat
    let bottomMinimum: CGFloat
    let showsTop: Bool
    let showsBottom: Bool
    /// Whether the bottom part keeps its height when the window changes size, and the top one takes the change.
    let keepsBottom: Bool
    /// Whether the parts go side by side, sharing what the window gains or loses, and half and half the first time.
    let sideBySide: Bool
    let top: Top
    let bottom: Bottom

    init(
        autosaveName: String, topMinimum: CGFloat, bottomMinimum: CGFloat, showsTop: Bool = true, showsBottom: Bool = true,
        keepsBottom: Bool = true, sideBySide: Bool = false, @ViewBuilder top: () -> Top, @ViewBuilder bottom: () -> Bottom
    ) {
        self.autosaveName = autosaveName
        self.topMinimum = topMinimum
        self.bottomMinimum = bottomMinimum
        self.showsTop = showsTop
        self.showsBottom = showsBottom
        self.keepsBottom = keepsBottom
        self.sideBySide = sideBySide
        self.top = top()
        self.bottom = bottom()
    }

    func makeNSViewController(context: Context) -> StackedSplitController {
        let controller = StackedSplitController(
            autosaveName: autosaveName, top: AnyView(top), bottom: AnyView(bottom), keepsBottom: keepsBottom, sideBySide: sideBySide
        )
        controller.update(
            top: nil, bottom: nil, topMinimum: topMinimum, bottomMinimum: bottomMinimum, showsTop: showsTop,
            showsBottom: showsBottom
        )
        return controller
    }

    func updateNSViewController(_ controller: StackedSplitController, context: Context) {
        controller.update(
            top: AnyView(top), bottom: AnyView(bottom), topMinimum: topMinimum, bottomMinimum: bottomMinimum,
            showsTop: showsTop, showsBottom: showsBottom
        )
    }
}

/// The split view controller of `StackedSplit`: each part is a hosting controller of its SwiftUI content.
final class StackedSplitController: NSSplitViewController {
    private let topHost: NSHostingController<AnyView>
    private let bottomHost: NSHostingController<AnyView>
    private let topItem: NSSplitViewItem
    private let bottomItem: NSSplitViewItem
    private let autosaveName: String
    private let sideBySide: Bool
    // Whether the divider still has to go to the middle: side by side, the first time, with nothing saved under the name.
    private var placesInMiddle = false

    init(autosaveName: String, top: AnyView, bottom: AnyView, keepsBottom: Bool, sideBySide: Bool) {
        topHost = NSHostingController(rootView: top)
        bottomHost = NSHostingController(rootView: bottom)
        // Each part is as tall as the split view makes it; only its least size comes from what it shows.
        topHost.sizingOptions = [.minSize]
        bottomHost.sizingOptions = [.minSize]
        topItem = NSSplitViewItem(viewController: topHost)
        bottomItem = NSSplitViewItem(viewController: bottomHost)
        // The part that keeps its height holds a little harder than the other; side by side, both hold the same, and
        // share what the window gains or loses.
        let low = NSLayoutConstraint.Priority.defaultLow
        let holding = NSLayoutConstraint.Priority(rawValue: low.rawValue + 1)
        topItem.holdingPriority = !sideBySide && !keepsBottom ? holding : low
        bottomItem.holdingPriority = !sideBySide && keepsBottom ? holding : low
        self.autosaveName = autosaveName
        self.sideBySide = sideBySide
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = sideBySide
        splitView.dividerStyle = .thin
        let folded = (topItem.isCollapsed, bottomItem.isCollapsed)
        addSplitViewItem(topItem)
        addSplitViewItem(bottomItem)
        placesInMiddle = sideBySide && UserDefaults.standard.object(forKey: "NSSplitView Subview Frames \(autosaveName)") == nil
        // Once both parts are in: the name puts back the heights saved under it, and what it says was folded is
        // given back to what the window shows now.
        splitView.autosaveName = autosaveName
        topItem.isCollapsed = folded.0
        bottomItem.isCollapsed = folded.1
    }

    // Puts the divider in the middle the first time the parts go side by side, once the split view has its width.
    override func viewDidLayout() {
        super.viewDidLayout()
        let width = splitView.bounds.width
        guard placesInMiddle, width >= topItem.minimumThickness + bottomItem.minimumThickness + splitView.dividerThickness else {
            return
        }
        placesInMiddle = false
        splitView.setPosition(((width - splitView.dividerThickness) / 2).rounded(), ofDividerAt: 0)
    }

    /// Gives the parts what they show now, their least heights, and folds away or brings back each one.
    func update(
        top: AnyView?, bottom: AnyView?, topMinimum: CGFloat, bottomMinimum: CGFloat, showsTop: Bool, showsBottom: Bool
    ) {
        if let top {
            topHost.rootView = top
        }
        if let bottom {
            bottomHost.rootView = bottom
        }
        topItem.minimumThickness = topMinimum
        bottomItem.minimumThickness = bottomMinimum
        fold(topItem, !showsTop)
        fold(bottomItem, !showsBottom)
    }

    // Folds a part away or brings it back, with the animation of macOS once the split view is on screen.
    private func fold(_ item: NSSplitViewItem, _ folded: Bool) {
        guard item.isCollapsed != folded else {
            return
        }
        if isViewLoaded, view.window != nil {
            item.animator().isCollapsed = folded
        } else {
            item.isCollapsed = folded
        }
    }

    /// How far to each side of its line the thin divider can be taken, as in Mail or Xcode.
    static let grabMargin: CGFloat = 4

    // The thin divider is taken a few points to each side of its line; a hidden one, beside a part folded away, never.
    override func splitView(
        _ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect,
        ofDividerAt dividerIndex: Int
    ) -> NSRect {
        let rect = super.splitView(splitView, effectiveRect: proposedEffectiveRect, forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        let items = splitViewItems
        guard !rect.isEmpty, items.indices.contains(dividerIndex + 1),
              !items[dividerIndex].isCollapsed, !items[dividerIndex + 1].isCollapsed
        else {
            return rect
        }
        let margin = Self.grabMargin
        let wide = splitView.isVertical ? drawnRect.insetBy(dx: -margin, dy: 0) : drawnRect.insetBy(dx: 0, dy: -margin)
        return rect.union(wide)
    }

    // A part folded away shows no divider: nothing can be dragged out of it.
    override func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool {
        let items = splitViewItems
        guard items.indices.contains(dividerIndex), items.indices.contains(dividerIndex + 1) else {
            return super.splitView(splitView, shouldHideDividerAt: dividerIndex)
        }
        return items[dividerIndex].isCollapsed || items[dividerIndex + 1].isCollapsed
    }
}
