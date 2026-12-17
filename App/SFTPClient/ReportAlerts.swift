// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser

extension WindowAlert {
    /// Tells why an operation on one row did not happen.
    static func operationFailure(title: String, message: String, identity: AlertIdentity, context: WindowContext) -> WindowAlert {
        WindowAlert(basic(title, message, buttons: [String(localized: "OK")]), identity: identity) { [weak context] index in
            if index != nil {
                context?.dismissOperationSheet()
            }
        }
    }

    /// Tells how an operation on several rows ended: how much was done, and what failed and why, each name as it is inside
    /// the folder the operation was done in.
    static func operationReport(
        _ report: PaneOperations.Report, side: PaneSide, identity: AlertIdentity, context: WindowContext
    ) -> WindowAlert {
        let folder = context.reportFolder(of: side)
        let failures = report.failures.map { (name: AlertAccessory.relative($0.name, to: folder), reason: Texts.operationFailure($0.reason)) }
        let alert = reportAlert(
            Texts.reportTitle(report), route: folder.map { place($0, side: side, context: context) },
            done: report.done > 0 ? Texts.reportDone(report) : nil, failures: failures, count: report.failureCount, listHeight: 240
        )
        return WindowAlert(alert, identity: identity) { [weak context] index in
            if index != nil {
                context?.dismissReport(of: side)
            }
        }
    }

    /// Tells how a copy ended: from where to where, what was copied, skipped and left out, and what failed and why.
    static func transferReport(
        _ report: TransferQueue.Report, of item: TransferQueue.Item, identity: AlertIdentity, context: WindowContext
    ) -> WindowAlert {
        let failures = report.failures.map { (name: $0.name, reason: Texts.transferFailure($0.reason)) }
        let done = Texts.transferReportDone(report)
        let alert = reportAlert(
            Texts.transferReportTitle(report), route: Texts.transferRoute(item), done: done.isEmpty ? nil : done,
            failures: failures, count: report.failureCount, listHeight: 260
        )
        return WindowAlert(alert, identity: identity) { [weak context] index in
            if index != nil {
                context?.shownTransferReport = nil
            }
        }
    }

    // A report with a title, where it was done, what was done and the failures kept under them; when every failure has the
    // same reason, it is said once beside what was done and the list carries only names.
    private static func reportAlert(
        _ title: String, route: String?, done: String?, failures: [(name: String, reason: String)], count: Int,
        listHeight: CGFloat
    ) -> NSAlert {
        let reasons = Set(failures.map(\.reason))
        // Only when every failure is known: those past the ones kept may have had another reason.
        let common = failures.count == count && reasons.count == 1 ? reasons.first : nil
        let outcome = [done, common].compactMap { $0 }.joined(separator: " ")
        let text = [route, outcome].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        let alert = basic(title, text, buttons: [String(localized: "OK")])
        if !failures.isEmpty {
            alert.accessoryView = AlertAccessory.failures(
                failures.map { (name: Formatting.isolated($0.name), reason: common == nil ? $0.reason : nil) },
                more: count - failures.count, upTo: listHeight
            )
        }
        return alert
    }
}
