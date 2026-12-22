// swift-tools-version: 6.0

import PackageDescription

// The list bench's shared data, on its own for the base ref (msb-ios-metal-baseref): the list fixtures (50 / 500 /
// 5,000 workspaces, groups, pins, badges), the live-update script both platforms replay and the bench record both
// platforms print. Foundation only. The Metal renderer target (CmuxMetalList) is left out here: the base ref benches
// the UIKit Workspaces list only.
let package = Package(
    name: "CmuxMetalList",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CmuxMetalListCore", targets: ["CmuxMetalListCore"]),
    ],
    targets: [
        .target(
            name: "CmuxMetalListCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CmuxMetalListTests",
            dependencies: ["CmuxMetalListCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
