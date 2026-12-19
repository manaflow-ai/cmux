// swift-tools-version: 6.2

import PackageDescription

// CmuxTabsKit: a Mobile Safari style tab experience (tab grid, zoom
// transitions, pinch, floating glass toolbar) for any tab content.
// Integration guide: README.md. The UI is iOS 26+; the pure logic also
// builds on macOS so `swift test` runs on a Mac.
let package = Package(
    name: "CmuxTabsKit",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [
        .library(name: "CmuxTabsKit", targets: ["CmuxTabsKit"]),
    ],
    dependencies: [
        // MobileKeyboardPopHold: the bottom row stays on its screen through a back swipe.
        .package(path: "../CmuxMobileSupport"),
        // The New Agent Chat row's trio mark (`TabsKitNewTabOption.agents`).
        .package(path: "../../Shared/CmuxAgentBrands"),
    ],
    targets: [
        .target(name: "CmuxTabsKit", dependencies: [
            .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
            .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
        ]),
        .testTarget(name: "CmuxTabsKitTests", dependencies: ["CmuxTabsKit"]),
    ],
    swiftLanguageModes: [.v6]
)
