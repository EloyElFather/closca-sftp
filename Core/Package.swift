// swift-tools-version: 6.4
// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import PackageDescription

let settings: [SwiftSetting] = [
    .enableUpcomingFeature("ApproachableConcurrency"),
]

let package = Package(
    name: "Core",
    platforms: [
        // The version the code is built for today. The app has not fixed its minimum yet.
        .macOS(.v14),
    ],
    products: [
        .library(name: "Core", targets: ["Core"]),
        .library(name: "Browser", targets: ["Browser"]),
    ],
    targets: [
        .target(
            name: "Core",
            swiftSettings: settings
        ),
        // What a window shows and does, without any of its views.
        .target(
            name: "Browser",
            dependencies: ["Core"],
            swiftSettings: settings
        ),
        .executableTarget(
            name: "sftp-probe",
            dependencies: ["Core"],
            swiftSettings: settings
        ),
        .executableTarget(
            name: "sftp-askpass",
            dependencies: ["Core"],
            swiftSettings: settings
        ),
        .testTarget(
            name: "CoreTests",
            // The tests run the built programs, so they have to be built before them.
            dependencies: ["Core", "Browser", "sftp-probe", "sftp-askpass"],
            swiftSettings: settings
        ),
    ]
)
