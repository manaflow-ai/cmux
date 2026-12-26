// swift-tools-version: 6.0

import PackageDescription

// The record shape and the one entry point every iPhone observability lane writes to
// (cmux-next-ios/docs/OBSERVABILITY.md). Pure Foundation, no SDK. The uplink itself (disk
// outbox, batching, upload to the mobile API, which exports to Axiom) lands in its own PR
// behind this same `TelemetryUplink.submit`.
let package = Package(
    name: "CmuxTelemetryUplink",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CmuxTelemetryUplink", targets: ["CmuxTelemetryUplink"]),
    ],
    targets: [
        .target(
            name: "CmuxTelemetryUplink",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
        .testTarget(
            name: "CmuxTelemetryUplinkTests",
            dependencies: ["CmuxTelemetryUplink"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
