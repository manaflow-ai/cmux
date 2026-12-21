// swift-tools-version: 6.0

import PackageDescription

// One Metal list renderer for the Mac sidebar and the iPhone Workspaces list (a prototype behind a debug switch,
// beside the current views). README.md has the design and the bench.
//
// - CmuxMetalListCore: the list fixtures (50 / 500 / 5,000 workspaces, groups, pins, badges), the live-update
//   script both platforms replay, the bench record both platforms print, and the row model, height index and
//   motion springs. Foundation, CoreText and CoreGraphics only: no Metal, AppKit or UIKit.
// - CmuxMetalList: the glyph atlas (the Metal transcript's design), the Metal renderer, the NSView and UIView hosts,
//   accessibility and frame statistics.
let package = Package(
    name: "CmuxMetalList",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CmuxMetalList", targets: ["CmuxMetalList"]),
        .library(name: "CmuxMetalListCore", targets: ["CmuxMetalListCore"]),
    ],
    targets: [
        .target(
            name: "CmuxMetalListCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "CmuxMetalList",
            dependencies: ["CmuxMetalListCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CmuxMetalListTests",
            dependencies: ["CmuxMetalListCore", "CmuxMetalList"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
