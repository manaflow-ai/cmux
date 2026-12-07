// swift-tools-version: 6.2

import Foundation
import PackageDescription

// Benchmark-only manifest. Compile the production decoder and its original
// generators without building app, updater, and unrelated test modules.
/// The daemon client is not main-actor by default: one actor owns the socket.
let daemonSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

/// The app's ONE Rust static library, CCmuxAppFFI (cmux-tui/crates/cmux-app-ffi):
/// the remote desktop core C ABI (module CCmuxRdFFI), the sidebar layout
/// reducer C ABI (module CCmuxLayoutReducerFFI), the palette ranker C ABI
/// (module CCmuxPaletteRankerFFI) and the action catalog C ABI (module
/// CCmuxActionCatalogFFI) over one Rust runtime. Every
/// build links it from one pinned release
/// (.github/workflows/app-ffi-release.yml). Apple's compact unwind
/// holds at most three personality routines per image (C++, iroh, this one),
/// so a new in-tree C ABI joins cmux-app-ffi, never another static library
/// (scripts/cmux-next/check-app-personalities.sh fails the app build above
/// three). The pin lives in app-ffi-pin.json next to this file: the release
/// url (its tag names the source sha) and checksum, read below by one
/// fixed loader block (scripts/ci/app_ffi_pin.py loader(), which every gate
/// checks). Its first line repeats the checksum: SwiftPM caches an evaluated
/// manifest by this file's text, so a re-pin rewrites that file and this one
/// line together (scripts/cmux-next/repin-app-ffi.sh), never anything else.
/// scripts/cmux-next/check-app-ffi-pin.sh fails CI when the FFI sources
/// differ from the pinned source sha.
// app-ffi-pin-checksum: 687bb41e7b655b51e4db8a068469ae3d5c04c6f7546e5a030a9fc0e37ecb3cc1
struct AppFFIPin: Decodable {
    let url: String
    let checksum: String
}

let appFFIPin: AppFFIPin = {
    let file = Foundation.URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("app-ffi-pin.json")
    do {
        return try Foundation.JSONDecoder().decode(AppFFIPin.self, from: Foundation.Data(contentsOf: file))
    } catch {
        fatalError("Packages/macOS/CmuxNext/app-ffi-pin.json: cannot read the CCmuxAppFFI pin (\(file.path)): \(error)")
    }
}()

let appFFI: Target = .binaryTarget(
    name: "CCmuxAppFFI",
    url: appFFIPin.url,
    checksum: appFFIPin.checksum
)

let package = Package(
    name: "CmuxNext",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-atomics.git", from: "1.3.0"),
    ],
    targets: [
        appFFI,
        .target(
            name: "CmuxNextCompat",
            dependencies: [.product(name: "Atomics", package: "swift-atomics")],
            swiftSettings: daemonSwiftSettings
        ),
        .target(
            name: "CmuxNextSignposts",
            dependencies: ["CmuxNextCompat"],
            swiftSettings: daemonSwiftSettings
        ),
        .target(
            name: "CmuxNextWakeups",
            dependencies: ["CCmuxAppFFI", "CmuxNextCompat", "CmuxNextSignposts"],
            swiftSettings: daemonSwiftSettings
        ),
        .target(
            name: "CmuxNextDaemon",
            dependencies: ["CCmuxAppFFI", "CmuxNextCompat", "CmuxNextWakeups"],
            swiftSettings: daemonSwiftSettings,
            plugins: [
                .plugin(name: "DaemonWireTypesPlugin"),
                .plugin(name: "DaemonCapabilitiesPlugin"),
            ]
        ),
        .plugin(name: "DaemonWireTypesPlugin", capability: .buildTool()),
        .plugin(name: "DaemonCapabilitiesPlugin", capability: .buildTool()),
        .testTarget(
            name: "CmuxNextDaemonTests",
            dependencies: ["CmuxNextDaemon"],
            sources: ["WorkspaceRegistryDecodeBench.swift"],
            swiftSettings: daemonSwiftSettings
        ),
    ]
)
