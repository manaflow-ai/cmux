import XCTest

/// The New Workspace panel under every Agent Glyph (Developer > Switches, `devswitch.compose.agentGlyph`),
/// on today's tile, in light and dark, at small, default, large and Accessibility text sizes. A glyph only
/// swaps the drawing inside the agent rows' tile, so every one keeps the row's height. The screenshots
/// (`compose-agent-<glyph>-<look>-<size>`) are the review set.
final class WorkspaceComposeAgentGlyphUITests: XCTestCase {
    private static let families = ["symbols", "glance", "buddy", "loop", "satellite", "transcript", "runner"]
    private static let sizes = [
        ("S", "UICTContentSizeCategoryS"), ("L", "UICTContentSizeCategoryL"),
        ("XXXL", "UICTContentSizeCategoryXXXL"), ("AX3", "UICTContentSizeCategoryAccessibilityXXXL"),
    ]

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testComposeAgentGlyphDark() { capture(look: "dark") }
    @MainActor func testComposeAgentGlyphLight() { capture(look: "light") }

    @MainActor
    private func capture(look: String) {
        XCUIDevice.shared.orientation = .portrait
        for (size, category) in Self.sizes {
            var heights: [String: CGFloat] = [:]
            for family in Self.families {
                heights[family] = open(family: family, look: look, size: size, category: category)
            }
            let base = heights["symbols"] ?? 0
            for (family, height) in heights {
                XCTAssertEqual(height, base, accuracy: 2, "\(family) keeps the row height of today's symbols at \(size) (\(look))")
            }
        }
    }

    /// Opens the panel with one family, saves its screenshot, and returns the agent row's height.
    @MainActor
    private func open(family: String, look: String, size: String, category: String) -> CGFloat {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += [
            "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-reset-folder-access",
            "-devswitch.compose.agentGlyph", family,
            "-cmuxMobile.settings.appearance", look, "-UIPreferredContentSizeCategoryName", category,
        ]
        app.launch()
        app.passFirstRunSetup()
        let new = app.buttons.matching(identifier: "workspaces.new").firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace compose button (\(family) \(look) \(size))")
        new.tap()
        let primary = app.buttons.matching(identifier: "workspaces.new.primary").firstMatch
        // The mock Mac has Claude and Codex, so the agent row is New Agent Workspace (it opens in place).
        let browse = app.buttons.matching(identifier: "workspaces.newAgentWorkspace").firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 5), "the panel opened (\(family) \(look) \(size))")
        XCTAssertTrue(browse.waitForExistence(timeout: 5), "New Agent Workspace row (\(family) \(look) \(size))")
        // The open animation ends within half a second: wait until the pill holds still.
        var last = primary.frame
        var still = 0
        let deadline = Date().addingTimeInterval(5)
        while still < 3 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            let now = primary.frame
            still = now == last ? still + 1 : 0
            last = now
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "compose-agent-\(family)-\(look)-\(size)"
        shot.lifetime = .keepAlways
        add(shot)
        let height = browse.frame.height
        app.terminate()
        return height
    }
}
