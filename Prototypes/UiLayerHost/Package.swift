// swift-tools-version: 6.2

import PackageDescription

// Debug-only host for iterating on cmux-next chrome against an exported,
// read-only projection. It depends on the small preview product, never the
// app composition root, so source saves rebuild only the leaf UI modules.
let package = Package(
    name: "UiLayerHost",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "cmux-ui-layer", targets: ["UiLayerHost"]),
        .executable(name: "cmux-ui-layer-watch", targets: ["UiLayerSourceWatcher"]),
        // A heavy module's scene host, built only when a push touches its module (ui-preview-worker.py
        // HEAVY_SCENES), so a leaf change never waits on it.
        .executable(name: "cmux-ui-home", targets: ["UiHomeHost"]),
        .executable(name: "cmux-ui-layout", targets: ["UiLayoutHost"]),
        .executable(name: "cmux-ui-browser", targets: ["UiBrowserHost"]),
        .executable(name: "cmux-ui-agentpane", targets: ["UiAgentPaneHost"]),
        .executable(name: "cmux-ui-screen", targets: ["UiScreenHost"]),
        .executable(name: "cmux-ui-settings", targets: ["UiSettingsHost"]),
        .executable(name: "cmux-ui-cloud", targets: ["UiCloudHost"]),
        .executable(name: "cmux-ui-actions", targets: ["UiActionsHost"]),
        .executable(name: "cmux-ui-accounts", targets: ["UiAccountsHost"]),
        // Every host's scenes in one app: a sidebar of each screen and panel in its named states, window-size
        // presets, light/dark (docs/cmux-next/ui-gallery.md). gallery.sh builds it and swaps it in on each save.
        .executable(name: "cmux-ui-gallery", targets: ["UiGallery"]),
        .executable(name: "cmux-ui-palette", targets: ["UiPaletteHost"]),
        .executable(name: "cmux-ui-terminal", targets: ["UiTerminalHost"]),
    ],
    dependencies: [
        .package(path: "../../Packages/macOS/CmuxNext"),
    ],
    targets: [
        .executableTarget(
            name: "UiLayerHost",
            dependencies: [
                .product(name: "CmuxNextUiLayerPreview", package: "CmuxNext"),
                // The UI shell's scenes (--shoot): the modules' own playground windows.
                .product(name: "CmuxNextUiShellModules", package: "CmuxNext"),
                .product(name: "CmuxNextUiWindowChromeModules", package: "CmuxNext"),
                "UiShellScenes",
                "UiShellShootKit",
            ],
            path: "Sources/UiLayerHost"
        ),
        // The leaf shell's scenes (tabs, the sidebar, themes, keycaps, toasts), shared with the gallery.
        .target(
            name: "UiShellScenes",
            dependencies: [
                .product(name: "CmuxNextUiShellModules", package: "CmuxNext"),
                .product(name: "CmuxNextUiWindowChromeModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiShellScenes"
        ),
        .executableTarget(
            name: "UiGallery",
            dependencies: [
                "UiShellScenes", "UiHomeScenes", "UiLayoutScenes", "UiBrowserScenes", "UiAgentPaneScenes",
                "UiScreenScenes", "UiSettingsScenes", "UiCloudScenes", "UiActionsScenes", "UiAccountsScenes",
                "UiPaletteScenes", "UiTerminalScenes", "UiShellShootKit",
            ],
            path: "Sources/UiGallery"
        ),
        // --shoot's core (options, receipt, the draw into PNG): AppKit only, shared by every scene host.
        .target(name: "UiShellShootKit", path: "Sources/UiShellShootKit"),
        .executableTarget(
            name: "UiHomeHost",
            dependencies: ["UiHomeScenes", "UiShellShootKit"],
            path: "Sources/UiHomeHost"
        ),
        .target(
            name: "UiHomeScenes",
            dependencies: [
                .product(name: "CmuxNextUiHomeModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiHomeScenes"
        ),
        .executableTarget(
            name: "UiLayoutHost",
            dependencies: ["UiLayoutScenes", "UiShellShootKit"],
            path: "Sources/UiLayoutHost"
        ),
        .target(
            name: "UiLayoutScenes",
            dependencies: [
                .product(name: "CmuxNextUiLayoutModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiLayoutScenes"
        ),
        .executableTarget(
            name: "UiBrowserHost",
            dependencies: ["UiBrowserScenes", "UiShellShootKit"],
            path: "Sources/UiBrowserHost"
        ),
        .target(
            name: "UiBrowserScenes",
            dependencies: [
                .product(name: "CmuxNextUiBrowserModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiBrowserScenes"
        ),
        .executableTarget(
            name: "UiAgentPaneHost",
            dependencies: ["UiAgentPaneScenes", "UiShellShootKit"],
            path: "Sources/UiAgentPaneHost"
        ),
        .target(
            name: "UiAgentPaneScenes",
            dependencies: [
                .product(name: "CmuxNextUiAgentPaneModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiAgentPaneScenes"
        ),
        .executableTarget(
            name: "UiScreenHost",
            dependencies: ["UiScreenScenes", "UiShellShootKit"],
            path: "Sources/UiScreenHost"
        ),
        .target(
            name: "UiScreenScenes",
            dependencies: [
                .product(name: "CmuxNextUiScreenModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiScreenScenes"
        ),
        .executableTarget(
            name: "UiSettingsHost",
            dependencies: ["UiSettingsScenes", "UiShellShootKit"],
            path: "Sources/UiSettingsHost"
        ),
        .target(
            name: "UiSettingsScenes",
            dependencies: [
                .product(name: "CmuxNextUiSettingsModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiSettingsScenes"
        ),
        .executableTarget(
            name: "UiCloudHost",
            dependencies: ["UiCloudScenes", "UiShellShootKit"],
            path: "Sources/UiCloudHost"
        ),
        .target(
            name: "UiCloudScenes",
            dependencies: [
                .product(name: "CmuxNextUiCloudModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiCloudScenes"
        ),
        .executableTarget(
            name: "UiActionsHost",
            dependencies: ["UiActionsScenes", "UiShellShootKit"],
            path: "Sources/UiActionsHost"
        ),
        .target(
            name: "UiActionsScenes",
            dependencies: [
                .product(name: "CmuxNextUiActionsModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiActionsScenes"
        ),
        .executableTarget(
            name: "UiAccountsHost",
            dependencies: ["UiAccountsScenes", "UiShellShootKit"],
            path: "Sources/UiAccountsHost"
        ),
        .target(
            name: "UiAccountsScenes",
            dependencies: [
                .product(name: "CmuxNextUiAccountsModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiAccountsScenes"
        ),
        .executableTarget(
            name: "UiPaletteHost",
            dependencies: ["UiPaletteScenes", "UiShellShootKit"],
            path: "Sources/UiPaletteHost"
        ),
        .target(
            name: "UiPaletteScenes",
            dependencies: [
                .product(name: "CmuxNextUiPaletteModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiPaletteScenes"
        ),
        .executableTarget(
            name: "UiTerminalHost",
            dependencies: ["UiTerminalScenes", "UiShellShootKit"],
            path: "Sources/UiTerminalHost"
        ),
        .target(
            name: "UiTerminalScenes",
            dependencies: [
                .product(name: "CmuxNextUiTerminalModules", package: "CmuxNext"),
                "UiShellShootKit",
            ],
            path: "Sources/UiTerminalScenes"
        ),
        .executableTarget(name: "UiLayerSourceWatcher", path: "Sources/UiLayerSourceWatcher"),
        .testTarget(name: "UiLayerHostTests", dependencies: ["UiLayerHost", "UiShellScenes", "UiShellShootKit"]),
    ]
)
