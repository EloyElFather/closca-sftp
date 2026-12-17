// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing

private final class BundleAnchor {}

/// Returns where a program of this package is: the build leaves it in the same folder as the bundle with these tests.
func builtProductURL(_ name: String) -> URL {
    Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent().appendingPathComponent(name)
}

/// Finds a program of this package, and records an issue if it is not there.
func builtProduct(_ name: String) throws -> URL {
    let url = builtProductURL(name)
    try #require(
        FileManager.default.isExecutableFile(atPath: url.path),
        "\(name) was not found next to the tests, in \(url.deletingLastPathComponent().path)"
    )
    return url
}
