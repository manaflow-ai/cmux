// swift-tools-version: 6.0
// SPDX-License-Identifier: GPL-3.0-or-later
// The one agent cursor every agent surface draws: Computer Use's desktop
// overlay (cmux Remote) and browser use in the cmux app's window overlay.
// CoreAnimation layers only; each host supplies a parent layer and its own
// coordinate orientation. scripts/cmux-next/check-one-agent-cursor.py keeps
// it the only one.
import PackageDescription

let package = Package(
    name: "CmuxAgentCursorKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CmuxAgentCursorKit", targets: ["CmuxAgentCursorKit"]),
    ],
    dependencies: [
        .package(path: "../CmuxAgentCursor"),
    ],
    targets: [
        .target(
            name: "CmuxAgentCursorKit",
            dependencies: [.product(name: "CmuxAgentCursor", package: "CmuxAgentCursor")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "CmuxAgentCursorKitTests",
            dependencies: ["CmuxAgentCursorKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
