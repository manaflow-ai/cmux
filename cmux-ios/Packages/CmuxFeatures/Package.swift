// swift-tools-version: 6.2
import PackageDescription

// CmuxFeatures: one target per screen area. A feature depends on CmuxCore (what it shows) and
// CmuxDesignSystem (how it looks), never on another feature; FeatureSupport holds what they share. AppShell is the only target that
// knows every feature; it composes them into the tab bar.
let feature: [Target.Dependency] = [
    .product(name: "CmuxCore", package: "CmuxCore"),
    .product(name: "CmuxDesignSystem", package: "CmuxDesignSystem"),
]
let support: [Target.Dependency] = feature + ["FeatureSupport"]
let swift6: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "CmuxFeatures",
    defaultLocalization: "en",
    platforms: [.iOS(.v26)],
    products: [.library(name: "AppShell", targets: ["AppShell"])],
    dependencies: [
        .package(path: "../CmuxCore"),
        .package(path: "../CmuxDesignSystem"),
    ],
    targets: [
        // What features share that is about this app, not about looks: list loading, the Teams button.
        .target(name: "FeatureSupport", dependencies: feature, swiftSettings: swift6),
        .target(name: "OnboardingFeature", dependencies: support, swiftSettings: swift6),
        .target(name: "HomeFeature", dependencies: support, swiftSettings: swift6),
        .target(name: "WorkspacesFeature", dependencies: support, swiftSettings: swift6),
        .target(name: "FeedFeature", dependencies: support, swiftSettings: swift6),
        .target(name: "SettingsFeature", dependencies: support, swiftSettings: swift6),
        .testTarget(name: "FeatureTests", dependencies: support + ["HomeFeature", "WorkspacesFeature", "FeedFeature", "AppShell"]),
        .target(
            name: "AppShell",
            dependencies: support + ["OnboardingFeature", "HomeFeature", "WorkspacesFeature", "FeedFeature", "SettingsFeature"],
            swiftSettings: swift6
        ),
    ]
)
