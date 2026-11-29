// swift-tools-version: 6.2

import PackageDescription

// RFB (VNC) over a WebRTC data channel: the viewer's RFBTransport, the host
// bridge from the channel to a VNC server (macOS Screen Sharing), pairing
// links, and `cmux-vnc-host`. Signaling and ICE come from the cmux-vnc-signal
// Worker (experiments/cmux-vnc-ios/signal). libwebrtc is the build the CmuxLink
// WebRTC lanes pin (stasel/WebRTC M154).
let swiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("ExistentialAny"),
]

let package = Package(
    name: "CmuxVNCWebRTC",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "CmuxVNCWebRTC", targets: ["CmuxVNCWebRTC"]),
        // The libwebrtc half (ScreenEngineABI.swift), as its own image: the macOS app embeds it
        // without linking it and dlopens it on the first screen stream, so dyld does not load
        // WebRTC.framework before main() (CMUX-631: "app bounces on the dock once when it opens").
        .library(name: "CmuxScreenEngine", type: .dynamic, targets: ["CmuxScreenEngine"]),
        // The same engine linked in (iOS, cmux Remote): found by its Objective-C class name.
        .library(name: "CmuxScreenEngineStatic", targets: ["CmuxScreenEngine"]),
        // libwebrtc itself, for an app that also talks WebRTC on its own (cmux-next iOS's
        // Chief calls), so the app links one WebRTC.framework.
        .library(name: "WebRTC", targets: ["WebRTC"]),
        .executable(name: "cmux-vnc-host", targets: ["cmux-vnc-host"]),
    ],
    dependencies: [
        .package(path: "../CmuxEgress"),
        .package(path: "../CmuxVNC"),
    ],
    targets: [
        .binaryTarget(
            name: "WebRTC",
            url: "https://github.com/stasel/WebRTC/releases/download/154.0.0/WebRTC-M154.xcframework.zip",
            checksum: "a2bcdda93578c82452ceb6e49d54a2746e1bcb4caf7c2fa601ffac8028b58c16"
        ),
        // No WebRTC here: CmuxScreenEngine is the only module that imports it.
        .target(name: "CmuxVNCWebRTC", dependencies: [.product(name: "CmuxEgress", package: "CmuxEgress"), .product(name: "CmuxVNC", package: "CmuxVNC")],
                swiftSettings: swiftSettings),
        // Only WebRTC: a Swift dependency would be a second copy of that module inside this image.
        .target(name: "CmuxScreenEngine", dependencies: ["WebRTC"], swiftSettings: swiftSettings),
        .executableTarget(name: "cmux-vnc-host", dependencies: ["CmuxScreenEngine", "CmuxVNCWebRTC", .product(name: "CmuxVNC", package: "CmuxVNC")],
                          swiftSettings: swiftSettings),
        .testTarget(name: "CmuxVNCWebRTCTests",
                    dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                        "CmuxScreenEngine",
                        "CmuxVNCWebRTC",
                        "WebRTC",
                        .product(name: "CmuxVNC", package: "CmuxVNC"),
                        .product(name: "CmuxVNCDemoServer", package: "CmuxVNC"),
                    ],
                    swiftSettings: swiftSettings),
    ]
)
