// swift-tools-version: 6.0

import PackageDescription

// Latency and quality of the iPhone app's feature surfaces (RPC by method, terminal echo,
// visible and render, browser / GUI / simulator streams, uploads and downloads, push open),
// for cmux-next-ios/docs/OBSERVABILITY.md. The kit's modules depend on it to time what they do;
// it hands each sample to the shared `LatencyRecorder` (CmuxTelemetryUplink), which owns the
// window, the histogram and the foreground and suspension rules. What stays here is specific
// to a surface: which requests are timed and sampled, key-to-echo correlation, freeze
// detection and the stream-quality window.
let package = Package(
    name: "CmuxSurfaceLatency",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CmuxSurfaceLatency", targets: ["CmuxSurfaceLatency"]),
    ],
    dependencies: [
        .package(path: "../CmuxTelemetryUplink"),
    ],
    targets: [
        .target(
            name: "CmuxSurfaceLatency",
            dependencies: [
                .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
        .testTarget(
            name: "CmuxSurfaceLatencyTests",
            dependencies: [
                "CmuxSurfaceLatency",
                .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
