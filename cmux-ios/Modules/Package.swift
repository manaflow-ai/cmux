// swift-tools-version: 6.2

import PackageDescription

// The cmux iPhone app's own modules (cmux-ios/README.md has the map and one diagram per module).
//
// Nothing here may depend on cmux-next-ios/CmuxMobileKit: the app talks to the outside world only
// through the ports in CmuxDomain. The one adapter onto the existing data plane lives in its own
// package (../LiveBridge), so this package builds, previews and tests without the Rust link, the
// Stack SDK or a Mac.
//
// Layers, top to bottom (a target may only depend on targets below it):
//   CmuxAppShell
//   CmuxSessionFeature  CmuxChiefsFeature  CmuxWorkspacesFeature  CmuxSettingsFeature
//   CmuxFeatureKit  CmuxFixtures
//   CmuxPagedList  CmuxDomain
//   CmuxDesignSystem
let swift: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("ExistentialAny"),
]

let package = Package(
    name: "CmuxModules",
    platforms: [.iOS(.v26)],
    products: [
        .library(name: "CmuxAppShell", targets: ["CmuxAppShell"]),
        .library(name: "CmuxDomain", targets: ["CmuxDomain"]),
        .library(name: "CmuxFixtures", targets: ["CmuxFixtures"]),
        .library(name: "CmuxDesignSystem", targets: ["CmuxDesignSystem"]),
        .library(name: "CmuxPagedList", targets: ["CmuxPagedList"]),
        .library(name: "CmuxFeatureKit", targets: ["CmuxFeatureKit"]),
        .library(name: "CmuxSessionFeature", targets: ["CmuxSessionFeature"]),
        .library(name: "CmuxChiefsFeature", targets: ["CmuxChiefsFeature"]),
        .library(name: "CmuxWorkspacesFeature", targets: ["CmuxWorkspacesFeature"]),
        .library(name: "CmuxSettingsFeature", targets: ["CmuxSettingsFeature"]),
    ],
    dependencies: [
        // UI libraries the team built for the iPhone app and keeps reusing: the Messages-style
        // conversation and the Safari-style tabs. Both are standalone; neither knows the data plane.
        .package(path: "../../Packages/iOS/CmuxConversation"),
        .package(path: "../../Packages/iOS/CmuxTabsKit"),
    ],
    targets: [
        // Tokens and components. No dependencies.
        .target(name: "CmuxDesignSystem", swiftSettings: swift),
        // The one infinite list: pages by cursor, a window of rows in memory, the rest on disk.
        .target(name: "CmuxPagedList", dependencies: ["CmuxDesignSystem"], swiftSettings: swift),
        // Entities and ports. Foundation and Observation only.
        .target(name: "CmuxDomain", swiftSettings: swift),
        // In-memory ports for previews, UI tests and the offline demo.
        .target(name: "CmuxFixtures", dependencies: ["CmuxDomain"], swiftSettings: swift),
        // What every feature shares: the environment of ports, repository-to-list adapters, list rows.
        .target(
            name: "CmuxFeatureKit",
            dependencies: ["CmuxDomain", "CmuxDesignSystem", "CmuxPagedList"],
            swiftSettings: swift
        ),
        .target(
            name: "CmuxSessionFeature",
            dependencies: ["CmuxFeatureKit", "CmuxDomain", "CmuxDesignSystem"],
            // The Google and GitHub marks and Geist SemiBold (the welcome's wordmark).
            resources: [.process("Resources")],
            swiftSettings: swift
        ),
        .target(
            name: "CmuxChiefsFeature",
            dependencies: [
                "CmuxFeatureKit", "CmuxDomain", "CmuxDesignSystem", "CmuxPagedList",
                .product(name: "CmuxConversationCore", package: "CmuxConversation"),
                .product(name: "CmuxConversationUI", package: "CmuxConversation"),
            ],
            swiftSettings: swift
        ),
        .target(
            name: "CmuxWorkspacesFeature",
            dependencies: [
                "CmuxFeatureKit", "CmuxDomain", "CmuxDesignSystem", "CmuxPagedList",
                .product(name: "CmuxTabsKit", package: "CmuxTabsKit"),
            ],
            swiftSettings: swift
        ),
        .target(
            name: "CmuxSettingsFeature",
            dependencies: ["CmuxFeatureKit", "CmuxDomain", "CmuxDesignSystem", "CmuxPagedList"],
            swiftSettings: swift
        ),
        // The root: the session gate, the three tabs, navigation.
        .target(
            name: "CmuxAppShell",
            dependencies: [
                "CmuxFeatureKit", "CmuxDomain", "CmuxDesignSystem",
                "CmuxSessionFeature", "CmuxChiefsFeature", "CmuxWorkspacesFeature", "CmuxSettingsFeature",
            ],
            swiftSettings: swift
        ),
        .testTarget(name: "CmuxDomainTests", dependencies: ["CmuxDomain", "CmuxFixtures"], swiftSettings: swift),
        .testTarget(name: "CmuxDesignSystemTests", dependencies: ["CmuxDesignSystem"], swiftSettings: swift),
        .testTarget(name: "CmuxPagedListTests", dependencies: ["CmuxPagedList"], swiftSettings: swift),
    ]
)
