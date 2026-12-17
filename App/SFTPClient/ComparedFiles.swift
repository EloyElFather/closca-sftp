// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// A file as a comparison of two files shows it: what it is, its size and its date.
struct ComparedFile {
    let label: String
    let size: UInt64?
    let modified: Date?
}

/// Two files side by side, each under the icon of their kind, as the Finder shows a file that already exists.
struct ComparedFiles: View {
    let files: [(label: String, size: String, date: String)]
    let icon: NSImage

    /// Makes the view of the files compared, sized to go under the text of an alert.
    ///
    /// Two sizes that round to the same text but differ are told apart by their bytes.
    @MainActor
    static func view(icon: NSImage, _ files: [ComparedFile]) -> NSView {
        let sizes = files.map { $0.size.map(Formatting.bytes) }
        let exact = Set(sizes).count < sizes.count && Set(files.map(\.size)).count == files.count
        let shown = files.map { file in
            (
                label: file.label,
                size: file.size.map { exact ? "\($0.formatted()) B" : Formatting.bytes($0) } ?? Formatting.missing,
                date: file.modified.map(Formatting.shortDate) ?? Formatting.missing
            )
        }
        return AlertAccessory.hosting(ComparedFiles(files: shown, icon: icon))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            ForEach(files.indices, id: \.self) { index in
                VStack(spacing: 2) {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 48, height: 48)
                        .accessibilityHidden(true)
                    Text(files[index].label)
                        .font(.callout.weight(.medium))
                        .multilineTextAlignment(.center)
                    Text(files[index].size)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Text(files[index].date)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(width: 120)
            }
        }
        .padding(.vertical, 6)
        .frame(width: AlertAccessory.width)
    }
}
