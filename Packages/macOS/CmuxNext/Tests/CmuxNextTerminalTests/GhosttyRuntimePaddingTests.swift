import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextTerminal
import Testing

/// Terminal padding composition (`TerminalPadding.cmuxDefault` + user Ghostty config +
/// `Metrics.terminalChromePaddingFloor`):
/// - Square panes (`flat`): fixed 4 pt default (`PaneChromeMetrics.terminalTextInset`), overridden
///   verbatim by user Ghostty `window-padding-*` (including `0`).
/// - Rounded cards (`shell`, `connected-tab-sheet`, rounded pane overrides): per-edge corner floor
///   (`max(userEdge, cardRadius)`) prevents corner clipping even when user config sets `0`, while
///   preserving larger user padding, asymmetric edges, and `window-padding-balance`.
@MainActor @Suite(.serialized) struct GhosttyRuntimePaddingTests {
    @Test func flatWindowStyleUses4PtDefaultAndRespectsAnyUserOverride() throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared // runs ghostty_init, which ghostty_config_new needs
        let design = DesignSettings.shared
        let before = (design.densityTokens, design.chromeStyle, design.cornerFlush, design.gooeyTabs, design.paneChrome)
        defer {
            design.densityTokens = before.0
            design.chromeStyle = before.1
            design.cornerFlush = before.2
            design.gooeyTabs = before.3
            design.setPaneChrome(before.4)
        }

        design.densityTokens = DensityPreset.cozy.tokens
        design.chromeStyle = .flat
        design.cornerFlush = nil
        design.gooeyTabs = .off
        design.setPaneChrome(PaneChromeOverrides())
        #expect(Metrics.terminalChromePaddingFloor == 0)

        let unset = try #require(GhosttyRuntime.terminalPadding(configText: ""))
        #expect(unset == TerminalPadding(leading: 4, trailing: 4, top: 4, bottom: 4, balanced: false))

        let zero = try #require(GhosttyRuntime.terminalPadding(
            configText: "window-padding-x = 0\nwindow-padding-y = 0\n"))
        #expect(zero == TerminalPadding(leading: 0, trailing: 0, top: 0, bottom: 0, balanced: false))

        let custom = try #require(GhosttyRuntime.terminalPadding(
            configText: "window-padding-x = 16,6\nwindow-padding-y = 8,2\nwindow-padding-balance = true\n"))
        #expect(custom == TerminalPadding(leading: 16, trailing: 6, top: 8, bottom: 2, balanced: true))
    }

    @Test(arguments: [
        (ChromeStyle.shell, DensityPreset.cozy),
        (ChromeStyle.shell, DensityPreset.compact),
        (ChromeStyle.connectedTabSheet, DensityPreset.cozy),
        (ChromeStyle.connectedTabSheet, DensityPreset.compact),
    ])
    func shellWindowStylesFloorEdgesToCardRadiusWithoutDoublePadding(style: ChromeStyle, density: DensityPreset) throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let design = DesignSettings.shared
        let before = (design.densityTokens, design.chromeStyle, design.cornerFlush, design.gooeyTabs, design.paneChrome)
        defer {
            design.densityTokens = before.0
            design.chromeStyle = before.1
            design.cornerFlush = before.2
            design.gooeyTabs = before.3
            design.setPaneChrome(before.4)
        }

        design.densityTokens = density.tokens
        design.chromeStyle = style
        design.cornerFlush = nil
        design.gooeyTabs = .off
        design.setPaneChrome(PaneChromeOverrides())
        let floor = Metrics.terminalChromePaddingFloor
        #expect(floor > PaneChromeMetrics.terminalTextInset)

        let unset = try #require(GhosttyRuntime.terminalPadding(configText: ""))
        #expect(unset == TerminalPadding(leading: floor, trailing: floor, top: floor, bottom: floor, balanced: false))

        // Tight user config (0 pt) still lifts to the rounded card's corner floor instead of clipping.
        let tightUser = try #require(GhosttyRuntime.terminalPadding(
            configText: "window-padding-x = 0\nwindow-padding-y = 0\n"))
        #expect(tightUser == TerminalPadding(leading: floor, trailing: floor, top: floor, bottom: floor, balanced: false))

        // Larger user edges stay as written (no double padding); only undersized edges lift; balance survives.
        let wide = floor + 9
        let mixed = try #require(GhosttyRuntime.terminalPadding(
            configText: "window-padding-x = \(Int(wide)),2\nwindow-padding-y = 0,\(Int(wide))\nwindow-padding-balance = true\n"))
        #expect(mixed == TerminalPadding(leading: wide, trailing: floor, top: floor, bottom: wide, balanced: true))
    }

    @Test func roundedPaneOverrideUnderFlatEnforcesCornerFloor() throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let design = DesignSettings.shared
        let before = (design.densityTokens, design.chromeStyle, design.cornerFlush, design.gooeyTabs, design.paneChrome)
        defer {
            design.densityTokens = before.0
            design.chromeStyle = before.1
            design.cornerFlush = before.2
            design.gooeyTabs = before.3
            design.setPaneChrome(before.4)
        }

        design.densityTokens = DensityPreset.cozy.tokens
        design.chromeStyle = .flat
        design.cornerFlush = nil
        design.gooeyTabs = .off
        design.setPaneChrome(PaneChromeOverrides(separation: .borders))
        let floor = Metrics.terminalChromePaddingFloor
        #expect(floor > 0)

        let tightUser = try #require(GhosttyRuntime.terminalPadding(
            configText: "window-padding-x = 0\nwindow-padding-y = 0\n"))
        #expect(tightUser == TerminalPadding(leading: floor, trailing: floor, top: floor, bottom: floor, balanced: false))
    }
}
