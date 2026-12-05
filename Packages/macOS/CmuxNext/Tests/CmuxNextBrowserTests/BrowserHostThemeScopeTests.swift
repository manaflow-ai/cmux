import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Browser host views created detached from their workspace scope must repaint their layer
/// backgrounds in the workspace's theme as soon as they attach to a superview or window, so a
/// newly loaded or switched workspace never flashes the app fallback color.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserHostThemeScopeTests {
    @Test func cefHostViewUpdatesBackgroundWhenJoiningWorkspaceScope() throws {
        let savedReduceTransparency = ReduceTransparency.shared.override
        ReduceTransparency.shared.override = true
        defer { ReduceTransparency.shared.override = savedReduceTransparency }

        let hostView = CEFHostView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        let workspace = ThemeScope(level: .workspace)
        workspace.setOverride(
            ThemeSpec("cef-host-custom"),
            input: ThemeInput(background: ThemeRGB(hex: 0x1A2B3C), foreground: ThemeRGB(hex: 0xEEEEEE))
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        workspace.root(container)

        container.addSubview(hostView)

        let expected = hostView.performWithTheme { Palette.paneFill.cgColor }
        #expect(try #require(hostView.layer).backgroundColor == expected)
    }

    @Test func browserChromeViewUpdatesColorsWhenJoiningWorkspaceScope() throws {
        let savedReduceTransparency = ReduceTransparency.shared.override
        ReduceTransparency.shared.override = true
        defer { ReduceTransparency.shared.override = savedReduceTransparency }

        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
        let chrome = BrowserChromeView(tab: tab)
        defer { BrowserPageRetirement(tab: tab, chrome: chrome).retire() }

        let workspace = ThemeScope(level: .workspace)
        workspace.setOverride(
            ThemeSpec("browser-chrome-custom"),
            input: ThemeInput(background: ThemeRGB(hex: 0x1A2B3C), foreground: ThemeRGB(hex: 0xEEEEEE))
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        workspace.root(container)

        container.addSubview(chrome)

        let expected = chrome.performWithTheme { Palette.surfaceBackground.cgColor }
        #expect(try #require(chrome.layer).backgroundColor == expected)
    }
}
