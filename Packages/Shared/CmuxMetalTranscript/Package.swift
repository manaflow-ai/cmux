// swift-tools-version: 6.0

import PackageDescription

// One Metal agent-chat transcript for the Mac and iPhone apps (a prototype behind a debug switch, beside the
// current React pane on the Mac and the UIKit list on the phone). README.md has the design.
//
// - CmuxMetalTranscriptCore: the document (items, blocks, prefix sums), CoreText block layout, selection, the
//   fixture generator. Foundation, CoreText and CoreGraphics only: no Metal, AppKit or UIKit, so it can move to
//   Rust behind the same interface once the iPhone links a crate before merge (CmuxMobileFFI is a pinned release).
// - CmuxMetalTranscript: the glyph atlas, the Metal renderer, the NSView and UIView hosts, accessibility, frame
//   statistics and the bench driver.
let package = Package(
    name: "CmuxMetalTranscript",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CmuxMetalTranscript", targets: ["CmuxMetalTranscript"]),
        .library(name: "CmuxMetalTranscriptCore", targets: ["CmuxMetalTranscriptCore"]),
    ],
    targets: [
        .target(
            name: "CmuxMetalTranscriptCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "CmuxMetalTranscript",
            dependencies: ["CmuxMetalTranscriptCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CmuxMetalTranscriptTests",
            dependencies: ["CmuxMetalTranscriptCore", "CmuxMetalTranscript"],
            resources: [.copy("expected-sha256.json")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
