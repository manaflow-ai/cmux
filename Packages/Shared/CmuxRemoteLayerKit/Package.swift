// swift-tools-version: 6.0

import PackageDescription

// Any-content panes (PROTOCOL.md): a helper process draws an AppKit view into a Core Animation context, cmux shows
// that context in a pane through a CALayerHost and forwards the pane's input to the helper over one socket.
//
//   CmuxRemoteLayerWire  the protocol: messages and their framing, and the resize fences' Mach path; cmux and
//                        helpers both use it
//   CmuxRemoteLayerKit   the helper's side: RemoteLayerHelper hosts an NSView, publishes its context and replays
//                        cmux's input on it (keys, IME, mouse, scroll, gestures, drops, cursor, accessibility)
//   cmux-remote-layer-sample  the sample helper every input and pane state is checked with
let package = Package(
    name: "CmuxRemoteLayerKit",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "CmuxRemoteLayerWire", targets: ["CmuxRemoteLayerWire"]),
        .library(name: "CmuxRemoteLayerKit", targets: ["CmuxRemoteLayerKit"]),
        .executable(name: "cmux-remote-layer-sample", targets: ["RemoteLayerSample"]),
    ],
    targets: [
        .target(
            name: "CmuxRemoteLayerWire",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "CmuxRemoteLayerKit",
            dependencies: ["CmuxRemoteLayerWire"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "RemoteLayerSample",
            dependencies: ["CmuxRemoteLayerKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "CmuxRemoteLayerWireTests",
            dependencies: ["CmuxRemoteLayerWire"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "RemoteLayerSampleTests",
            dependencies: ["RemoteLayerSample", "CmuxRemoteLayerKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "CmuxRemoteLayerKitTests",
            dependencies: ["CmuxRemoteLayerKit", "CmuxRemoteLayerWire"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
