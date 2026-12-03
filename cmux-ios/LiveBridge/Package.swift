// swift-tools-version: 6.2

import PackageDescription

// CmuxLiveBridge: the one adapter from the cmux iPhone app's ports (CmuxDomain) onto the existing
// data plane (cmux-next-ios/CmuxMobileKit: sign-in, the Mac link, workspace sync, Chiefs).
//
// This is the only package of cmux-ios/ that may import a CmuxMobile* module. Nothing old appears
// in its public API: the app sees `LiveEnvironment`, `LiveAccount` and the CmuxDomain ports, so a
// piece of the old data plane can be replaced here without touching a screen.
let package = Package(
    name: "CmuxLiveBridge",
    platforms: [.iOS(.v26)],
    products: [
        .library(name: "CmuxLiveBridge", targets: ["CmuxLiveBridge"]),
    ],
    dependencies: [
        .package(path: "../Modules"),
        .package(path: "../../cmux-next-ios/CmuxMobileKit"),
    ],
    targets: [
        .target(
            name: "CmuxLiveBridge",
            dependencies: [
                .product(name: "CmuxDomain", package: "Modules"),
                .product(name: "CmuxMobileAuth", package: "CmuxMobileKit"),
                .product(name: "CmuxMobileChief", package: "CmuxMobileKit"),
                .product(name: "CmuxMobileLive", package: "CmuxMobileKit"),
                .product(name: "CmuxMobileModel", package: "CmuxMobileKit"),
                .product(name: "CmuxMobileTransport", package: "CmuxMobileKit"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
    ]
)
