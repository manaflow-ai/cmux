// swift-tools-version: 6.2
import PackageDescription

// CmuxAuth: the live SessionClient, over the sign-in service's SDK. Only the app target links it;
// features see the SessionClient value from CmuxCore and never this package.
let package = Package(
    name: "CmuxAuth",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [.library(name: "CmuxAuth", targets: ["CmuxAuth"])],
    dependencies: [
        .package(path: "../CmuxCore"),
        .package(path: "../../../vendor/stack-auth-swift-sdk-prerelease"),
    ],
    targets: [
        .target(
            name: "CmuxAuth",
            dependencies: [
                .product(name: "CmuxCore", package: "CmuxCore"),
                .product(name: "StackAuth", package: "stack-auth-swift-sdk-prerelease"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(name: "CmuxAuthTests", dependencies: ["CmuxAuth"]),
    ]
)
