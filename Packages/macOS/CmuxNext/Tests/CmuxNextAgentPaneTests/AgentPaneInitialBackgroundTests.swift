import AppKit
@testable import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// An `AgentPaneView` starts with a clear WebKit `underPageBackgroundColor` (never macOS's
/// default `#282828` gray), paints its ground immediately, and refreshes its loading cover and
/// under-page color as soon as it moves into a workspace `ThemeScope`.
@Suite(.serialized, .closesItsWindows)
@MainActor struct AgentPaneInitialBackgroundTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func oldWebKitHostStartsClearAndRefreshesThemeWhenJoiningWorkspaceScope() throws {
        _ = NSApplication.shared
        let savedReduceTransparency = ReduceTransparency.shared.override
        ReduceTransparency.shared.override = true
        defer { ReduceTransparency.shared.override = savedReduceTransparency }

        let view = try #require(AgentPaneView(
            model: AgentPaneModel(host: NoHost(), sessionId: nil),
            source: .bundled(URL(filePath: "/dev/null"))
        ))
        // Immediately after init, before joining any workspace, underPageBackgroundColor is clear (never macOS default gray).
        #expect(view.webView.underPageBackgroundColor.alphaComponent == 0)
        #expect(view.ground.superview === view)

        let workspace = ThemeScope(level: .workspace)
        workspace.setOverride(
            ThemeSpec("agent-pane-custom"),
            input: ThemeInput(background: ThemeRGB(hex: 0x1A2B3C), foreground: ThemeRGB(hex: 0xEEEEEE))
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        workspace.root(host)

        host.addSubview(view)

        let expectedLoading = view.performWithTheme {
            AgentPaneTheme.pageColor(view.themeTokens, surface: view.surfaceKind, backgrounds: view.themeScope.surfaceBackgrounds).nsColor.cgColor
        }
        let expectedUnderPage = view.performWithTheme {
            AgentPaneTheme.underPageColor(view.themeTokens, surface: view.surfaceKind).nsColor
        }
        #expect(view.loadingView.layer?.backgroundColor == expectedLoading)
        #expect(view.webView.underPageBackgroundColor.usingColorSpace(.sRGB) == expectedUnderPage.usingColorSpace(.sRGB))
    }
}
