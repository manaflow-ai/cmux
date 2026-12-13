// swift-tools-version: 6.2
// SPDX-License-Identifier: GPL-3.0-or-later

import PackageDescription

// cmux Remote (docs/cmux-remote.md): the one signed process that holds the
// Accessibility and Screen Recording grants, started by the cmux-tui daemon
// with macOS responsibility disclaimed, and its two workers.
//
//   CmuxRemoteWire           -> JSON lines, process stamps, peer checks (no AppKit)
//   CmuxRemoteHost           -> Wire, AppKit (supervisor link, worker supervision, permissions, app socket)
//   CCmuxComputerUse         -> the cmux Computer Use C ABI header (types only; the dylib is dlopened)
//   CmuxRemoteComputerUse    -> Wire, CCmuxComputerUse, CmuxAgentCursorKit, AppKit, ScreenCaptureKit (the Computer
//                               Use worker: hosts libcmux_computer_use, draws the agent cursor, asks the person,
//                               captures windows, watches for the person's takeover, and is iPhone Use's
//                               mirroring and bluetooth hands: CoreBluetooth, AVFoundation, CoreMediaIO)
//   CmuxRemoteScreenSharing  -> Wire, CmuxDeviceHub, CmuxVNCWebRTC, AppKit (this Mac's device, sessions, banner)
//   cmux-remote              -> all of them (the executable in "cmux Remote.app")
let swiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("ExistentialAny"),
]

let package = Package(
    name: "CmuxRemote",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "cmux-remote", targets: ["cmux-remote"]),
        .library(name: "CmuxRemoteWire", targets: ["CmuxRemoteWire"]),
    ],
    dependencies: [
        .package(path: "../../Shared/CmuxAgentCursorKit"),
        .package(path: "../../Shared/CmuxDeviceHub"),
        .package(path: "../../Shared/CmuxTheme"),
        .package(path: "../../Shared/CmuxVNCWebRTC"),
    ],
    targets: [
        .target(name: "CmuxRemoteWire", swiftSettings: swiftSettings),
        .target(
            name: "CmuxRemoteHost",
            dependencies: ["CmuxRemoteWire", .product(name: "CmuxDeviceHub", package: "CmuxDeviceHub")],
            swiftSettings: swiftSettings,
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("Security"), .linkedFramework("SystemConfiguration")]
        ),
        .target(name: "CCmuxComputerUse"),
        .target(
            name: "CmuxRemoteComputerUse",
            dependencies: ["CmuxRemoteWire", "CCmuxComputerUse", .product(name: "CmuxAgentCursorKit", package: "CmuxAgentCursorKit"),
                           .product(name: "CmuxTheme", package: "CmuxTheme")],
            resources: [.process("Resources")],
            swiftSettings: swiftSettings,
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ApplicationServices"),
                             .linkedFramework("ScreenCaptureKit"), .linkedFramework("QuartzCore"), .linkedFramework("Carbon"),
                             // iPhone Use's bluetooth driver (IPhoneBluetooth.swift): the HID link and the phone's capture device.
                             .linkedFramework("CoreBluetooth"), .linkedFramework("AVFoundation"), .linkedFramework("CoreMediaIO"),
                             .linkedFramework("CoreMedia"), .linkedFramework("CoreImage")]
        ),
        .target(
            name: "CmuxRemoteScreenSharing",
            dependencies: [
                "CmuxRemoteWire",
                .product(name: "CmuxDeviceHub", package: "CmuxDeviceHub"),
                .product(name: "CmuxVNCWebRTC", package: "CmuxVNCWebRTC"),
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            resources: [.process("Resources")],
            swiftSettings: swiftSettings,
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        .executableTarget(
            name: "cmux-remote",
            dependencies: ["CmuxRemoteWire", "CmuxRemoteHost", "CmuxRemoteComputerUse", "CmuxRemoteScreenSharing"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "CmuxRemoteComputerUseTests",
            dependencies: ["CmuxRemoteComputerUse", "CmuxRemoteHost"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            // Process-level: the executable is a dependency so `swift test`
            // builds it; the tests drive a real host over its sockets.
            name: "CmuxRemoteProcessTests",
            dependencies: [
                "cmux-remote", "CmuxRemoteWire", "CmuxRemoteHost", "CmuxRemoteScreenSharing",
                .product(name: "CmuxDeviceHub", package: "CmuxDeviceHub"),
            ],
            swiftSettings: swiftSettings
        ),
    ]
)
