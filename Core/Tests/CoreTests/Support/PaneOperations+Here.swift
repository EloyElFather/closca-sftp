// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

@testable import Browser
@testable import Core

/// The operations at the place the pane shows when they are called, which is what most tests mean.
@MainActor
extension PaneOperations {
    func rename(_ name: FileName, to text: String) async -> OperationFailure? {
        await rename(name, to: text, at: place!)
    }

    func makeDirectory(named text: String) async -> OperationFailure? {
        await makeDirectory(named: text, at: place!)
    }

    func makeFile(named text: String) async -> OperationFailure? {
        await makeFile(named: text, at: place!)
    }

    func delete(_ names: Set<FileName>) async {
        await delete(names, at: place!)
    }

    func moveToTrash(_ names: Set<FileName>) async -> Set<FileName> {
        (try? await moveToTrash(names, at: place!).get()) ?? []
    }

    func setPermissions(_ change: PermissionChange, of names: Set<FileName>) async {
        await setPermissions(change, of: names, at: place!)
    }
}
