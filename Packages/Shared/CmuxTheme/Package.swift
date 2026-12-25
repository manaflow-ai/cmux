// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CmuxTheme",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "CmuxTheme",
            targets: ["CmuxTheme"]
        ),
    ],
    targets: [
        .target(
            name: "CmuxTheme",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
        .testTarget(
            name: "CmuxThemeTests",
            dependencies: ["CmuxTheme"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
