import XCTest

/// The New Workspace panel under every New Workspace Glyphs family (Developer > Switches,
/// `devswitch.compose.glyphs`), on the soft tile, in light and dark, at small, default, large and
/// Accessibility text sizes. A family only swaps the drawing inside the tile, so every one keeps the
/// row's height. The screenshots (`compose-glyphs-<family>-<look>-<size>`) are the review set.
final class WorkspaceComposeGlyphsUITests: XCTestCase {
    private static let families = ["symbols", "sidebar", "orbit", "pixel", "duotone", "prompt"]
    private static let sizes = [
        ("S", "UICTContentSizeCategoryS"), ("L", "UICTContentSizeCategoryL"),
        ("XXXL", "UICTContentSizeCategoryXXXL"), ("AX3", "UICTContentSizeCategoryAccessibilityXXXL"),
    ]

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testComposeGlyphsDark() { capture(look: "dark") }
    @MainActor func testComposeGlyphsLight() { capture(look: "light") }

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

    /// Opens the panel with one family, saves its screenshot, and returns Browse Folders' row height.
    @MainActor
    private func open(family: String, look: String, size: String, category: String) -> CGFloat {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += [
            "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-reset-folder-access",
            "-devswitch.compose.icons", "soft", "-devswitch.compose.glyphs", family,
            "-cmuxMobile.settings.appearance", look, "-UIPreferredContentSizeCategoryName", category,
        ]
        app.launch()
        app.passFirstRunSetup()
        let new = app.buttons.matching(identifier: "workspaces.new").firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace compose button (\(family) \(look) \(size))")
        new.tap()
        let primary = app.buttons.matching(identifier: "workspaces.new.primary").firstMatch
        let browse = app.buttons.matching(identifier: "workspaces.browseFolders").firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 5), "the panel opened (\(family) \(look) \(size))")
        XCTAssertTrue(browse.waitForExistence(timeout: 5), "Browse Folders row (\(family) \(look) \(size))")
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
        shot.name = "compose-glyphs-\(family)-\(look)-\(size)"
        shot.lifetime = .keepAlways
        add(shot)
        let height = browse.frame.height
        app.terminate()
        return height
    }
}
