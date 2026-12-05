// swift-tools-version: 6.0

import PackageDescription

// Latency and quality of the iPhone app's feature surfaces (RPC by method, terminal echo,
// visible and render, browser / GUI / simulator streams, uploads and downloads, push open),
// for cmux-next-ios/docs/OBSERVABILITY.md. The core target is Foundation only: the kit's
// modules depend on it to time what they do and hand each sample to a `LatencySink`. The
// uplink target turns samples into `latency_window` records for `TelemetryUplink`; it is the
// stand-in for the shared `LatencyRecorder` until that lands, and only the app links it.
let package = Package(
    name: "CmuxSurfaceLatency",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CmuxSurfaceLatency", targets: ["CmuxSurfaceLatency"]),
        .library(name: "CmuxSurfaceLatencyUplink", targets: ["CmuxSurfaceLatencyUplink"]),
    ],
    dependencies: [
        .package(path: "../CmuxTelemetryUplink"),
    ],
    targets: [
        .target(
            name: "CmuxSurfaceLatency",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "CmuxSurfaceLatencyUplink",
            dependencies: [
                "CmuxSurfaceLatency",
                .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "CmuxSurfaceLatencyTests",
            dependencies: [
                "CmuxSurfaceLatency",
                "CmuxSurfaceLatencyUplink",
                .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
