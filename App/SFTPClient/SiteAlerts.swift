// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser

extension WindowAlert {
    /// Asks before deleting a saved site, with Cancel as the button of Return and Escape and Delete in red.
    ///
    /// The password no other site nor recent goes to is forgotten too, unless the person unchecks the box; the box shows
    /// only for such a password, and it goes only if it is still the one shown when the person confirms.
    static func deleteSite(_ entry: ServerEntry, identity: AlertIdentity, context: WindowContext) -> WindowAlert {
        let alert = basic(
            String(localized: "Delete the site “\(Formatting.isolated(entry.title))”?"),
            Formatting.isolated(entry.destination) + "\n" + String(localized: "Only the list of saved sites changes."),
            buttons: [String(localized: "Cancel"), String(localized: "Delete")], destructive: 1
        )
        let catalog = context.model.catalog
        let orphaned = catalog.orphanedPassword(removing: entry)
        if let account = orphaned?.passwords.first {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "Also forget the password for \(Formatting.isolated(account))")
            alert.suppressionButton?.state = .on
        }
        return WindowAlert(alert, identity: identity) { [weak alert, weak context] index in
            guard let context, let index else {
                return
            }
            guard index == 1 else {
                context.siteToDelete = nil
                return
            }
            let forgets = alert?.showsSuppressionButton == true && alert?.suppressionButton?.state == .on
            let still = catalog.orphanedPassword(removing: entry)
            context.deleteSite(entry, forgetting: forgets && still == orphaned ? orphaned : nil)
        }
    }

    /// Asks before forgetting saved secrets, naming each account and key, with Cancel as the button of Return and Escape
    /// and Forget in red.
    static func forget(_ request: ForgetRequest, identity: AlertIdentity, context: WindowContext) -> WindowAlert {
        let names = request.passwords.map { String(localized: "Password for \(Formatting.isolated($0))") }
            + request.passphrases.map { String(localized: "Passphrase for key \(Formatting.isolated($0))") }
        let title: String
        if request.passphrases.isEmpty, request.passwords.count == 1, let account = request.passwords.first {
            title = String(localized: "Forget the saved password for \(Formatting.isolated(account))?")
        } else if request.passwords.isEmpty, request.passphrases.count == 1, let key = request.passphrases.first {
            title = String(localized: "Forget the saved passphrase for key \(Formatting.isolated(key))?")
        } else {
            title = String(localized: "Forget \(names.count) saved passwords and passphrases?")
        }
        let alert = basic(
            title, String(localized: "It is removed from the keychain; the next connection asks for it."),
            buttons: [String(localized: "Cancel"), String(localized: "Forget")], destructive: 1
        )
        if names.count > 1 {
            alert.accessoryView = AlertAccessory.names(names, more: 0)
        }
        return WindowAlert(alert, identity: identity) { [weak context] index in
            guard let context, let index else {
                return
            }
            if index == 1 {
                context.forget(request)
            } else {
                context.forgetToConfirm = nil
            }
        }
    }
}
