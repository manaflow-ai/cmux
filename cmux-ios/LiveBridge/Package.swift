// swift-tools-version: 6.2

import PackageDescription

// CmuxLiveBridge: the one adapter from the cmux iPhone app's ports (CmuxDomain) onto the existing
// data plane (cmux-next-ios/CmuxMobileKit: sign-in, the Mac link, workspace sync, Chiefs).
//
// This is the only package of cmux-ios/ that may import a CmuxMobile* module. Nothing old appears
// in its public API: the app sees `LiveEnvironment`, `LiveAccount` and the CmuxDomain ports, so a
// piece of the old data plane can be replaced here without touching a screen.
//
// CmuxLiveTabContent: what a workspace's tabs show (`LiveTabContent`, a `TabContentProvider` of
// CmuxWorkspacesFeature). It hosts the existing terminal renderer and its sessions as they are;
// the two targets speak through the `package`-access `TabContentAccess`.
let package = Package(
    name: "CmuxLiveBridge",
    platforms: [.iOS(.v26)],
    products: [
        .library(name: "CmuxLiveBridge", targets: ["CmuxLiveBridge"]),
        .library(name: "CmuxLiveTabContent", targets: ["CmuxLiveTabContent"]),
    ],
    dependencies: [
        .package(path: "../Modules"),
        .package(path: "../../cmux-next-ios/CmuxMobileKit"),
        // The old Chief sessions are spoken to in these two packages' types (messages, questions).
        .package(path: "../../Packages/iOS/CmuxConversation"),
        .package(path: "../../Packages/Shared/CmuxAgentQuestion"),
    ],
    targets: [
        .target(
            name: "CmuxLiveBridge",
            dependencies: [
                .product(name: "CmuxDomain", package: "Modules"),
                .product(name: "CmuxConversationCore", package: "CmuxConversation"),
                .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
                .product(name: "CmuxMobileAuth", package: "CmuxMobileKit"),
                .product(name: "CmuxMobileChief", package: "CmuxMobileKit"),
                .product(name: "CmuxMobileLive", package: "CmuxMobileKit"),
                .product(name: "CmuxMobileModel", package: "CmuxMobileKit"),
                .product(name: "CmuxMobileTransport", package: "CmuxMobileKit"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        .target(
            name: "CmuxLiveTabContent",
            dependencies: [
                "CmuxLiveBridge",
                .product(name: "CmuxDomain", package: "Modules"),
                .product(name: "CmuxDesignSystem", package: "Modules"),
                .product(name: "CmuxWorkspacesFeature", package: "Modules"),
                // The terminal renderer and its sessions, reused as they are.
                .product(name: "CmuxMobileTerminal", package: "CmuxMobileKit"),
                // Files and Links' source type.
                .product(name: "CmuxMobileArtifacts", package: "CmuxMobileKit"),
                // The swipe-back exclusion the terminal's key bar registers in, the quiet bound.
                .product(name: "CmuxMobileDesign", package: "CmuxMobileKit"),
                // A Mac's terminal session and its link.
                .product(name: "CmuxMobileLive", package: "CmuxMobileKit"),
                // Composer drafts, the memory-pressure hook.
                .product(name: "CmuxMobileModel", package: "CmuxMobileKit"),
                // Attachment uploads.
                .product(name: "CmuxMobileTransport", package: "CmuxMobileKit"),
                // Connected Devices, the existing sheet a terminal's page menu opens.
                .product(name: "CmuxMobileSettings", package: "CmuxMobileKit"),
                // The kept-frame store and the reattach line's rules.
                .product(name: "CmuxMobileWorkspaces", package: "CmuxMobileKit"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
    ]
)
