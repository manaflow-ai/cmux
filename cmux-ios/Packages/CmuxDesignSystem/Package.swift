// swift-tools-version: 6.2
import PackageDescription

// CmuxDesignSystem: the iPhone app's tokens and components. It depends on nothing but SwiftUI,
// so every feature can import it and no feature can leak into it.
let package = Package(
    name: "CmuxDesignSystem",
    defaultLocalization: "en",
    platforms: [.iOS(.v26)],
    products: [.library(name: "CmuxDesignSystem", targets: ["CmuxDesignSystem"])],
    targets: [
        .target(name: "CmuxDesignSystem", swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "CmuxDesignSystemTests", dependencies: ["CmuxDesignSystem"]),
    ]
)
