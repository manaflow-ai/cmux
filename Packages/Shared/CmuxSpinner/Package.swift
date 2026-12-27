// swift-tools-version: 6.0

import PackageDescription

// The one spinner family of the cmux surfaces outside CmuxNextDesign (the iPhone app, the shared
// Home and Screen packages): on the phone spokes, or dots for an agent at work; on the Mac the
// classic arc. Each moves on the spinner period, the period every cmux spinner turns at
// (schemas/motion-scale/motion-scale.json `spinner`; Leo 2026-11-07: "Let's have all our spinners
// go at that speed."). The macOS app's own spinners draw the same classic arc in CmuxNextDesign's
// StatusIndicatorLayer on the same period.
let package = Package(
    name: "CmuxSpinner",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CmuxSpinner", targets: ["CmuxSpinner"]),
    ],
    targets: [
        .target(
            name: "CmuxSpinner",
            resources: [.process("Resources")],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
        .testTarget(
            name: "CmuxSpinnerTests",
            dependencies: ["CmuxSpinner"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
