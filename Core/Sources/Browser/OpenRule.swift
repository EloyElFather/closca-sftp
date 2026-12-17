// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// Decides what opening a file of the server does, from its name, its kind and its first bytes; it asks macOS nothing.
public enum OpenRule {
    /// A viewer of the system, never changed by a preference.
    public enum Viewer: Equatable, Sendable {
        case preview, quickTime

        /// The path of its app: `/System/Applications/Preview.app` or `/System/Applications/QuickTime Player.app`.
        public var appPath: String {
            switch self {
            case .preview:
                "/System/Applications/Preview.app"
            case .quickTime:
                "/System/Applications/QuickTime Player.app"
            }
        }
    }

    /// What is done with a file.
    public enum Decision: Equatable, Sendable {
        /// Downloaded and shown with a viewer of the system, without looking at its bytes.
        case view(Viewer)
        /// A candidate to edit: its first bytes decide, before downloading and again after.
        case edit
        /// Not opened, and why.
        case refuse(Refusal)
    }

    /// Why a file is not opened.
    public enum Refusal: Equatable, Sendable {
        /// Not a regular file, nor a link to one.
        case notRegularFile
        /// The name cannot be a name of this Mac (`MacName`).
        case name(SkipReason)
        /// Its first bytes are not text.
        case notText
    }

    /// How many bytes from the start of a file tell whether it is text.
    public static let sniffLength = 8_192
    /// The most bytes opened at once, counted in all, without asking first.
    public static let askAboveBytes: UInt64 = 100 * 1_048_576
    /// The most files opened at once without asking first.
    public static let askAboveCount = 10
    /// The files opened with a viewer of the system: lowercase extension to viewer.
    public static let viewers: [String: Viewer] = [
        "png": .preview, "jpg": .preview, "jpeg": .preview, "gif": .preview, "tif": .preview,
        "tiff": .preview, "heic": .preview, "webp": .preview, "bmp": .preview, "pdf": .preview,
        "mp3": .quickTime, "m4a": .quickTime, "wav": .quickTime, "aif": .quickTime, "aiff": .quickTime,
        "mp4": .quickTime, "m4v": .quickTime, "mov": .quickTime,
    ]

    /// Decides from the name of the row and whether it is, or leads to, a regular file.
    public static func decide(name: FileName, isRegularFile: Bool) -> Decision {
        guard isRegularFile else {
            return .refuse(.notRegularFile)
        }
        if let reason = MacName.refusal(of: name) {
            return .refuse(.name(reason))
        }
        if let ext = pathExtension(of: name), let viewer = viewers[ext] {
            return .view(viewer)
        }
        return .edit
    }

    /// Tells whether bytes read from the start of a file are text: no zero byte in the first `sniffLength`.
    public static func isText(_ start: [UInt8]) -> Bool {
        !start.prefix(sniffLength).contains(0)
    }

    /// The extension of a name: the ASCII bytes after its last dot, lowercased; `nil` if there is none or it is not ASCII.
    ///
    /// A dot that is the first byte starts a hidden name, not an extension: `.htaccess` has none.
    public static func pathExtension(of name: FileName) -> String? {
        guard let dot = name.bytes.lastIndex(of: 0x2E), dot > 0 else {
            return nil
        }
        let tail = name.bytes[(dot + 1)...]
        guard tail.allSatisfy({ $0 < 0x80 }) else {
            return nil
        }
        return String(decoding: tail, as: UTF8.self).lowercased()
    }

    /// Tells whether opening files of these sizes must be asked first: more than `askAboveCount` files,
    /// more than `askAboveBytes` in all, or a size that is not known.
    ///
    /// The sizes come from the server: they are added up without ever overflowing.
    public static func mustAsk(sizes: [UInt64?]) -> Bool {
        guard sizes.count <= askAboveCount else {
            return true
        }
        var total: UInt64 = 0
        for size in sizes {
            guard let size else {
                return true
            }
            let (sum, overflowed) = total.addingReportingOverflow(size)
            guard !overflowed, sum <= askAboveBytes else {
                return true
            }
            total = sum
        }
        return false
    }
}
