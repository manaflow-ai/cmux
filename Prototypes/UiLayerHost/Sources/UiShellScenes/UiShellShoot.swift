import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextSidebar
import CmuxNextTabs
import CmuxNextWindowChrome
import Foundation
import UiShellShootKit

// The UI shell's one-shot mode (Leo, ask-8bdd370f5f: "literally the shell, like you literally just ship the shell"):
// `cmux-ui-layer --shoot DIR [--scene a,b] [--variant NAME] [--appearance light,dark] [--themes DIR]` opens the real
// modules' playground windows, the same ones the app's Debug menu opens (and the real SidebarView,
// UiShellSidebarScene), and draws each into a PNG (UiShellShootKit). It links only the leaf UI modules
// (CmuxNextUiShellModules), never the app composition root, the daemon, Ghostty or Chromium, so a changed UI file
// costs a leaf rebuild. The heavy modules' scenes live in their own hosts (cmux-ui-home) so that a leaf
// change never waits on them.

@MainActor
public enum UiShellShoot {
    public nonisolated static var repoThemes: URL { UiShellShooter.repoThemes }

    /// Every theme file's colors in `folder`, by file name.
    public static func themeColors(in folder: URL) -> [String: ThemeFileColors] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var colors: [String: ThemeFileColors] = [:]
        for name in names {
            guard let text = try? String(contentsOf: folder.appending(path: name), encoding: .utf8),
                  let file = ThemeFileColors(name: name, themeFile: text) else { continue }
            colors[name] = file
        }
        return colors
    }

    /// The scenes, each holding its playground's owner so its window lives until the shot.
    public static func scenes(themes: URL) -> [UiShellScene] {
        let colors = themeColors(in: themes)
        let tabs = TabBarPlaygroundWindow()
        let sidebar = SidebarStatesPlaygroundWindow(design: .shared)
        let allThemes = AllThemesPlaygroundWindow(folders: [themes])
        let keycaps = CmuxKeycapPlaygroundWindow()
        let dialogs = CmuxDialogPlaygroundWindow()
        let chrome = WindowChromePlaygroundWindow()
        let themedControls = UiShellThemedControlsWindow()
        let realSidebar = UiShellSidebarWindow()
        let updatedCard = UiShellSidebarWindow()
        let toasts = CmuxToastPlaygroundWindow(center: .shared, window: { nil })
        // Names stay literal `UiShellScene(name: "...")`: scripts/cmux-next/check-ui-shell-scenes.py reads them.
        return [
            UiShellScene(name: "tabs", module: "CmuxNextTabs") { tabs.show() },
            UiShellScene(name: "sidebar-states", module: "CmuxNextSidebar") {
                sidebar.show(themes: SidebarStatesPlaygroundThemes(colors: colors))
            },
            UiShellScene(name: "all-themes", module: "CmuxNextDesign") { allThemes.show() },
            UiShellScene(name: "keycaps", module: "CmuxNextDesign") {
                keycaps.show(themes: CmuxToastPlaygroundThemes(colors: colors))
            },
            UiShellScene(name: "dialogs", module: "CmuxNextDesign") { dialogs.show() },
            UiShellScene(name: "window-chrome", module: "CmuxNextWindowChrome", variants: ["expanded", "collapsed"]) { variant in
                chrome.show(collapsed: variant == "collapsed")
            },
            UiShellScene(name: "themed-controls", module: "CmuxNextDesign") { themedControls.show(themes: themes) },
            // The real SidebarView over a fixed model: Home, a pin, rows in each state, groups.
            UiShellScene(name: "sidebar", module: "CmuxNextSidebar", variants: ["rows", "expanded"]) { variant in
                realSidebar.show(expanded: variant == "expanded")
            },
            UiShellScene(name: "updated-card", module: "CmuxNextSidebar") { updatedCard.show(updatedCard: true) },
            UiShellScene(name: "toasts", module: "CmuxNextDesign") {
                toasts.show(themes: CmuxToastPlaygroundThemes(colors: colors))
            },
        ]
    }

    /// Shoots `options.scenes` (every scene when empty) into `options.output` and writes receipt.json there.
    public static func run(_ options: UiShellShootOptions) throws -> UiShellReceipt {
        try UiShellShooter.run(options, scenes: scenes(themes: options.themes))
    }
}
