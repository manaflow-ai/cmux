import AppKit
import Foundation
import UiAccountsScenes
import UiActionsScenes
import UiAgentPaneScenes
import UiBrowserScenes
import UiCloudScenes
import UiHomeScenes
import UiLayoutScenes
import UiPaletteScenes
import UiScreenScenes
import UiSettingsScenes
import UiShellScenes
import UiShellShootKit
import UiTerminalScenes

// The gallery's catalog: every scene of every UI shell host, by host. A scene is a real module's views over a fixed
// model (its playground or UiScene), so the gallery is the app's own UI with no daemon, acpmux, network, signing or
// web bundle. A state's ID is `SCENE` or `SCENE/VARIANT`, the names `HOST --list` and scripts/ci/ui-shell-shoot.sh
// already use; screen-goto and the CI shots use the same IDs.

/// One host's scenes, made on demand: each call opens fresh playground owners (one per look when shooting).
@MainActor
struct UiGalleryGroup {
    let name: String
    /// The single-host product that draws the same scenes (`scripts/ci/ui-shell-shoot.sh --scene`).
    let product: String
    let make: @MainActor (URL) -> [UiShellScene]
}

/// A state the sidebar lists and `--select` / `--shoot` take.
struct UiGalleryEntry: Codable, Equatable, Hashable, Sendable {
    var group: String
    var product: String
    var scene: String
    var module: String
    var variant: String?

    var id: String { variant.map { "\(scene)/\($0)" } ?? scene }
}

@MainActor
enum UiGalleryCatalog {
    static func groups() -> [UiGalleryGroup] {
        [
            UiGalleryGroup(name: "Shell", product: "cmux-ui-layer") { UiShellShoot.scenes(themes: $0) },
            UiGalleryGroup(name: "Home", product: "cmux-ui-home") { _ in UiHomeScenes.all() },
            UiGalleryGroup(name: "Layout", product: "cmux-ui-layout") { _ in UiLayoutScenes.all() },
            UiGalleryGroup(name: "Browser", product: "cmux-ui-browser") { _ in UiBrowserScenes.all() },
            UiGalleryGroup(name: "Agent pane", product: "cmux-ui-agentpane") { _ in UiAgentPaneScenes.all() },
            UiGalleryGroup(name: "Mac screen", product: "cmux-ui-screen") { _ in UiScreenScenes.all() },
            UiGalleryGroup(name: "Settings", product: "cmux-ui-settings") { _ in UiSettingsScenes.all() },
            UiGalleryGroup(name: "Cloud", product: "cmux-ui-cloud") { _ in UiCloudScenes.all() },
            UiGalleryGroup(name: "Actions", product: "cmux-ui-actions") { _ in UiActionsScenes.all() },
            UiGalleryGroup(name: "Accounts", product: "cmux-ui-accounts") { _ in UiAccountsScenes.all() },
            UiGalleryGroup(name: "Palette", product: "cmux-ui-palette") { _ in UiPaletteScenes.all() },
            UiGalleryGroup(name: "Terminal", product: "cmux-ui-terminal") { _ in UiTerminalScenes.all() },
        ]
    }

    /// Every state: each scene once per variant (its own, or the segments its window shows: opened, read, closed),
    /// or once with no variant.
    static func entries(themes: URL) -> [UiGalleryEntry] {
        var out: [UiGalleryEntry] = []
        for group in groups() {
            let listing = UiShellShooter.list(host: group.product, scenes: group.make(themes))
            for scene in listing.scenes {
                let variants: [String?] = scene.variants.isEmpty ? [nil] : scene.variants.map(Optional.some)
                for variant in variants {
                    out.append(UiGalleryEntry(group: group.name, product: group.product, scene: scene.name,
                                              module: scene.module, variant: variant))
                }
            }
        }
        return out
    }

    /// Every visible window `body` showed (new, or hidden before), after one settle turn: what a scene opened.
    static func windows(openedBy body: @MainActor () -> Void) -> [NSWindow] {
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        body()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        return NSApp.windows.filter { $0.isVisible && !before.contains(ObjectIdentifier($0)) }
    }
}
