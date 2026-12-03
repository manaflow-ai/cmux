// swift-tools-version: 6.2
import PackageDescription

// CmuxCore: the app's domain models and the service protocols features depend on. No UI.
let package = Package(
    name: "CmuxCore",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [.library(name: "CmuxCore", targets: ["CmuxCore"])],
    targets: [
        .target(name: "CmuxCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "CmuxCoreTests", dependencies: ["CmuxCore"]),
    ]
)
