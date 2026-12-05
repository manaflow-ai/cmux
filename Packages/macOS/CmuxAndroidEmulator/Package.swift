// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CmuxAndroidEmulator",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "CmuxAndroidEmulator", type: .static, targets: ["CmuxAndroidEmulator"]),
        .library(name: "CmuxAndroidEmulatorUI", type: .static, targets: ["CmuxAndroidEmulatorUI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.42.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.28.0"),
    ],
    targets: [
        .target(
            name: "CmuxAndroidEmulator",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "NIOHPACK", package: "swift-nio-http2"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "CmuxAndroidEmulatorUI",
            dependencies: ["CmuxAndroidEmulator"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "CmuxAndroidEmulatorTests",
            dependencies: ["CmuxAndroidEmulator", "CmuxAndroidEmulatorUI"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
